#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
refind-next.py -- 在 Linux 上设置 rEFInd 的下一次启动系统。

原理：rEFInd 用 EFI 变量 PreviousBoot (GUID 36d08fa7-cf0b-42f5-8f14-68df73ed3740)
记录“上次启动的项”。默认 refind.conf 里 use_nvram false，所以这个变量实际是 ESP 上
EFI/refind/vars/PreviousBoot 这个文件（UTF-16LE + NUL 结尾）。改它即可实现“只改下一次”，
因为目标系统启动后 rEFInd 会照常把真实的启动项名称写回去。

用法（推荐使用自提权的启动脚本）：
  ./refind-next-linux.sh                  # 交互式菜单（循环；实时列出配置里的真实启动项）
  ./refind-next-linux.sh show             # 查看当前 PreviousBoot
  ./refind-next-linux.sh set "标题"        # 下次启动进入标题匹配的项（命令行用）
  ./refind-next-linux.sh capture 别名      # 把当前启动项记录为别名（命令行用）
  ./refind-next-linux.sh list             # 列出找到的 rEFInd、目标映射
  ./refind-next-linux.sh enable-disk-vars # 把 refind.conf 改成 use_nvram false

也可直接 sudo python3 refind-next.py ...。启动脚本会优先用 sudo 提权；若系统没有 sudo，
可用 NEXTBOOT_USE_PKEXEC=1 ./refind-next-linux.sh 走 pkexec。

交互菜单：主菜单实时解析 refind.conf（含 include）里的 menuentry 列出真实启动项
（禁用项已隐藏），编号跳过 10 的倍数（1..9,11..）。
  输入普通编号  -> 设为下次启动，回到菜单
  输入编号×10   -> 设为下次启动并立即重启（如 1->10、11->110）
  m -> 更多设置（捕获当前启动项、自定义别名、查看状态）；0 -> 退出
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

VAR_NAME = "PreviousBoot"
CONFIG_NAME = "refind-nextboot-aliases.json"
NOTE_KEY = "_note"
CONFIG_NOTE = "此文件由 NextBoot 工具自动生成：记录 rEFInd 自定义别名到启动项标题的映射。删除不影响 rEFInd 启动，但会丢失这些别名记录。"
ESP_GUID = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"  # EFI System Partition
KNOWN_ROOTS = ("/boot/efi", "/efi", "/boot", "/")


def _run(cmd, **kwargs):
    return subprocess.run(cmd, capture_output=True, text=True, **kwargs)


def _iter_block_devices(devices):
    """递归展开 lsblk -J 的树形结构，逐个产出所有设备（含 children 里的分区）。

    lsblk -J 只要输出含 NAME 列（本脚本两处都含），默认就是树形：顶层是整块
    磁盘，分区嵌在 children[] 里，磁盘本身的 PARTTYPE 为空。只遍历顶层会漏掉
    所有分区。这个函数同时兼容树形和旧版/--list 的平铺输出。
    """
    for dev in devices or []:
        yield dev
        for child in _iter_block_devices(dev.get("children") or []):
            yield child


def _fat_mountpoints():
    """从 /proc/self/mountinfo 里找出已挂载的 FAT 分区挂载点。"""
    points = []
    try:
        with open("/proc/self/mountinfo", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                fields = line.split()
                if len(fields) < 10 or "-" not in fields:
                    continue
                idx = fields.index("-")
                fstype = fields[idx + 1].lower() if idx + 1 < len(fields) else ""
                if fstype in ("vfat", "fat", "fat16", "fat32"):
                    points.append(fields[4])
    except OSError:
        pass
    return points


def _lsblk_esp_partitions():
    """用 lsblk 找 ESP 分区：返回 [(设备名, 挂载点或空, 文件系统)]。"""
    try:
        data = json.loads(subprocess.check_output(
            ["lsblk", "-J", "-o", "NAME,PARTTYPE,MOUNTPOINT,FSTYPE"], text=True))
    except Exception:
        return []
    out = []
    # 递归展开 children：lsblk -J 的分区嵌在磁盘的 children[] 里，不在顶层
    for dev in _iter_block_devices(data.get("blockdevices", [])):
        name = dev.get("name") or ""
        ptype = (dev.get("parttype") or "").lower()
        mnt = dev.get("mountpoint") or ""
        fs = (dev.get("fstype") or "").lower()
        is_esp = ptype == ESP_GUID
        looks_esp = bool(mnt) and ("efi" in mnt.lower() or mnt.rstrip("/") in ("/boot", "/efi"))
        if name and (is_esp or looks_esp):
            out.append((name, mnt, fs))
    return out


def find_refind_dirs(root):
    dirs = []
    seen = set()
    for rel in ("EFI/refind", "EFI/BOOT", "efi/refind", "efi/boot", "EFI/Refind"):
        d = os.path.join(root, rel)
        if not os.path.isdir(d):
            continue
        real = os.path.realpath(d).lower()
        if real in seen:
            continue
        low = [n.lower() for n in os.listdir(d)]
        if "refind.conf" in low or any(n.startswith("refind") and n.endswith(".efi") for n in low):
            dirs.append(d)
            seen.add(real)
    return dirs


def collect_roots():
    """返回 [(来源名, 挂载点, 是否本脚本临时挂载)]。

    查找顺序：
    1) Linux 常见 ESP 挂载点 /boot/efi、/efi、/boot，以及根目录（兼容装在 /EFI/refind）；
    2) /proc/self/mountinfo 里已挂载的 FAT 分区；
    3) lsblk 标出的 ESP 分区；未挂载的临时挂到 refind-next-* 目录，用完卸载。
    """
    candidates = []

    def add(path, source=None, created=False, device=None):
        if not path or not os.path.isdir(path):
            return
        candidates.append((source or path, path, created, device))

    # 1) 常见位置
    for p in KNOWN_ROOTS:
        add(p, source=p)

    # 2) 已挂载的 FAT 分区（只收 EFI/boot 相关路径，避免误扫 U 盘）
    for mp in _fat_mountpoints():
        low = mp.lower()
        if "efi" in low or low.rstrip("/") in ("/boot", "/efi"):
            add(mp, source=mp)

    # 3) lsblk 找到的 ESP 分区
    for name, mnt, fs in _lsblk_esp_partitions():
        device = "/dev/" + name
        if mnt:
            add(mnt, source=device)
        else:
            tmp = tempfile.mkdtemp(prefix="refind-next-")
            r = _run(["mount", "-t", "vfat", device, tmp])
            if r.returncode == 0 and os.path.isdir(tmp):
                add(tmp, source=device, created=True, device=device)
            else:
                print("[警告] 无法临时挂载 %s：%s" % (device, (r.stderr or r.stdout).strip()))
                shutil.rmtree(tmp, ignore_errors=True)

    roots = []
    seen = set()
    for source, path, created, device in candidates:
        real = os.path.realpath(path)
        if real in seen:
            if created:
                _run(["umount", path])
                shutil.rmtree(path, ignore_errors=True)
            continue
        seen.add(real)
        roots.append((device or source, path, created))
    return roots


def cleanup_roots(roots):
    for dev, mnt, created in roots:
        if created:
            _run(["umount", mnt])
            shutil.rmtree(mnt, ignore_errors=True)


def decode_var(data):
    try:
        return data.decode("utf-16-le", errors="replace").rstrip("\x00")
    except Exception:
        return ""


def read_previous(root, dirs):
    # rEFInd 官方 use_nvram false 时只从 EFI/refind/vars/ 读写 PreviousBoot；
    # 根目录 refind-vars/ 是早期遗留的冗余副本，不再读写。
    paths = [os.path.join(d, "vars", VAR_NAME) for d in dirs]
    for p in paths:
        if os.path.isfile(p):
            with open(p, "rb") as f:
                return decode_var(f.read()), p
    return None, None


def write_previous(root, dirs, value):
    data = value.encode("utf-16-le") + b"\x00\x00"
    written = []
    for d in dirs:
        vdir = os.path.join(d, "vars")
        os.makedirs(vdir, exist_ok=True)
        p = os.path.join(vdir, VAR_NAME)
        with open(p, "wb") as f:
            f.write(data)
        written.append(p)
    return written


def conf_files(dirs):
    """rEFInd 目录下所有实际配置文件（排除 ._ AppleDouble 等隐藏伴生文件）。"""
    out = []
    for d in dirs:
        for n in sorted(os.listdir(d)):
            if n.startswith("._") or not n.lower().endswith(".conf"):
                continue
            out.append(os.path.join(d, n))
    return out


def config_lines(dirs):
    """按 rEFInd 真实解析顺序返回 (文件路径, 行号, 行内容)。
    - 主配置固定是 refind.conf（源码 CONFIG_FILE_NAME）。
    - 只有主配置里的 include 生效；被 include 文件里的 include 不再生效（源码
      config.c 中 include 仅在 FileName == ConfigFilename 时处理）。
    - include 路径相对 rEFInd 目录，兼容反斜杠与引号。
    """
    if not dirs:
        return []
    main = os.path.join(dirs[0], "refind.conf")
    if not os.path.isfile(main):
        return []
    out = []
    seen = set()

    def expand(path, allow_include):
        real = os.path.realpath(path)
        if real in seen:
            return
        seen.add(real)
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                lines = fh.readlines()
        except OSError:
            return
        base = os.path.dirname(path)
        for lineno, line in enumerate(lines, 1):
            m = re.match(r"^\s*include\s+(\S+)", line, re.I)
            if m and allow_include:
                inc = m.group(1).strip().strip('"\'')
                inc = inc.replace("\\", "/")
                inc_path = inc if os.path.isabs(inc) else os.path.join(base, inc)
                expand(inc_path, False)   # 被 include 的文件里 include 不再生效
            else:
                out.append((path, lineno, line.rstrip("\r\n")))

    expand(main, True)
    return out


def active_use_nvram(dirs):
    """返回 (配置文件路径, 生效行, 布尔值)。
    只解析 refind.conf 及其 include 链；同一 token 以最后一次出现为准
    （rEFInd 顺序解析，后值覆盖前值）。未出现 => 内部默认 true。
    """
    src = line = None
    val = None
    for f, lineno, text in config_lines(dirs):
        m = re.match(r"^\s*use_nvram\s+(\S+)", text, re.I)
        if m:
            src, line = f, text
            val = m.group(1).lower() in ("true", "on", "1")
    if src is None:
        return None, None, True
    return src, line, val


def use_nvram_line(dirs):
    return active_use_nvram(dirs)[1]


def detect_use_nvram(dirs):
    return active_use_nvram(dirs)[2]


def config_path(dirs):
    return os.path.join(dirs[0], CONFIG_NAME) if dirs else None


def load_config(dirs):
    cfg = {}
    p = config_path(dirs)
    if p and os.path.isfile(p):
        try:
            with open(p, encoding="utf-8") as f:
                cfg = json.load(f)
            cfg.pop(NOTE_KEY, None)  # 说明键不是别名，不参与任何操作
        except Exception as e:
            print("[警告] 无法读取 %s：%s" % (p, e))
    return cfg


def save_config(dirs, cfg):
    """保存自定义启动项记录；记录为空时删除文件（无捕获就不该有这个文件）。"""
    p = config_path(dirs)
    if not p:
        return None
    if not cfg:
        if os.path.isfile(p):
            os.remove(p)
        return None
    out = {NOTE_KEY: CONFIG_NOTE}
    out.update(cfg)
    with open(p, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, indent=2)
        f.write("\n")
    return p


def resolve_target(cfg, name):
    key = name.strip().lower()
    for k, v in cfg.items():
        if k.lower() == key:
            return v
    # 不再内置 macos/windows/linux 之类的默认别名；命令行直接用 rEFInd 菜单标题
    return name.strip()


_VOL_LABEL_CACHE = {}


def _is_guid(s):
    """判断是否为 GPT 分区 GUID（XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX，可带花括号）。"""
    return bool(re.fullmatch(
        r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
        (s or "").strip().strip("{}")))


# rEFInd GetVolumeName() 的回退规则：FsName → PartName（排除下列通用名）→ "<类型> volume"。
_ESP_TYPE_GUID = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
REFIND_IGNORE_PART_NAMES = {"microsoft basic data", "linux filesystem", "apple hfs/hfs+"}
_FAKE_VOLUME_NAMES = {"", "no name", "untitled", "unnamed", "new volume"}


def resolve_volume_label(v):
    """把 menuentry volume 行的值转成 rEFInd 标题里 from 后面显示的卷名。
    普通卷名原样返回；GUID 用 lsblk 反查 PARTUUID/UUID，按卷标 → 分区名 →
    ESP 固定回退 → 文件系统类型 + " volume" 取值。卷标为空时 rEFInd 不会叫
    "no name"，无卷标 ESP 显示 "EFI System Partition"。"""
    s = (v or "").strip()
    if not s:
        return ""
    if not _is_guid(s):
        return s
    key = s.strip("{}").upper()
    if key in _VOL_LABEL_CACHE:
        return _VOL_LABEL_CACHE[key]
    label = ""
    try:
        out = subprocess.check_output(
            ["lsblk", "-J", "-o", "NAME,PARTUUID,UUID,LABEL,PARTLABEL,FSTYPE,PARTTYPE"],
            stderr=subprocess.DEVNULL)
        devices = json.loads(out.decode("utf-8", "replace")).get("blockdevices", [])
        # 递归展开 children：GUID 对应分区在 lsblk 树里是 children 节点
        for dev in _iter_block_devices(devices):
            if ((dev.get("partuuid") or "").upper() == key or
                    (dev.get("uuid") or "").upper() == key):
                name = (dev.get("label") or "").strip()
                if name.lower() not in _FAKE_VOLUME_NAMES:
                    label = name
                if not label:
                    part = (dev.get("partlabel") or "").strip()
                    if part and part.lower() not in REFIND_IGNORE_PART_NAMES:
                        label = part
                if not label and (dev.get("parttype") or "").upper() == _ESP_TYPE_GUID:
                    label = "EFI System Partition"
                if not label:
                    fs = (dev.get("fstype") or "").strip()
                    if fs:
                        label = fs + " volume"
                break
    except Exception:
        label = ""
    _VOL_LABEL_CACHE[key] = label
    return label


def _brace_delta(text):
    """统计一行里未被注释或引号包裹的 { } 净差（用于跟踪 menuentry 块深度）。"""
    delta = 0
    quote = None
    for ch in text:
        if quote:
            if ch == quote:
                quote = None
            continue
        if ch in ('"', "'"):
            quote = ch
        elif ch == '#':
            break
        elif ch == '{':
            delta += 1
        elif ch == '}':
            delta -= 1
    return delta


def parse_menu_entries(dirs):
    """从生效配置链里解析出 rEFInd 真实显示的 menuentry 启动项。

    与 rEFInd 行为一致：只按 disabled 过滤（写了 disabled 的项一律无视），
    不按标题名做去重。同名项按"完整注入标题"（标题 + 反查后的卷名）处理：
    - 完整标题完全相同 → 只留排在最前的那个（rEFInd 遇相同标题只认前一个）；
    - 同名但卷不同 → 都保留，显示名加 " (卷名)" 区分；
    - 同名且其中一个 disabled → 禁用项被丢弃，剩下的按单项显示，不加卷名标注。
    最后并入 refind-nextboot-aliases.json 的自定义别名，按完整标题去重。
    返回 [{value, label, source, vol}, ...]；配置项的 value 是短标题，注入时再升级。
    """
    titles = []
    current = None
    depth = 0  # 当前 menuentry 块的大括号深度；submenuentry 的嵌套会增加它
    for f, lineno, text in config_lines(dirs):
        # menuentry "标题" {  —— 标题可能含空格/括号；也兼容单引号
        m = re.match(r'^\s*menuentry\s+["\']([^"\']+)["\']', text, re.I)
        if m:
            title = m.group(1)
            current = {"value": title, "label": title, "source": "配置"}
            titles.append(current)
            depth = _brace_delta(text)
            # 兼容 menuentry "x" { disabled } 写在同一行的情况
            if re.search(r'\bdisabled\b', text[text.find(title) + len(title):], re.I):
                current["_disabled"] = True
            continue
        if current is not None:
            # 只有主块级（depth==1）的 disabled 才禁用整个 menuentry；
            # submenuentry 内的 disabled 只禁用那个子项，不影响主项。
            if depth == 1 and re.match(r'^\s*disabled\b', text, re.I):
                current["_disabled"] = True
                current = None
                depth = 0
                continue
            # 主块级的 volume 行决定 rEFInd 拼标题时 'from' 后面的卷名。
            # 没写 volume 就不写 from；写了 GUID 则反查分区名，不能写 GUID 原文。
            if depth == 1:
                vm = re.match(r'^\s*volume\s+(.+?)\s*$', text, re.I)
                if vm:
                    v = vm.group(1).strip()
                    if len(v) >= 2 and v[0] in ('"', "'") and v[-1] == v[0]:
                        v = v[1:-1]
                    current["vol"] = resolve_volume_label(v)
            depth += _brace_delta(text)
            if depth <= 0:
                current = None
                depth = 0

    # 1) 只丢弃 disabled 项——全程不按标题名判断，杜绝"禁用项连坐同名正常项"。
    titles = [t for t in titles if not t.pop("_disabled", False)]

    # 2) 按完整注入标题去重：完全相同只留最前一个。
    #    卷名已由 resolve_volume_label 反查，GUID 与直接写的同名卷在这里归一。
    def full_key(t):
        return injected_title(t["value"], t.get("vol", "")).lower()

    seen_full = set()
    kept = []
    for t in titles:
        k = full_key(t)
        if k in seen_full:
            continue
        seen_full.add(k)
        kept.append(t)
    titles = kept

    # 3) 同名（裸标题相同）且多项均启用 → 显示名加 " (卷名)" 区分；单项不加。
    #    没写 volume 的那项保持裸标题，与有卷项自然区分。
    name_count = {}
    for t in titles:
        k = t["value"].lower()
        name_count[k] = name_count.get(k, 0) + 1
    for t in titles:
        vol = t.get("vol", "")
        if name_count[t["value"].lower()] > 1 and vol:
            t["label"] = "%s (%s)" % (t["value"], vol)

    # 4) 并入捕获记录：自定义项的 value 已是完整标题串，按完整标题去重。
    #    已有同名配置项（完整标题相同）时不再追加，避免重复显示同一启动项。
    #    自定义项只显示用户取的名字，显示层不额外加任何自定义项标记。
    cfg = load_config(dirs)
    for alias, value in cfg.items():
        value = (value or "").split("\x00", 1)[0].strip()
        if not value:
            continue
        k = value.lower()
        if k in seen_full:
            continue
        seen_full.add(k)
        titles.append({"value": value, "label": alias, "source": "自定义"})
    return titles


def _conf_titles(dirs):
    """配置里真实启用的启动项标题（小写集合）。"""
    return {t["value"].lower() for t in parse_menu_entries(dirs) if t["source"] == "配置"}


def _conf_injected_titles(dirs):
    """配置项按各自 volume 行构造出的完整注入标题列表。"""
    return [injected_title(t["value"], t.get("vol", ""))
            for t in parse_menu_entries(dirs) if t["source"] == "配置"]


def current_value(entries):
    """rEFInd 当前会读到的启动项字符串（用于默认高亮）。"""
    if not entries:
        return ""
    cur, _ = read_previous(entries[0][1], entries[0][2])
    return cur.split("\x00", 1)[0].strip() if cur else ""


def extract_volume(cur):
    """从 PreviousBoot 完整标题里提取卷名（仅作信息展示/测试保留，注入时绝不用）。"""
    if not cur:
        return ""
    s = cur.split("\x00", 1)[0].strip()
    m = re.search(r".*\sfrom\s+(.+)$", s, re.I)
    return m.group(1).strip() if m else ""


def injected_title(title, vol):
    """把 menuentry 短标题构造成 rEFInd 真实菜单标题：写了 volume 就带 from。"""
    t = "Boot " + title
    if vol:
        t += " from " + vol
    return t


def _match_current(cur, value):
    """rEFInd StriSubCmp(PreviousBoot, Title)：cur 是子串，value 是母串。"""
    if not cur or not value:
        return False
    return cur.lower().strip() in value.lower().strip()


def menu_items(entries):
    """返回 (启动项列表, 当前启动项)。
    配置项的 value 升级为完整注入标题；捕获项保持 rEFInd 写回的完整串。
    候选只包含配置 menuentry + 已捕获自定义项，未录入的自动项不补进来。
    当前项用 current 字段标记，首次命中即停。"""
    cur = current_value(entries)
    raw = parse_menu_entries(entries[0][2]) if entries else []
    items = []
    for t in raw:
        t = dict(t)
        if t["source"] == "配置":
            t["value"] = injected_title(t["value"], t.get("vol", ""))
        items.append(t)
    if cur:
        for t in items:
            if _match_current(cur, t["value"]):
                t["current"] = True
                break
    return items, cur


CURRENT_MARK = "  ← 当前"  # 当前启动项标记


def item_tags(t):
    """只返回当前项的箭头标记，不进 label 主体，避免破坏对齐与反查。"""
    return CURRENT_MARK if t.get("current") else ""


def enable_disk_vars(dirs):
    changed = []
    active_file = active_use_nvram(dirs)[0]
    targets = [active_file] if active_file else [os.path.join(dirs[0], "refind.conf")] if dirs else []
    for f in targets:
        if not os.path.isfile(f):
            print("[警告] 没找到 %s，跳过" % f)
            continue
        with open(f, encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
        bak = f + ".bak"
        if not os.path.exists(bak):
            shutil.copy2(f, bak)
        out = []
        done = False
        for line in lines:
            if re.match(r"^\s*use_nvram\s+", line, re.I):
                out.append("use_nvram false\n")
                done = True
            else:
                out.append(line)
        if not done:
            out.insert(0, "use_nvram false\n")
        with open(f, "w", encoding="utf-8") as fh:
            fh.writelines(out)
        changed.append((f, bak))
    return changed


def do_show(entries):
    if not entries:
        print("没有找到 rEFInd 安装。")
        return
    for dev, root, dirs in entries:
        cur, p = read_previous(root, dirs)
        nv = detect_use_nvram(dirs)
        print("磁盘/挂载点: %s" % dev)
        print("  rEFInd 目录: %s" % ", ".join(dirs))
        conf, line, _ = active_use_nvram(dirs)
        print("  生效配置: %s" % (conf if conf else "(未找到显式 use_nvram，使用内部默认)"))
        print("  use_nvram 行: %s" % (line if line else "(未设置 => 内部默认 true)"))
        print("  存储方式: %s" % ("NVRAM (本工具无法直接修改，建议执行 enable-disk-vars)" if nv else "磁盘 vars 文件"))
        print("  当前 PreviousBoot(完整): %s" % (repr(cur) if cur else "(无)"))
        if cur:
            print("  rEFInd 实际读取到: %s" % repr(cur.split("\x00", 1)[0]))
        if p:
            with open(p, "rb") as fh:
                raw = fh.read(80)
            print("  原始字节前 80: %s" % raw.hex(" "))
            print("  来源: %s" % p)


def do_list(entries):
    if not entries:
        print("没有找到 rEFInd 安装。")
        return
    for dev, root, dirs in entries:
        print("磁盘 %s -> %s" % (dev, ", ".join(dirs)))
        cfg = load_config(dirs)
        print("  目标映射: %s" % json.dumps(cfg, ensure_ascii=False))


def do_set(entries, name, raw=False):
    if not entries:
        sys.exit("错误：没有找到 rEFInd 安装（ESP 上找不到 EFI/refind）。")
    target = name if raw else resolve_target(load_config(entries[0][2]), name)
    # rEFInd 的写文件不会截断，文件里可能有历史残留；取第一个 NUL 前的有效字符串。
    target = target.split("\x00", 1)[0].strip()
    if not raw:
        # 命令行 set：别名解析后若是配置短标题，按该项自己的 volume 升级为完整标题。
        for t in parse_menu_entries(entries[0][2]):
            if t["source"] == "配置" and t["value"].lower() == target.lower():
                target = injected_title(t["value"], t.get("vol", ""))
                break
    if not target:
        sys.exit("错误：目标为空")
    total = 0
    for dev, root, dirs in entries:
        if detect_use_nvram(dirs):
            print("[警告] %s 的 refind.conf 未设置 use_nvram false，磁盘文件可能不生效。" % dev)
            print("       请先执行：sudo ./refind-next-linux.sh enable-disk-vars")
        old, _ = read_previous(root, dirs)
        written = write_previous(root, dirs, target)
        total += len(written)
        print("%s: %s -> %s" % (dev, repr(old) if old else "(无)", repr(target)))
        for p in written:
            print("  写入 %s" % p)
        # 回读验证：确认 rEFInd 真正会读到的那个 vars 文件确实写进去了
        verify, vpath = read_previous(root, dirs)
        vmsg = repr(verify.split("\x00", 1)[0]) if verify else "(读不到)"
        ok = bool(verify) and verify.split("\x00", 1)[0].strip() == target
        print("  回读验证: %s %s" % ("成功" if ok else "失败", vmsg))
        if not ok:
            print("  [警告] 该位置回读不符，写入可能未落盘（挂载点权限/只读？）。")
    print("完成，共写入 %d 个位置。下次启动将默认进入匹配 “%s” 的项；之后 rEFInd 会自动恢复“上次启动”习惯。" % (total, target))


def do_capture(entries, alias):
    if not entries:
        sys.exit("错误：没有找到 rEFInd 安装。")
    cur, _ = read_previous(entries[0][1], entries[0][2])
    if not cur:
        sys.exit("错误：当前 PreviousBoot 为空，无法捕获。")
    cur = cur.split("\x00", 1)[0].strip()  # 只取 rEFInd 实际会读到的那一段
    if not cur:
        sys.exit("错误：PreviousBoot 的有效部分为空，无法捕获。")
    cfg = load_config(entries[0][2])
    cfg[alias.strip().lower()] = cur
    p = save_config(entries[0][2], cfg)
    print("已记录 %s = %s" % (alias, repr(cur)))
    if p:
        print("配置文件: %s" % p)
    print("以后可用：sudo ./refind-next-linux.sh set %s" % alias)


def _current_display(entries):
    """当前 rEFInd 会读到的启动项字符串（用于菜单顶部展示）。"""
    if not entries:
        return "(未找到 rEFInd)"
    cur, _ = read_previous(entries[0][1], entries[0][2])
    return cur.split("\x00", 1)[0].strip() if cur else "(无)"


def _pause(msg="按回车继续…"):
    try:
        input(msg)
    except EOFError:
        pass


def submenu_more(entries):
    """二级菜单：更多设置。"""
    while True:
        print("\n---------- 更多设置 ----------")
        print("当前启动项: %s" % _current_display(entries))
        print(" 1) 捕获当前启动项为自定义启动项")
        print(" 2) 查看当前启动项 / 详细状态")
        print(" 3) 查看配置与自定义记录")
        print(" 4) 启用磁盘变量存储 (use_nvram false)")
        print(" 5) 删除已捕获的自定义记录")
        print(" 0) 返回主菜单")
        c = input("请选择 [0-5]: ").strip()
        if c == "0":
            return
        elif c == "1":
            if not entries:
                print("没有找到 rEFInd 安装。"); _pause(); continue
            cur = _current_display(entries)
            if cur in ("(无)", "(未找到 rEFInd)"):
                print("当前启动项为空，无法捕获。"); _pause(); continue
            # 配置里已有的项，主菜单已经能直接选，没必要再捕获
            if any(_match_current(cur, v) for v in _conf_injected_titles(entries[0][2])):
                print("当前启动项 “%s” 已在配置里，主菜单可直接选择，无需捕获。" % cur)
                _pause(); continue
            print("读到的当前启动项: %s" % repr(cur))
            alias = input("给它取个名字（可留空，直接用标题）: ").strip()
            if not alias:
                alias = cur.split()[0].lower() if cur.split() else "custom"
            cfg = load_config(entries[0][2])
            # 同名覆盖，不再累加；同一标题也去掉旧别名，避免重复项
            for k in [k for k, v in cfg.items()
                      if k.lower() == alias.lower() or (v or "").split("\x00", 1)[0].strip().lower() == cur.lower()]:
                del cfg[k]
            cfg[alias.lower()] = cur
            p = save_config(entries[0][2], cfg)
            print("已记录 %s = %s" % (alias, repr(cur)))
            if p:
                print("配置文件: %s" % p)
            _pause()
        elif c == "2":
            do_show(entries); _pause()
        elif c == "3":
            do_list(entries)
            print("\n从配置解析出的启动项（已隐藏禁用项）:")
            for t in parse_menu_entries(entries[0][2]) if entries else []:
                print("  %s  (%s)" % (t["label"], t["source"]))
            _pause()
        elif c == "4":
            changed = enable_disk_vars(entries[0][2]) if entries else []
            for f, bak in changed:
                print("已修改 %s（备份 %s）" % (f, bak))
            if not changed:
                print("没有可修改的 refind.conf")
            _pause()
        elif c == "5":
            if not entries:
                print("没有找到 rEFInd 安装。"); _pause(); continue
            cfg = load_config(entries[0][2])
            if not cfg:
                print("当前没有自定义记录。"); _pause(); continue
            print("\n已捕获的自定义记录:")
            keys = list(cfg.keys())
            for i, k in enumerate(keys, 1):
                print(" %2d) %s = %s" % (i, k, repr(cfg[k])))
            print(" a) 全部删除")
            print(" 0) 返回")
            c2 = input("选择要删除的编号: ").strip()
            if c2 == "0":
                continue
            elif c2.lower() == "a":
                cfg = {}
                print("已清空全部记录。")
            elif c2.isdigit() and 1 <= int(c2) <= len(keys):
                k = keys[int(c2) - 1]
                del cfg[k]
                print("已删除 %s" % k)
            else:
                print("无效选择。"); _pause(); continue
            p = save_config(entries[0][2], cfg)
            if p:
                print("配置文件: %s" % p)
            _pause()
        else:
            print("无效选择。")


def _normal_numbers(count):
    """生成 count 个普通编号：跳过 10 的倍数（1..9,11..19,21..）。"""
    nums = []
    n = 1
    while len(nums) < count:
        if n % 10 != 0:
            nums.append(n)
        n += 1
    return nums


def _reboot_now():
    """写入完成后立即重启（脚本以 root 运行）。"""
    print("\n>>> 正在重启，目标系统将在下次启动进入…")
    time.sleep(1)
    # shutdown -r now 最稳；兼容常见 Linux/macOS
    for cmd in (["/sbin/shutdown", "-r", "now"], ["shutdown", "-r", "now"]):
        try:
            subprocess.run(cmd, check=False, timeout=10)
            break
        except FileNotFoundError:
            continue
        except Exception as e:
            print("[警告] 重启命令失败：%s" % e)
            break


# ---------- 供 .app 调用的机器接口（无交互） ----------

def app_list(entries):
    """输出制表符分隔的启动项：编号<TAB>显示名<TAB>真实标题<TAB>是否当前项。供 AppleScript 解析。"""
    items, cur = menu_items(entries)
    nums = _normal_numbers(len(items))
    for num, t in zip(nums, items):
        is_cur = bool(t.get("current"))
        mark = "1" if is_cur else "0"
        shown = t["label"] + item_tags(t)
        print("%d\t%s\t%s\t%s" % (num, shown, t["value"], mark))


def app_set(entries, num_str, reboot):
    """按 app-list 给出的编号设置下次启动；reboot=1 时写入后立即重启。"""
    if not entries:
        print("ERR:没有找到 rEFInd 安装")
        return
    items, _ = menu_items(entries)
    nums = _normal_numbers(len(items))
    try:
        v = int(num_str)
    except ValueError:
        print("ERR:无效编号")
        return
    if v not in nums:
        print("ERR:编号不在列表")
        return
    target = items[nums.index(v)]["value"]
    do_set(entries, target, raw=True)
    print("[完成] 已注入完整标题：%s" % target)
    if reboot:
        _reboot_now()


# ---------- App「更多设置」用的机器接口 ----------

def app_status(entries):
    if not entries:
        print("没有找到 rEFInd 安装。")
        return
    cur = current_value(entries)
    print("当前启动项: %s" % (cur if cur else "(无)"))
    for dev, root, dirs in entries:
        conf, line, nv = active_use_nvram(dirs)
        print("磁盘/挂载点: %s" % dev)
        print("  rEFInd 目录: %s" % ", ".join(dirs))
        print("  存储方式: %s" % ("NVRAM (脚本不能改)" if nv else "磁盘 vars 文件"))
        print("  use_nvram 行: %s" % (line if line else "(未设置 => 内部默认 true)"))
        p = config_path(dirs)
        print("  自定义记录: %s" % (p if p and os.path.isfile(p) else "(无)"))


def app_capture(entries, alias):
    """把当前启动项捕获为自定义记录；配置里已有的项无需捕获。"""
    if not entries:
        print("ERR:没有找到 rEFInd 安装")
        return
    cur = current_value(entries)
    if not cur:
        print("ERR:当前启动项为空，无法捕获")
        return
    if any(_match_current(cur, v) for v in _conf_injected_titles(entries[0][2])):
        print("[跳过] 当前启动项已在配置里，主菜单可直接选，无需捕获。")
        return
    alias = (alias or "").strip().lower()
    if not alias:
        alias = cur.split()[0].lower() if cur.split() else "custom"
    cfg = load_config(entries[0][2])
    for k in [k for k, v in cfg.items()
              if k.lower() == alias.lower() or (v or "").split("\x00", 1)[0].strip().lower() == cur.lower()]:
        del cfg[k]
    cfg[alias] = cur
    p = save_config(entries[0][2], cfg)
    print("[完成] 已记录 %s = %s" % (alias, repr(cur)))
    if p:
        print("配置文件: %s" % p)


def app_config_list(entries):
    """输出自定义记录：编号<TAB>别名<TAB>真实标题。"""
    if not entries:
        return
    cfg = load_config(entries[0][2])
    for i, (k, v) in enumerate(cfg.items(), 1):
        print("%d\t%s\t%s" % (i, k, (v or "").split("\x00", 1)[0].strip()))


def app_delete(entries, selector):
    if not entries:
        print("ERR:没有找到 rEFInd 安装")
        return
    cfg = load_config(entries[0][2])
    if not cfg:
        print("[完成] 当前没有自定义记录。")
        return
    keys = list(cfg.keys())
    sel = (selector or "").strip().lower()
    if sel == "all":
        cfg = {}
        print("[完成] 已清空全部记录。")
    elif sel.isdigit() and 1 <= int(sel) <= len(keys):
        k = keys[int(sel) - 1]
        del cfg[k]
        print("[完成] 已删除 %s" % k)
    else:
        print("ERR:无效选择")
        return
    save_config(entries[0][2], cfg)


def interactive(entries):
    """主菜单：循环运行，实时列出真实启动项，按 0 退出。
    普通编号 = 只设置下次启动；重启编号(普通×10) = 设置后立即重启。"""
    while True:
        print("\n========== rEFInd 下次启动工具 ==========")
        print("当前启动项: %s" % _current_display(entries))
        items, _ = menu_items(entries)
        nums = _normal_numbers(len(items))
        print("\n下次启动进入:")
        print("  编号) 系统              编号×10 = 立即重启")
        for num, t in zip(nums, items):
            tail = item_tags(t)
            print("  %2d) %-18s %3d) 重启进入%s" % (num, t["label"], num * 10, tail))
        print("  m) 更多设置（捕获当前系统 / 命名 / 状态）")
        print("  0) 退出")
        c = input("\n请选择: ").strip()
        if c == "0":
            print("已退出。")
            return
        elif c.lower() == "m":
            submenu_more(entries)
            continue
        elif c.isdigit():
            v = int(c)
            restart = False
            # 判断是重启编号（某普通编号×10）还是普通编号
            if v % 10 == 0 and v // 10 in nums:
                restart = True
                num = v // 10
            elif v in nums:
                num = v
            else:
                print("无效选择。")
                continue
            target = items[nums.index(num)]["value"]
            print()
            do_set(entries, target, raw=True)
            print("\n[完成] 下次启动将进入：%s" % target)
            if restart:
                _reboot_now()
                return
            _pause("按回车返回主菜单…")
        else:
            print("无效选择。")


def main():
    ap = argparse.ArgumentParser(description="设置 rEFInd 的下一次启动系统（只影响下一次）")
    ap.add_argument("action", nargs="?", choices=["show", "set", "capture", "list", "enable-disk-vars",
                                                  "app-list", "app-set", "app-status", "app-capture",
                                                  "app-config-list", "app-delete"],
                    help="动作；不填则进入交互菜单")
    ap.add_argument("name", nargs="?", help="目标系统别名或 rEFInd 菜单标题子串")
    ap.add_argument("--reboot", nargs="?", const="1", default="0",
                    help="app-set 时写入后立即重启；可写 --reboot 或 --reboot=1，--reboot=0 为否")
    args = ap.parse_args()

    if os.geteuid() != 0:
        sys.exit("请用 sudo 运行：sudo python3 %s [动作] [目标]（或直接用 ./refind-next-linux.sh）" % sys.argv[0])

    action, name = args.action, args.name

    roots = collect_roots()
    entries = []
    for dev, mnt, created in roots:
        dirs = find_refind_dirs(mnt)
        if dirs:
            entries.append((dev, mnt, dirs))
    try:
        if action is None:
            # 无参数：进入循环交互菜单
            interactive(entries)
            return
        if action == "app-list":
            app_list(entries)
            return
        if action == "app-set":
            do_reboot = str(args.reboot).lower() in ("1", "true", "yes")
            app_set(entries, name or "", do_reboot)
            return
        if action == "app-status":
            app_status(entries)
            return
        if action == "app-capture":
            app_capture(entries, name or "")
            return
        if action == "app-config-list":
            app_config_list(entries)
            return
        if action == "app-delete":
            app_delete(entries, name or "")
            return
        if action in ("set", "capture") and not name:
            name = input("输入目标（启动项标题或别名）: ").strip()
            if not name:
                sys.exit("目标不能为空")
        if action == "show":
            do_show(entries)
        elif action == "list":
            do_list(entries)
        elif action == "set":
            do_set(entries, name)
        elif action == "capture":
            do_capture(entries, name)
        elif action == "enable-disk-vars":
            changed = enable_disk_vars(entries[0][2]) if entries else []
            if changed:
                for f, bak in changed:
                    print("已修改 %s（备份 %s）" % (f, bak))
            else:
                print("没有可修改的 refind.conf")
    finally:
        cleanup_roots(roots)


if __name__ == "__main__":
    main()
