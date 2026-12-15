#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
refind-next.py -- 在 macOS 上设置 rEFInd 的下一次启动系统。

原理：rEFInd 用 EFI 变量 PreviousBoot (GUID 36d08fa7-cf0b-42f5-8f14-68df73ed3740)
记录“上次启动的项”。默认 refind.conf 里 use_nvram false，所以这个变量实际是 ESP 上
EFI/refind/vars/PreviousBoot 这个文件（UTF-16LE + NUL 结尾）。改它即可实现“只改下一次”，
因为目标系统启动后 rEFInd 会照常把真实的启动项名称写回去。

用法：
  sudo python3 refind-next.py              # 交互式菜单（循环；实时列出配置里的真实启动项）
  sudo python3 refind-next.py show         # 查看当前 PreviousBoot
  sudo python3 refind-next.py set "标题"    # 下次启动进入标题匹配的项（命令行用）
  sudo python3 refind-next.py capture 别名  # 把当前启动项记录为别名（命令行用）
  sudo python3 refind-next.py list         # 列出找到的 rEFInd、目标映射
  sudo python3 refind-next.py enable-disk-vars  # 把 refind.conf 改成 use_nvram false

交互菜单：主菜单实时解析 refind.conf（含 include）里的 menuentry 列出真实启动项
（禁用项已隐藏），编号跳过 10 的倍数（1..9,11..）。
  输入普通编号  -> 设为下次启动，回到菜单
  输入编号×10   -> 设为下次启动并立即重启（如 1->10、11->110）
  m -> 更多设置（捕获当前启动项、自定义别名、查看状态）；0 -> 退出
"""

import argparse
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

VAR_NAME = "PreviousBoot"
CONFIG_NAME = "refind-nextboot-aliases.json"
NOTE_KEY = "_note"
CONFIG_NOTE = "此文件由 NextBoot 工具自动生成：记录 rEFInd 自定义别名到启动项标题的映射。删除不影响 rEFInd 启动，但会丢失这些别名记录。"


def _run(cmd, **kwargs):
    return subprocess.run(cmd, capture_output=True, text=True, **kwargs)


def esp_devices():
    """从 diskutil list 找出所有 EFI System Partition 的 device identifier。"""
    out = subprocess.check_output(["diskutil", "list"], text=True)
    devs = []
    for line in out.splitlines():
        m = re.match(r"^\s*\d+:\s+(.+?)\s{2,}(disk\d+s\d+)\s*$", line)
        if m and m.group(1).strip().upper().startswith("EFI"):
            devs.append(m.group(2))
    return devs


def disk_mount_info(dev):
    try:
        data = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", dev]))
    except Exception:
        return False, None
    return bool(data.get("Mounted")), data.get("Mount Point") or data.get("MountPoint")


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
    """返回 [(dev, mountpoint, we_mounted_it)]，以及需要清理的临时挂载点。"""
    roots = []
    for dev in esp_devices():
        mounted, mp = disk_mount_info(dev)
        if mounted and mp and os.path.isdir(mp):
            roots.append((dev, mp, False))
            continue
        mnt = tempfile.mkdtemp(prefix="refind-next-")
        r = _run(["diskutil", "mount", "-mountPoint", mnt, "/dev/" + dev])
        if r.returncode == 0 and os.path.isdir(mnt):
            roots.append((dev, mnt, True))
        else:
            print("[警告] 无法挂载 %s：%s" % (dev, (r.stderr or r.stdout).strip()))
            shutil.rmtree(mnt, ignore_errors=True)
    # 兼容旧式 refind-install --notesp：rEFInd 装在 macOS 根目录 /EFI/refind
    roots.append(("macOS-root", "/", False))
    return roots


def cleanup_roots(roots):
    for dev, mnt, created in roots:
        if created:
            _run(["diskutil", "unmount", "/dev/" + dev])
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
    """rEFInd 目录下所有实际配置文件（排除 macOS 的 ._ AppleDouble）。"""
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


# rEFInd GetVolumeName() 的回退规则（lib.c）：
#   FsName（文件系统卷标）→ PartName（GPT 分区名，排除下列通用名）→ "<大小><类型> volume" → ...
# 对应 diskutil -plist：VolumeName → IORegistryEntryName → Content/文件系统类型。
# 注意：分区无卷标时 rEFInd 绝不会叫 "no name"，而是回退到 GPT 分区名
#       （ESP 即 "EFI System Partition"，菜单里被宽度截断成 "efi system pr…"）。
REFIND_IGNORE_PART_NAMES = {"microsoft basic data", "linux filesystem", "apple hfs/hfs+"}
_FAKE_VOLUME_NAMES = {"", "no name", "unnamed", "new volume"}
# diskutil 对无法识别的文件系统（btrfs/ext4/xfs 等）会用 "Untitled"/"Untitled 3" 占位，
# 这不是 GPT 分区名，绝不能当卷名用。精确匹配 "untitled" 不够，"Untitled 3" 会漏网。
_FAKE_VOLUME_RE = re.compile(r"^untitled(?:\s+\d+)?$", re.I)


def _is_fake_volume_name(name):
    n = (name or "").strip().lower()
    return n in _FAKE_VOLUME_NAMES or bool(_FAKE_VOLUME_RE.match(n))


def _guid_to_gpt_bytes(guid):
    """把标准 GUID 字符串转成 GPT 分区条目里的 16 字节（前 3 段小端序）。"""
    h = guid.strip().replace("-", "").upper()
    raw = bytes.fromhex(h)
    # 标准 GUID: Data1(4) Data2(2) Data3(2) Data4(8)，前 3 段在 GPT 里按小端存
    return (raw[0:4][::-1] + raw[4:6][::-1] + raw[6:8][::-1] + raw[8:16])


# GPT 分区条目偏移：0x00 类型GUID、0x10 唯一GUID(PARTUUID)、0x20 起始LBA、0x38 分区名(72B UTF-16LE)
_GPT_ENTRY_TYPE = 0x00
_GPT_ENTRY_UNIQUE = 0x10
_GPT_ENTRY_START_LBA = 0x20
_GPT_ENTRY_NAME = 0x38


def _open_whole_disk(whole_disk):
    """打开整块裸设备供 GPT/FAT 读取；rdisk 优先，失败退回 disk。调用方负责关闭。"""
    for dev in ("/dev/r" + whole_disk, "/dev/" + whole_disk):
        try:
            return open(dev, "rb"), dev
        except OSError:
            continue
    return None, None


def read_gpt_entry(guid, whole_disk=None):
    """按 PARTUUID 从物理磁盘 GPT 表读分区条目，返回 dict:
       { name, start_lba, type_guid(bytes) }；找不到/读不到返回 None。
    这是 rEFInd 与 DiskGenius 同源的底层读取，仅提权上下文有效，异常一律吞掉。
    """
    key = guid.strip("{}").upper()
    try:
        if not whole_disk:
            data = plistlib.loads(subprocess.check_output(
                ["diskutil", "info", "-plist", key], stderr=subprocess.DEVNULL))
            whole_disk = data.get("ParentWholeDisk") or ""
        if not whole_disk or not re.fullmatch(r"disk\d+", whole_disk):
            return None
        target = _guid_to_gpt_bytes(key)
        f, _dev = _open_whole_disk(whole_disk)
        if f is None:
            return None
        with f:
            f.seek(512)  # LBA1 = GPT header
            header = f.read(92)
            if len(header) < 92 or header[:8] != b"EFI PART":
                return None
            entries_lba = struct.unpack_from("<Q", header, 72)[0]
            num_entries = struct.unpack_from("<I", header, 80)[0]
            entry_size = struct.unpack_from("<I", header, 84)[0]
            if entry_size < 128 or num_entries == 0:
                return None
            base = entries_lba * 512
            for i in range(num_entries):
                f.seek(base + i * entry_size)
                ent = f.read(entry_size)
                if len(ent) < 128:
                    break
                if ent[_GPT_ENTRY_UNIQUE:_GPT_ENTRY_UNIQUE + 16] != target:
                    continue
                name = ent[_GPT_ENTRY_NAME:_GPT_ENTRY_NAME + 72].decode(
                    "utf-16-le", errors="ignore").split("\x00", 1)[0].strip()
                start_lba = struct.unpack_from("<Q", ent, _GPT_ENTRY_START_LBA)[0]
                type_guid = ent[_GPT_ENTRY_TYPE:_GPT_ENTRY_TYPE + 16]
                return {"name": name, "start_lba": start_lba, "type_guid": type_guid}
        return None
    except Exception:
        return None


def gpt_part_name(guid, whole_disk=None):
    """从 GPT 分区条目的 name 字段（UTF-16LE）读分区名。读不到返回 ""。"""
    entry = read_gpt_entry(guid, whole_disk)
    return entry["name"] if entry else ""


def fat_label_from_bpb(bpb):
    """从 512 字节 FAT 引导扇区解析卷标：0x2B 起 11 字节；校验 0x36/0x52 的 FAT 签名。
    与 Windows Get-FatLabelFromBpb / rEFInd 读法一致。非 FAT 或空卷标返回 ""。
    """
    if not bpb or len(bpb) < 0x5A:
        return ""
    tag36 = bpb[0x36:0x3E].decode("ascii", errors="ignore").rstrip("\x00 ")
    tag52 = bpb[0x52:0x5A].decode("ascii", errors="ignore").rstrip("\x00 ")
    if not tag36.startswith(("FAT12", "FAT16")) and not tag52.startswith("FAT32"):
        return ""
    # 卷标 11 字节必须是可打印 ASCII（0x20~0x7E）。无卷标的 FAT32（如 ESP）这一带
    # 存的是 BPB 其他字段，会出现 \x00\x02 之类控制字符——早先不校验就把它当名字，
    # 覆盖了本该命中的 "EFI System Partition"，导致 ESP 项的卷名标注消失。
    # 只要出现控制字符/<0x20/>0x7E 就判为无效卷标，让调用方回落到 IORegistryEntryName。
    raw = bpb[0x2B:0x36]
    if any(c < 0x20 or c > 0x7E for c in raw):
        return ""
    label = raw.decode("ascii").rstrip(" ").rstrip("\x00").strip()
    if not label or label.upper() == "NO NAME":
        return ""
    return label


def raw_fat_label(guid, whole_disk=None):
    """越过 macOS 的分区类型识别，直接从 GPT 拿到分区起始 LBA，读该分区的 FAT
    引导扇区卷标。仅提权上下文有效，读不到返回 ""。
    """
    entry = read_gpt_entry(guid, whole_disk)
    if not entry or entry["start_lba"] <= 0:
        return ""
    return fat_label_from_bpb(_read_bpb(whole_disk or "", entry["start_lba"]))


# ext2/3/4 superblock：位于分区起始 +1024 字节处；s_magic 在 superblock 内 0x38（0xEF53），
# s_volume_name 在 0x78 共 16 字节（NUL 结尾的可见 ASCII）。Bazzite 的 xbootldr 分区
# （类型 BC13C2FF）在 macOS/Windows 下都不能被系统识别文件系统，但它是 ext4，卷标存在
# superblock 里——rEFInd 正是从这里读到 "bazzite_xboot"。
_EXT_SB_OFFSET = 1024
_EXT_SB_MAGIC_OFF = 0x38
_EXT_SB_MAGIC = 0xEF53
_EXT_SB_LABEL_OFF = 0x78
_EXT_SB_LABEL_SIZE = 16


def ext_label_from_superblock(sb):
    """从 ext2/3/4 superblock（分区 +1024 起的 1024 字节）解析卷标。
    校验 s_magic=0xEF53，s_volume_name 必须全为可打印 ASCII（0x20~0x7E），
    空/控制字符/非 ext 返回 ""。与 Windows Get-ExtLabelFromSuperblock 保持一致。
    """
    if not sb or len(sb) < _EXT_SB_LABEL_OFF + _EXT_SB_LABEL_SIZE:
        return ""
    try:
        if struct.unpack_from("<H", sb, _EXT_SB_MAGIC_OFF)[0] != _EXT_SB_MAGIC:
            return ""
    except Exception:
        return ""
    raw = sb[_EXT_SB_LABEL_OFF:_EXT_SB_LABEL_OFF + _EXT_SB_LABEL_SIZE]
    name = raw.split(b"\x00", 1)[0]
    if any(c < 0x20 or c > 0x7E for c in name):
        return ""
    label = name.decode("ascii").strip()
    return label if label else ""


def raw_ext_label(guid, whole_disk=None):
    """越过系统文件系统识别，从 GPT 拿分区起始 LBA，读 ext2/3/4 superblock 卷标。
    仅提权上下文有效，读不到返回 ""。
    """
    entry = read_gpt_entry(guid, whole_disk)
    if not entry or entry["start_lba"] <= 0:
        return ""
    return ext_label_from_superblock(_read_ext_superblock(whole_disk or "", entry["start_lba"]))


_GPT_CACHE = {}   # key=(guid, whole_disk) -> read_gpt_entry dict


def resolve_volume_label(v):
    """把 menuentry volume 行的值转成 rEFInd 标题里 from 后面显示的卷名。
    - 普通卷名（非 GUID）：原样返回。
    - GUID：按 rEFInd GetVolumeName() 的回退顺序取值：
        FsName(卷标 VolumeName) → 裸读 FAT BPB 卷标 → 裸读 ext2/3/4 superblock 卷标
        → PartName(GPT 分区名) → IORegistryEntryName → "<类型> volume"。

      FAT/ext 卷标与 GPT 分区名都必须从物理磁盘裸读：btrfs/xbootldr(ext4) 等 macOS
      不认的文件系统在 diskutil 里只得到 "Untitled N" 占位名，而 rEFInd 读文件系统头
      或 GPT 得到真名——两者不一致会导致注入的完整标题匹配不上 rEFInd 菜单。
      裸读仅在提权上下文有效，失败时走回退链。

      全拿不到才返回空串，降级为 'Boot <标题>'（省略 from）。
    """
    s = (v or "").strip()
    if not s:
        return ""
    if not _is_guid(s):
        return s
    key = s.strip("{}").upper()
    if key in _VOL_LABEL_CACHE:
        return _VOL_LABEL_CACHE[key]
    label = ""
    data = None
    try:
        data = plistlib.loads(subprocess.check_output(
            ["diskutil", "info", "-plist", key], stderr=subprocess.DEVNULL))
        # 第 1 级：文件系统卷标（FsName，diskutil 可见部分）。排除空名与 Untitled N 占位名。
        name = (data.get("VolumeName") or "").strip()
        if not _is_fake_volume_name(name):
            label = name

        whole = (data.get("ParentWholeDisk") or "").strip()
        entry = None
        # 第 2 级：裸读 FAT 引导扇区卷标（FsName 的权威来源）。ESP 这类 FAT 分区在
        #         diskutil 里可能是空名/NO NAME，但 rEFInd 直接读 BPB 拿到卷标。
        # 第 2.5 级：裸读 ext2/3/4 superblock 卷标。Bazzite xbootldr（类型 BC13C2FF）
        #         macOS/Windows 都不认文件系统，卷标只在 superblock +1024 的 s_volume_name
        #         里（如 bazzite_xboot），rEFInd 正是从这里读的。
        if not label and whole:
            cache_key = (key, whole)
            if cache_key not in _GPT_CACHE:
                _GPT_CACHE[cache_key] = read_gpt_entry(key, whole)
            entry = _GPT_CACHE[cache_key]
            if entry:
                fat_label = fat_label_from_bpb(_read_bpb(whole, entry["start_lba"]))
                if fat_label:
                    label = fat_label
                if not label:
                    ext_label = ext_label_from_superblock(
                        _read_ext_superblock(whole, entry["start_lba"]))
                    if ext_label:
                        label = ext_label
        # 第 3 级：GPT 分区名（PartName，UTF-16LE）。
        if not label and entry:
            part = (entry.get("name") or "").strip()
            if part and part.lower() not in REFIND_IGNORE_PART_NAMES and not _is_fake_volume_name(part):
                label = part
        # 第 4 级：IORegistryEntryName（仅当它不是占位名/通用名时）。
        if not label and data:
            part = (data.get("IORegistryEntryName") or "").strip()
            if part and part.lower() not in REFIND_IGNORE_PART_NAMES and not _is_fake_volume_name(part):
                label = part
        # 第 5 级：文件系统类型，模仿 rEFInd 的 "<类型> volume"。
        if not label and data:
            fs = (data.get("FilesystemUserVisibleName") or data.get("Content") or "").strip()
            if fs:
                label = fs + " volume"
    except Exception:
        label = ""
    _VOL_LABEL_CACHE[key] = label
    return label


def _read_bpb(whole_disk, start_lba):
    """读分区起始 LBA 的 512 字节引导扇区；失败返回 b""（异常吞掉）。"""
    return _read_at(whole_disk, start_lba * 512, 512)


def _read_ext_superblock(whole_disk, start_lba):
    """读分区 +1024 处的 1024 字节 ext superblock；失败返回 b""（异常吞掉）。"""
    return _read_at(whole_disk, start_lba * 512 + _EXT_SB_OFFSET, 1024)


def _read_at(whole_disk, byte_offset, count):
    """从整块裸设备的字节偏移读 count 字节；失败返回 b""（异常吞掉）。"""
    if not whole_disk or byte_offset < 0:
        return b""
    try:
        f, _dev = _open_whole_disk(whole_disk)
        if f is None:
            return b""
        with f:
            f.seek(byte_offset)
            return f.read(count)
    except Exception:
        return b""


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
    返回 [{value, label, source}, ...]；配置项的 value 是短标题，注入时再升级。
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
            # 没写 volume 时 rEFInd 用 SelfVolume（refind.conf 所在 ESP），名字对所有项一样，
            # 没有区分价值，故这里只记录显式写出的 volume 值。
            # volume 可以是卷名或 GUID；rEFInd 标题里 from 后面显示的是该分区的卷名，
            # 因此写 GUID 时必须反查成卷名，不能把 GUID 原文填进 from。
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
    """配置里真实启用的启动项标题（小写集合）。判断当前项是否已录入请用 _conf_injected_titles。"""
    return {t["value"].lower() for t in parse_menu_entries(dirs) if t["source"] == "配置"}


def _conf_injected_titles(dirs):
    """配置项按各自 volume 行构造出的完整注入标题列表。
    用于判断当前启动项是否已由某个 menuentry 覆盖：只有写成 rEFInd 真实标题，
    才能和 PreviousBoot 里的完整串做单向子串匹配。"""
    return [injected_title(t["value"], t.get("vol", ""))
            for t in parse_menu_entries(dirs) if t["source"] == "配置"]


def current_value(entries):
    """rEFInd 当前会读到的启动项字符串（用于默认高亮）。"""
    if not entries:
        return ""
    cur, _ = read_previous(entries[0][1], entries[0][2])
    return cur.split("\x00", 1)[0].strip() if cur else ""


def extract_volume(cur):
    """从 rEFInd 写回的 PreviousBoot 完整标题里提取卷名（信息展示用）。
    注意：注入时绝不用它——这个 from 卷名属于上次启动项所在的卷，未必是本次目标的卷。
    注入用的卷名只来自各 menuentry 自己写的 volume 行（见 _conf_injected_titles）。"""
    if not cur:
        return ""
    s = cur.split("\x00", 1)[0].strip()
    m = re.search(r".*\sfrom\s+(.+)$", s, re.I)
    return m.group(1).strip() if m else ""


def injected_title(title, vol):
    """把配置里的 menuentry 短标题构造成 rEFInd 真实菜单标题（注入用）。
    vol 由调用方从该 menuentry 自己的 volume 行取得（GUID 已反查成卷名）：
    写了就 'Boot <标题> from <卷名>'，没写就 'Boot <标题>'（Boot 前缀已足够与自动扫描项区分）。
    注意 vol 不从 PreviousBoot 猜——那是上次启动项的卷，未必是本次目标项的卷。"""
    t = "Boot " + title
    if vol:
        t += " from " + vol
    return t


def _match_current(cur, value):
    """模拟 rEFInd 的 StriSubCmp(PreviousBoot, 菜单标题)：PreviousBoot(cur) 是子串、
    菜单标题(value) 是母串，cur 包含于 value 即命中（首次命中即停）。
    方向不能反：写成 value in cur 时，短标题/旧注入值会让当前项标记丢失。"""
    if not cur or not value:
        return False
    return cur.lower().strip() in value.lower().strip()


def menu_items(entries):
    """返回 (启动项列表, 当前启动项)。
    配置项的 value 升级为 rEFInd 真实完整标题（注入用）：卷名只取该 menuentry 自己写的
    volume 行——写了就带 ' from <卷名>'，没写就只 'Boot <标题>'。绝不从 PreviousBoot 猜卷名，
    因为那个 from 属于上次启动项所在卷，未必是本次目标的卷。捕获项的 value 已是 rEFInd
    写回的完整串，保持原样。
    当前项用 item['current']=True 标记（不写进 label），由显示层把箭头放到整行最右边，
    避免撑破中间的编号列导致重启编号错位。只标第一个匹配项，与 rEFInd 首次命中即停一致。
    候选只包含两类：配置里的 menuentry + 更多设置已捕获的自定义项。当前项若既不是配置
    固定项、也不是已捕获自定义项（即未录入的自动扫描系统），不加入候选——它本就不该
    出现在可选列表里；此时没有任何项被标记，当前项仍在菜单顶部单独展示。"""
    cur = current_value(entries)
    raw = parse_menu_entries(entries[0][2]) if entries else []
    items = []
    for t in raw:
        t = dict(t)  # 不改动 parse_menu_entries 返回的原对象
        if t["source"] == "配置":
            t["value"] = injected_title(t["value"], t.get("vol", ""))
        items.append(t)
    if cur:
        # rEFInd 首次命中即停：只标记第一个匹配的项，与它下次启动的选择一致。
        # 匹配不到就不标记，也不补项——未录入的自动项不属于候选。
        for t in items:
            if _match_current(cur, t["value"]):
                t["current"] = True
                break
    return items, cur


CURRENT_MARK = "  ← 当前"  # 当前启动项标记


def item_tags(t):
    """返回当前启动项的箭头标记，放在名字之后/行尾；
    不写进 label 主体——label 保持干净供 %-18s 对齐与 App 反查编号。"""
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
        print("磁盘: %s" % dev)
        print("  rEFInd 目录: %s" % ", ".join(dirs))
        conf, line, _ = active_use_nvram(dirs)
        print("  生效配置: %s" % (conf if conf else "(未找到显式 use_nvram，使用内部默认)"))
        print("  use_nvram 行: %s" % (line if line else "(未设置 => 内部默认 true)"))
        print("  存储方式: %s" % ("NVRAM (macOS 端脚本无法直接修改，建议执行 enable-disk-vars)" if nv else "磁盘 vars 文件"))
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
        # 命令行 set：别名解析后若是配置里的短标题，按该项自己的 volume 行升级为完整标题。
        # 卷名只认 menuentry 写出的 volume，不从 PreviousBoot 猜；没写就只加 Boot 前缀。
        # 已是完整串/捕获串的不会命中短标题集合，保持原样。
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
            print("       请先执行：sudo python3 refind-next.py enable-disk-vars")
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
    print("以后可用：sudo python3 refind-next.py set %s" % alias)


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
    # shutdown -r now 最稳；兼容 macOS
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
        # 箭头标记放在显示名末尾（App 下拉框里即最右边），
        # label 主体保持干净供反查编号。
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
        print("磁盘: %s" % dev)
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
    # cur 是完整标题；配置项按各自 volume 行构造完整标题后判断是否已存在。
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
            # 箭头标记放到整行最右边，不参与 %-18s 宽度计算，避免重启编号列错位。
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
        sys.exit("请用 sudo 运行：sudo python3 %s [动作] [目标]" % sys.argv[0])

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
