#!/usr/bin/env python3
"""macOS 脚本 v0.2.0 定稿规则逻辑测试：注入、匹配、卷名、候选、标记、对齐。

不依赖 macOS 本机环境：所有 diskutil 调用都用 mock 的 plist 数据替代，
可在任意平台的 Python 3 上运行（CI 的 ubuntu-latest 即可）。
"""
import importlib.util
import io
import plistlib
import sys
from contextlib import redirect_stdout
from pathlib import Path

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

print("=== 3. GUID 反查四级回退 ===")
check("GUID识别", nb._is_guid(GUID), True)
check("卷名非GUID", nb._is_guid("EFI"), False)
_real_co = nb.subprocess.check_output


def mock(payload):
    nb._VOL_LABEL_CACHE.clear()
    nb.subprocess.check_output = lambda *a, **kw: plistlib.dumps(payload)
    return nb.resolve_volume_label(GUID)


try:
    check("卷标优先于分区名",
          mock({"VolumeName": "MyESP", "IORegistryEntryName": "EFI System Partition"}), "MyESP")
    check("空卷标->EFI System Partition",
          mock({"VolumeName": "", "IORegistryEntryName": "EFI System Partition"}), "EFI System Partition")
    check("NO NAME->EFI System Partition",
          mock({"VolumeName": "NO NAME", "IORegistryEntryName": "EFI System Partition"}), "EFI System Partition")
    check("通用分区名跳过->类型volume",
          mock({"VolumeName": "", "IORegistryEntryName": "Microsoft basic data",
                "FilesystemUserVisibleName": "MS-DOS (FAT32)"}), "MS-DOS (FAT32) volume")
    check("全空->降级", mock({}), "")
finally:
    nb.subprocess.check_output = _real_co
    nb._VOL_LABEL_CACHE.clear()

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
