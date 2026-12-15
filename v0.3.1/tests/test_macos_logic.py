#!/usr/bin/env python3
"""macOS 脚本 v0.2.0 定稿规则逻辑测试：注入、匹配、卷名、候选、标记、对齐。

不依赖 macOS 本机环境：所有 diskutil 调用都用 mock 的 plist 数据替代，
可在任意平台的 Python 3 上运行（CI 的 ubuntu-latest 即可）。
"""
import importlib.util
import io
import os
import plistlib
import struct
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock as mocklib

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("nb", ROOT / "macos" / "refind-next.py")
nb = importlib.util.module_from_spec(spec)
sys.modules["nb"] = nb
spec.loader.exec_module(nb)

P = F = 0


def check(name, got, want):
    global P, F
    if got == want:
        P += 1
    else:
        F += 1
        print("FAIL %s:\n  got =%r\n  want=%r" % (name, got, want))


AUTO = "Boot EFI\\OC\\OpenCore.efi from EFI System Partition"
CFG_FULL = "Boot opencore from EFI"
GUID = "F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A"
MARK = nb.CURRENT_MARK

print("=== 1. _match_current 单向子串 ===")
check("完整标题命中自身", nb._match_current(CFG_FULL, CFG_FULL), True)
check("自动项不命中配置opencore", nb._match_current(AUTO, CFG_FULL), False)
check("旧短标题WIN命中完整", nb._match_current("WIN", "Boot WIN from EFI"), True)
check("Boot前缀不命中自动项", nb._match_current("Boot opencore", AUTO), False)
check("Boot前缀命中无volume项", nb._match_current("Boot opencore", CFG_FULL), True)

print("=== 2. 注入不误命中自动项 ===")
titles = ["Boot EFI\\OC\\OpenCore.efi from EFI System Partition", "Boot Windows from EFI", CFG_FULL]
check("注入只命中配置opencore",
      [t for t in titles if nb._match_current(nb.injected_title("opencore", "EFI"), t)], [CFG_FULL])

print("=== 3. GUID 反查回退链（FsName卷标->FAT裸读->GPT分区名->IORegistryEntryName->类型volume）===")
check("GUID识别", nb._is_guid(GUID), True)
check("卷名非GUID", nb._is_guid("EFI"), False)
_real_co = nb.subprocess.check_output
_real_read_entry = nb.read_gpt_entry
_real_read_bpb = nb._read_bpb
_real_fat_parse = nb.fat_label_from_bpb
_real_ext_parse = nb.ext_label_from_superblock
_real_read_ext_sb = nb._read_ext_superblock


def mock(payload, entry=None, fat_label="", ext_label=""):
    """entry: 模拟裸读 GPT 条目 dict；fat_label/ext_label: 模拟 FAT BPB / ext superblock 卷标。
    无磁盘环境用 mock 注入。"""
    nb._VOL_LABEL_CACHE.clear()
    nb._GPT_CACHE.clear()
    nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps(payload)
    nb.read_gpt_entry = lambda guid, whole=None: entry
    nb._read_bpb = lambda whole, lba: b"FATLABEL"   # 占位，下面用 fat_label 覆写
    nb._read_ext_superblock = lambda whole, lba: b"EXTSB"  # 占位，下面用 ext_label 覆写
    nb.fat_label_from_bpb = lambda bpb: fat_label
    nb.ext_label_from_superblock = lambda sb: ext_label
    return nb.resolve_volume_label(GUID)


try:
    check("卷标(diskutil FsName)优先于一切",
          mock({"VolumeName": "MyESP", "IORegistryEntryName": "EFI System Partition"},
               entry={"name": "GPTName", "start_lba": 1}, fat_label="FatLabel"), "MyESP")
    check("空卷标+FAT卷标->FAT卷标(bazzite xboot场景)",
          mock({"VolumeName": "", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "", "start_lba": 2048}, fat_label="bazzite_xboot"), "bazzite_xboot")
    check("NO NAME+FAT卷标优先于GPT名",
          mock({"VolumeName": "NO NAME", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "GPTName", "start_lba": 2048}, fat_label="bazzite_xboot"), "bazzite_xboot")
    check("无FAT卷标->GPT分区名",
          mock({"VolumeName": "", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "bazzite_xboot", "start_lba": 2048}, fat_label=""), "bazzite_xboot")
    check("Untitled占位卷标不算FsName->继续裸读",
          mock({"VolumeName": "Untitled 3", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "", "start_lba": 2048}, fat_label="bazzite_xboot"), "bazzite_xboot")
    # xbootldr 是 ext4：非 FAT（fat_label 空）、GPT 名空、diskutil 给 Untitled 3，
    # 必须靠裸读 ext superblock 拿到 bazzite_xboot（真机 32DCBC9C 场景）。
    check("ext4 xboot: 非FAT+GPT空->ext superblock卷标",
          mock({"VolumeName": "", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "", "start_lba": 2048}, fat_label="", ext_label="bazzite_xboot"), "bazzite_xboot")
    check("ext卷标优先于GPT名",
          mock({"VolumeName": "NO NAME", "IORegistryEntryName": "Untitled 3", "ParentWholeDisk": "disk0"},
               entry={"name": "GPTName", "start_lba": 2048}, fat_label="", ext_label="bazzite_xboot"), "bazzite_xboot")
    # ESP 不能被 ext 误伤：即使 ext 分支返回空，仍要回落到 IORegistryEntryName。
    check("ESP无ext卷标->回落EFI System Partition",
          mock({"VolumeName": "", "IORegistryEntryName": "EFI System Partition", "ParentWholeDisk": "disk0"},
               entry={"name": "", "start_lba": 2048}, fat_label="", ext_label=""), "EFI System Partition")
    check("都无->IORegistryEntryName(非占位)",
          mock({"VolumeName": "", "IORegistryEntryName": "EFI System Partition"}), "EFI System Partition")
    check("GPT名通用->跳过->IORegistryEntryName",
          mock({"VolumeName": "", "IORegistryEntryName": "EFI System Partition"},
               entry={"name": "Microsoft Basic Data", "start_lba": 2048}, fat_label=""), "EFI System Partition")
    check("通用分区名跳过->类型volume",
          mock({"VolumeName": "", "IORegistryEntryName": "Microsoft basic data",
                "FilesystemUserVisibleName": "MS-DOS (FAT32)"}), "MS-DOS (FAT32) volume")
    check("全空->降级(省略from)", mock({}), "")

    # 恢复真实函数（后面的字节级测试要用真实实现）
    nb.read_gpt_entry = _real_read_entry
    nb._read_bpb = _real_read_bpb
    nb._read_ext_superblock = _real_read_ext_sb
    nb.fat_label_from_bpb = _real_fat_parse
    nb.ext_label_from_superblock = _real_ext_parse

    # GUID 字节序转换
    g = "F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A"
    check("GUID转GPT字节序(前3段小端)", nb._guid_to_gpt_bytes(g),
          bytes.fromhex("322b0df1c1a08b4fbe086a90f3ba073a"))

    # FAT BPB 卷标解析（纯函数，构造 512 字节引导扇区）
    bpb = bytearray(512)
    bpb[0x2B:0x36] = b"bazzite_xb"[:11].ljust(11, b" ")  # 11 字节卷标
    bpb[0x52:0x5A] = b"FAT32   "  # FAT32 签名
    check("FAT BPB解析卷标", nb.fat_label_from_bpb(bytes(bpb)), "bazzite_xb")
    bpb2 = bytearray(512); bpb2[0x2B:0x36] = b"NO NAME    "; bpb2[0x36:0x3E] = b"FAT16   "
    check("FAT BPB的NO NAME视为空", nb.fat_label_from_bpb(bytes(bpb2)), "")
    bpb3 = bytearray(512); bpb3[0x2B:0x36] = b"bazzite_xb"; bpb3[0x52:0x5A] = b"EXFAT   "
    check("非FAT签名->空", nb.fat_label_from_bpb(bytes(bpb3)), "")
    # ESP 无卷标：0x2B 字节其实是 BPB 其他字段，含控制字符，必须判无效，
    # 否则覆盖 IORegistryEntryName 的 "EFI System Partition"（ESP 标注消失的回归）。
    bpb4 = bytearray(512); bpb4[0x2B:0x36] = bytes([0,2,0,0,0,1,0,6,0,0,0]); bpb4[0x52:0x5A] = b"FAT32   "
    check("ESP控制字符卷标->空", nb.fat_label_from_bpb(bytes(bpb4)), "")
    bpb5 = bytearray(512); bpb5[0x2B:0x36] = b"        "; bpb5[0x52:0x5A] = b"FAT32   "
    check("ESP全空格卷标->空", nb.fat_label_from_bpb(bytes(bpb5)), "")

    # ext2/3/4 superblock 卷标解析（真机布局：magic 0xEF53@0x38, label@0x78 共16字节）
    sb = bytearray(1024)
    struct.pack_into("<H", sb, 0x38, 0xEF53)
    sb[0x78:0x88] = b"bazzite_xboot\x00\x00\x00"
    check("ext superblock解析卷标", nb.ext_label_from_superblock(bytes(sb)), "bazzite_xboot")
    sb_bad = bytearray(sb); struct.pack_into("<H", sb_bad, 0x38, 0x1234)
    check("非ext magic->空", nb.ext_label_from_superblock(bytes(sb_bad)), "")
    sb_empty = bytearray(sb); sb_empty[0x78:0x88] = bytes(16)
    check("ext空卷标->空", nb.ext_label_from_superblock(bytes(sb_empty)), "")
    sb_ctrl = bytearray(sb); sb_ctrl[0x78:0x88] = bytes([0,2,0,0]) + bytes(12)
    check("ext控制字符->空", nb.ext_label_from_superblock(bytes(sb_ctrl)), "")
    check("ext太短->空", nb.ext_label_from_superblock(b"\x00" * 0x40), "")

    # 合成 GPT+FAT 镜像验证裸读（无需真盘/提权）
    part_name = "bazzite_xboot"
    ent = bytearray(128)
    ent[0x10:0x20] = nb._guid_to_gpt_bytes(g)   # unique GUID
    ent[0x20:0x28] = struct.pack("<Q", 3)        # 起始 LBA = 3
    ent[0x38:0x80] = part_name.encode("utf-16-le").ljust(72, b"\x00")
    hdr = bytearray(512); hdr[0:8] = b"EFI PART"
    struct.pack_into("<Q", hdr, 72, 2); struct.pack_into("<I", hdr, 80, 1); struct.pack_into("<I", hdr, 84, 128)
    fat_bpb = bytearray(512); fat_bpb[0x2B:0x36] = b"bazzite_xboot"[:11].ljust(11,b" "); fat_bpb[0x52:0x5A] = b"FAT32   "
    # LBA0 MBR, LBA1 GPT头, LBA2 分区表, LBA3 FAT引导扇区
    img = b"\x00"*512 + bytes(hdr) + bytes(ent).ljust(512, b"\x00") + bytes(fat_bpb)
    tf = tempfile.NamedTemporaryFile(delete=False); tf.write(img); tf.close()
    real_open = open
    def fake_open(path, *a, **kw):
        if path == "/dev/rdisk99": return real_open(tf.name, "rb")
        return real_open(path, *a, **kw)
    try:
        with mocklib.patch("builtins.open", fake_open):
            e = nb.read_gpt_entry(g, "disk99")
            check("裸读GPT条目name", e and e["name"], part_name)
            check("裸读GPT条目start_lba", e and e["start_lba"], 3)
            check("裸读FAT卷标(BPB,11字节上限)", nb.raw_fat_label(g, "disk99"), "bazzite_xbo")
    finally:
        os.unlink(tf.name)

    # 合成 GPT+ext4 镜像：分区起始 LBA3，ext superblock 在分区 +1024 处。
    # 布局: MBR(512)+GPT头(512)+分区表(512)+[LBA3,LBA4 占位 1024]+ext sb(1024)
    ext_sb = bytearray(1024)
    struct.pack_into("<H", ext_sb, 0x38, 0xEF53)
    ext_sb[0x78:0x88] = b"bazzite_xboot\x00\x00\x00"
    ext_img = b"\x00"*512 + bytes(hdr) + bytes(ent).ljust(512, b"\x00") + b"\x00"*1024 + bytes(ext_sb)
    tf2 = tempfile.NamedTemporaryFile(delete=False); tf2.write(ext_img); tf2.close()
    def fake_open2(path, *a, **kw):
        if path == "/dev/rdisk99": return real_open(tf2.name, "rb")
        return real_open(path, *a, **kw)
    try:
        with mocklib.patch("builtins.open", fake_open2):
            check("裸读ext superblock卷标", nb.raw_ext_label(g, "disk99"), "bazzite_xboot")
            check("ext分区上FAT裸读->空(不误伤)", nb.raw_fat_label(g, "disk99"), "")
    finally:
        os.unlink(tf2.name)
finally:
    nb.subprocess.check_output = _real_co
    nb.read_gpt_entry = _real_read_entry
    nb._read_bpb = _real_read_bpb
    nb._read_ext_superblock = _real_read_ext_sb
    nb.fat_label_from_bpb = _real_fat_parse
    nb.ext_label_from_superblock = _real_ext_parse
    nb._VOL_LABEL_CACHE.clear()
    nb._GPT_CACHE.clear()

print("=== 4. parse_menu_entries: 自定义项 label 只留别名 + volume 解析 ===")
CONF_TEXT = '''
menuentry "WIN" {
    volume "Windows"
    loader /EFI/Microsoft/Boot/bootmgfw.efi
}
menuentry "opencore" {
    volume F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A
    loader /EFI/oc/opencore.efi
}
'''
nb.config_lines = lambda dirs: [(None, i, ln) for i, ln in enumerate(CONF_TEXT.strip().split("\n"))]
nb.load_config = lambda dirs: {"opencoretest": AUTO}
nb._VOL_LABEL_CACHE.clear()
nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps(
    {"VolumeName": "", "IORegistryEntryName": "EFI System Partition"})
parsed = nb.parse_menu_entries(["/mnt/EFI/refind"])
nb.subprocess.check_output = _real_co
by_value = {t["value"]: t for t in parsed}
check("volume带引号去引号", by_value["WIN"].get("vol"), "Windows")
check("GUID volume反查成EFI System Partition", by_value["opencore"].get("vol"), "EFI System Partition")
check("自定义项label只有别名", by_value[AUTO]["label"], "opencoretest")
check("自定义项label不含标题前缀", "Boot" in by_value[AUTO]["label"], False)
check("自定义项source=自定义", by_value[AUTO]["source"], "自定义")
check("配置value是短标题", by_value["opencore"]["value"], "opencore")
check("注入升级为完整标题", nb.injected_title("opencore", by_value["opencore"]["vol"]),
      "Boot opencore from EFI System Partition")

# 真机回归：同名（大小写不同）的禁用项不能连坐跳过正常项。
# 真机 MyCONF.conf 里小写 "bazzite"(disabled) 与大写 "Bazzite"(带 submenuentry,启用) 并存。
DUP_CONF = '''
menuentry "bazzite" {
    disabled
}
menuentry "Bazzite" {
    volume F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A
    submenuentry "bazzite (Grub)" {
        loader \\EFI\\bazzite\\shimx64.efi
    }
}
'''
nb.config_lines = lambda dirs: [(None, i, ln) for i, ln in enumerate(DUP_CONF.strip().split("\n"))]
nb.load_config = lambda dirs: {}
nb._VOL_LABEL_CACHE.clear()
dup = nb.parse_menu_entries(["/x/refind"])
check("禁用项不连坐:正常Bazzite被识别", [t["value"] for t in dup], ["Bazzite"])
check("禁用项本身被过滤", all(t["value"].lower() != "bazzite" or t["value"] == "Bazzite" for t in dup), True)

print("=== 4b. 同名策略: disable 过滤 + 完整标题去重 + 卷名标注 ===")


def parse_conf(conf, cfg=None):
    nb.config_lines = lambda dirs: [(None, i, ln) for i, ln in enumerate(conf.strip().split("\n"))]
    nb.load_config = lambda dirs: cfg if cfg is not None else {}
    nb._VOL_LABEL_CACHE.clear()
    return nb.parse_menu_entries(["/x/refind"])


# 反查成卷名：GUID 与名字最终一致 → 当作同卷
nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps(
    {"VolumeName": "DiskA", "IORegistryEntryName": "DiskA"})
try:
    # 同名同卷（一个写 GUID、一个写名字，反查后都是 DiskA）→ 只留最前一个，不标注
    r = parse_conf('''
menuentry "MyLinux" {
    volume F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A
}
menuentry "MyLinux" {
    volume "DiskA"
}
''')
    check("同名同卷(GUID=名字):合并为1项", len(r), 1)
    check("同名同卷:保留最前一个", r[0]["vol"], "DiskA")
    check("同名同卷:label不标注", r[0]["label"], "MyLinux")

    # 同名不同卷 → 都保留，label 加 (卷名)
    nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps({})  # 名字非GUID原样返回
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
menuentry "MyLinux" {
    volume "DiskB"
}
''')
    check("同名不同卷:保留2项", len(r), 2)
    check("同名不同卷:label带卷名A", r[0]["label"], "MyLinux (DiskA)")
    check("同名不同卷:label带卷名B", r[1]["label"], "MyLinux (DiskB)")

    # 有卷 vs 没卷 → 非同卷 → 分开显示；没卷那项不加标注
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
menuentry "MyLinux" {
    loader /x
}
''')
    check("有卷vs无卷:分开为2项", len(r), 2)
    check("有卷项标注卷名", [t["label"] for t in r], ["MyLinux (DiskA)", "MyLinux"])

    # 同名三项：中间 disabled → 只留两项（且禁用不影响其余两项）
    nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps({})
    nb._VOL_LABEL_CACHE.clear()
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
menuentry "MyLinux" {
    volume "DiskB"
    disabled
}
menuentry "MyLinux" {
    volume "DiskC"
}
''')
    check("同名三项中间disabled:留2项", len(r), 2)
    check("同名三项:禁用项卷名不出现", all("DiskB" not in t.get("label", "") for t in r), True)
    check("同名三项:其余两项都标注", [t["label"] for t in r],
          ["MyLinux (DiskA)", "MyLinux (DiskC)"])

    # 同名多项其中一个 disabled，剩下的恰好同卷 → 合并为1项且不加标注
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
menuentry "MyLinux" {
    volume "DiskA"
    disabled
}
''')
    check("同名一禁一同卷:合并为1项", len(r), 1)
    check("同名一禁一同卷:不标注", r[0]["label"], "MyLinux")

    # 单项（非同名）即使有卷也不标注
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
''')
    check("单项有卷不标注", r[0]["label"], "MyLinux")

    # 自定义项 value 与配置项完整标题相同 → 合并；不同卷 → 各留
    r = parse_conf('''
menuentry "MyLinux" {
    volume "DiskA"
}
''', cfg={"alias1": "Boot MyLinux from DiskA"})
    check("别名完整标题撞配置项:合并为1项", len(r), 1)
    check("别名撞同标题:显示配置项label", r[0]["label"], "MyLinux")
finally:
    nb.subprocess.check_output = _real_co
    nb._VOL_LABEL_CACHE.clear()

print("=== 5. menu_items: 未录入当前项不进候选 ===")
nb.parse_menu_entries = lambda dirs: [
    {"value": "WIN", "label": "WIN", "source": "配置", "vol": "Windows"},
    {"value": "opencore", "label": "opencore", "source": "配置", "vol": "EFI"},
    {"value": AUTO, "label": "opencoretest", "source": "自定义"},
]
nb.current_value = lambda entries: "Boot WIN from Windows "
items, cur = nb.menu_items([("disk0s1", "/mnt", ["/mnt/EFI/refind"])])
check("候选3项", len(items), 3)
check("自定义项label纯别名", items[2]["label"], "opencoretest")
check("自定义项value完整", items[2]["value"], AUTO)
check("当前WIN标记", items[0].get("current"), True)
nb.parse_menu_entries = lambda dirs: [{"value": "WIN", "label": "WIN", "source": "配置", "vol": "Windows"}]
nb.current_value = lambda entries: AUTO
items2, _ = nb.menu_items([("disk0s1", "/mnt", ["/mnt/EFI/refind"])])
check("未录入当前项不进候选", len(items2), 1)
check("未录入当前项无标记", items2[0].get("current", False), False)

print("=== 6. item_tags 仅当前项箭头 ===")
check("自定义+当前=仅箭头", nb.item_tags({"source": "自定义", "current": True}), MARK)
check("自定义非当前=空", nb.item_tags({"source": "自定义"}), "")
check("配置当前=仅箭头", nb.item_tags({"source": "配置", "current": True}), MARK)
check("配置非当前=空", nb.item_tags({"source": "配置"}), "")

print("=== 7. app_list 显示名干净、label主体可用于反查 ===")
nb.parse_menu_entries = lambda dirs: [
    {"value": "WIN", "label": "WIN", "source": "配置", "vol": "Windows"},
    {"value": AUTO, "label": "opencoretest", "source": "自定义"},
]
nb.current_value = lambda entries: AUTO
buf = io.StringIO()
with redirect_stdout(buf):
    nb.app_list([("disk0s1", "/mnt", ["/mnt/EFI/refind"])])
rows = [l.split("\t") for l in buf.getvalue().strip().split("\n")]
check("自定义当前项显示名=名字+箭头", rows[1][1], "opencoretest" + MARK)
check("自定义当前项标记列=1", rows[1][3], "1")
check("自定义项value列完整", rows[1][2], AUTO)
check("配置非当前显示名干净", rows[0][1], "WIN")
check("配置非当前标记列=0", rows[0][3], "0")
check("显示名主体(去标记)可用于反查", rows[1][1].replace(MARK, ""), "opencoretest")

print("=== 8. 交互菜单对齐 + 箭头在最右 ===")
nb.current_value = lambda entries: "Boot WIN from Windows "


def row(t, num):
    return "  %2d) %-18s %3d) 重启进入%s" % (num, t["label"], num * 10, nb.item_tags(t))


r1 = row({"label": "WIN", "source": "配置", "current": True}, 1)
r2 = row({"label": "opencoretest", "source": "自定义", "current": False}, 2)
check("重启列对齐", r1.index("重启进入"), r2.index("重启进入"))
check("配置当前行尾是箭头", r1.endswith(MARK), True)
check("自定义非当前行尾干净", r2.endswith(MARK), False)
check("标记不挤占重启列", "重启进入" in r2, True)

print("\n=== 结果: %d PASS, %d FAIL ===" % (P, F))
sys.exit(1 if F else 0)
