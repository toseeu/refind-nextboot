#!/usr/bin/env python3
"""Linux 脚本 v0.2.0 定稿规则逻辑测试：单向匹配、卷名回退、注入、候选、标记、对齐。

所有 lsblk 调用都用 mock 数据替代，可在任意平台的 Python 3 上运行。
"""
import importlib.util
import io
import json
import sys
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("nb_linux", ROOT / "linux" / "refind-next.py")
nb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nb)

P = F = 0


def check(name, got, want):
    global P, F
    if got == want:
        P += 1
    else:
        F += 1
        print("FAIL %-40s got=%r want=%r" % (name, got, want))


AUTO = "Boot EFI\\OC\\OpenCore.efi from EFI System Partition"
CUSTOM = "Boot EFI\\Microsoft\\Boot\\bootmgfw.efi from EFI System Partition"
GUID = "F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A"

print("=== 1. _match_current 单向 ===")
check("完整标题命中自身", nb._match_current(AUTO, AUTO), True)
check("短标题不命中完整标题", nb._match_current("nope", AUTO), False)
check("反向不成立", nb._match_current(AUTO, "opencore"), False)
check("空值不命中", nb._match_current("", AUTO), False)

print("=== 2. resolve_volume_label 四级回退 ===")
fake_lsblk = {
    "blockdevices": [
        {"name": "nvme0n1p1", "partuuid": GUID.lower(), "uuid": None,
         "label": "NO NAME", "partlabel": "EFI System Partition",
         "fstype": "vfat", "parttype": "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"},
        {"name": "nvme0n1p2", "partuuid": "11111111-1111-1111-1111-111111111111",
         "label": "Macintosh HD", "partlabel": "", "fstype": "apfs", "parttype": ""},
        {"name": "nvme0n1p3", "partuuid": "22222222-2222-2222-2222-222222222222",
         "label": "", "partlabel": "Microsoft Basic Data", "fstype": "ntfs", "parttype": ""},
    ]
}
nb.subprocess.check_output = lambda *a, **kw: json.dumps(fake_lsblk).encode()
nb._VOL_LABEL_CACHE.clear()
nb.resolve_volume_label(GUID)
check("GUID→卷标占位符被跳过→分区名", nb.resolve_volume_label(GUID), "EFI System Partition")
check("普通卷名原样", nb.resolve_volume_label("MyVolume"), "MyVolume")
check("空值返回空", nb.resolve_volume_label(""), "")
check("缓存命中一致", nb.resolve_volume_label(GUID.lower()), "EFI System Partition")

print("=== 3. parse_menu_entries volume / label ===")
conf = [
    ("/x/refind.conf", 1, 'menuentry "opencore" {'),
    ("/x/refind.conf", 2, '    volume "' + GUID + '"'),
    ("/x/refind.conf", 3, '    loader /EFI/OC/OpenCore.efi'),
    ("*", "", "}"),
    ("/x/refind.conf", 5, 'menuentry "windows" {'),
    ("/x/refind.conf", 6, '    volume "Windows"'),
    ("/x/refind.conf", 7, '}'),
    ("/x/refind.conf", 8, 'menuentry "no-vol" {'),
    ("/x/refind.conf", 9, '}'),
]
nb.config_lines = lambda dirs: conf
nb.load_config = lambda dirs: {"my-oc": CUSTOM}
titles = nb.parse_menu_entries(["dirs"])
check("配置项数量", len(titles), 4)
check("GUID volume 解析为卷名", titles[0].get("vol"), "EFI System Partition")
check("普通 volume 原样", titles[1].get("vol"), "Windows")
check("无 volume 不产生 vol 键", "vol" in titles[2], False)
check("自定义项 label 只有别名", titles[3]["label"], "my-oc")
check("自定义项 value 保留完整标题", titles[3]["value"], CUSTOM)

print("=== 4. menu_items 注入 / 候选 / 标记 ===")
CUR = "Boot opencore from EFI System Partition"
nb.current_value = lambda entries: CUR
items, cur = nb.menu_items([("dev", "/mnt", ["dirs"])])
check("候选只含配置+自定义", len(items), 4)
check("配置 value 升级完整标题", items[0]["value"], "Boot opencore from EFI System Partition")
check("无 volume 配置只加 Boot", items[2]["value"], "Boot no-vol")
check("自定义 value 原样", items[3]["value"], CUSTOM)
check("首个匹配项被标记", items[0].get("current"), True)
check("其余项无标记", [t.get("current", False) for t in items[1:]], [False] * 3)
nb.current_value = lambda entries: "Boot EFI\\unknown.efi from Other"
items2, _ = nb.menu_items([("dev", "/mnt", ["dirs"])])
check("未录入当前项不进候选", len(items2), 4)
check("未录入时无当前标记", any(t.get("current", False) for t in items2), False)

print("=== 5. item_tags / app_list ===")
nb.current_value = lambda entries: CUR
check("配置当前仅箭头", nb.item_tags({"source": "配置", "current": True}), nb.CURRENT_MARK)
check("自定义非当前无标记", nb.item_tags({"source": "自定义"}), "")
check("自定义当前仅箭头", nb.item_tags({"source": "自定义", "current": True}), nb.CURRENT_MARK)
buf = io.StringIO()
with redirect_stdout(buf):
    nb.app_list([("dev", "/mnt", ["dirs"])])
rows = [l.split("\t") for l in buf.getvalue().strip().split("\n")]
check("app-list 当前项显示名带箭头", rows[0][1], "opencore" + nb.CURRENT_MARK)
check("app-list 自定义显示名干净", rows[3][1], "my-oc")
check("app-list 标记列正确", [r[3] for r in rows], ["1", "0", "0", "0"])
check("显示名去箭头可反查", rows[0][1].replace(nb.CURRENT_MARK, ""), "opencore")

print("=== 6. 交互菜单对齐 ===")
tail1 = nb.item_tags({"label": "opencore", "current": True})
tail2 = nb.item_tags({"label": "my-oc"})
r1 = "  %2d) %-18s %3d) 重启进入%s" % (1, "opencore", 10, tail1)
r2 = "  %2d) %-18s %3d) 重启进入%s" % (2, "my-oc", 20, tail2)
check("重启列对齐", r1.index("重启进入"), r2.index("重启进入"))
check("箭头在行尾", r1.endswith(nb.CURRENT_MARK), True)
check("无自定义标记", "🔧" in r2, False)

print("=== 7. lsblk 树形结构（真实输出）：分区嵌在 children ===")
# 真实 lsblk -J 因含 NAME 列默认树形：顶层是整块磁盘(parttype 为空)，
# 分区嵌在 children[]。修复前只遍历顶层 → 扫不到任何 ESP/GUID 分区。
tree = {"blockdevices": [
    {"name": "nvme0n1", "parttype": None, "mountpoint": None, "fstype": None,
     "children": [
         {"name": "nvme0n1p1", "parttype": "c12a7328-f81f-11d2-ba4b-00a0c93ec93b",
          "mountpoint": "", "fstype": "vfat", "partuuid": GUID.lower(), "uuid": None,
          "label": "NO NAME", "partlabel": "EFI System Partition"},
         {"name": "nvme0n1p2", "parttype": "", "mountpoint": "/", "fstype": "btrfs",
          "partuuid": "aaaa1111-1111-1111-1111-111111111111", "uuid": None,
          "label": "", "partlabel": ""},
     ]},
    {"name": "nvme1n1", "parttype": None, "mountpoint": None, "fstype": None,
     "children": [
         {"name": "nvme1n1p1", "parttype": "c12a7328-f81f-11d2-ba4b-00a0c93ec93b",
          "mountpoint": "/boot/efi", "fstype": "vfat",
          "partuuid": "bbbb2222-2222-2222-2222-222222222222", "uuid": None,
          "label": "EFI", "partlabel": ""},
     ]},
]}
nb.subprocess.check_output = lambda *a, **kw: json.dumps(tree).encode()

# 递归展开：2 块磁盘 + 3 个分区 = 5 个节点
check("树形展开节点数", len(list(nb._iter_block_devices(tree["blockdevices"]))), 5)
# 找 ESP：必须来自 children，不能是顶层磁盘
esps = nb._lsblk_esp_partitions()
esp_names = [e[0] for e in esps]
check("树形找到2个ESP", len(esps), 2)
check("树形ESP是分区不是磁盘", "nvme0n1" in esp_names, False)
check("树形ESP含未挂载分区", "nvme0n1p1" in esp_names, True)
check("树形ESP含已挂载分区", "nvme1n1p1" in esp_names, True)
# GUID 反查：目标 GUID 在 children 里
nb._VOL_LABEL_CACHE.clear()
check("树形GUID反查卷名", nb.resolve_volume_label(GUID), "EFI System Partition")

# 平铺兼容：旧版/--list 输出（顶层即分区）仍可用
nb.subprocess.check_output = lambda *a, **kw: json.dumps(fake_lsblk).encode()
nb._VOL_LABEL_CACHE.clear()
check("平铺GUID反查仍有效", nb.resolve_volume_label(GUID), "EFI System Partition")

# 真机回归：同名（大小写不同）的禁用项不能连坐跳过正常项。
# 真机 MyCONF.conf 里小写 "bazzite"(disabled) 与大写 "Bazzite"(带 submenuentry,启用) 并存。
DUP_CONF = '''
menuentry "bazzite" {
    disabled
}
menuentry "Bazzite" {
    volume F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A
    submenuentry "bazzite (Grub)" {
        loader /EFI/bazzite/shimx64.efi
    }
}
'''
nb.config_lines = lambda dirs: [(None, i, ln) for i, ln in enumerate(DUP_CONF.strip().split("\n"))]
nb.load_config = lambda dirs: {}
nb._VOL_LABEL_CACHE.clear()
dup = nb.parse_menu_entries(["/x/refind"])
check("禁用项不连坐:正常Bazzite被识别", [t["value"] for t in dup], ["Bazzite"])

print("=== 7b. 同名策略: disable 过滤 + 完整标题去重 + 卷名标注 ===")


def parse_conf(conf, cfg=None):
    nb.config_lines = lambda dirs: [(None, i, ln) for i, ln in enumerate(conf.strip().split("\n"))]
    nb.load_config = lambda dirs: cfg if cfg is not None else {}
    nb._VOL_LABEL_CACHE.clear()
    return nb.parse_menu_entries(["/x/refind"])


_real_co = nb.subprocess.check_output
# GUID 反查成 DiskA（label 字段）：一条写 GUID、一条写名字，反查后同卷
guid_diska = {"blockdevices": [
    {"name": "nvme0n1p9", "partuuid": GUID.lower(), "uuid": None,
     "label": "DiskA", "partlabel": "", "fstype": "vfat", "parttype": ""},
]}
try:
    nb.subprocess.check_output = lambda *a, **kw: json.dumps(guid_diska).encode()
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
    check("同名同卷:保留最前一个vol", r[0].get("vol"), "DiskA")
    check("同名同卷:label不标注", r[0]["label"], "MyLinux")

    # 非 GUID 卷名原样返回（check_output 未被调用）
    nb.subprocess.check_output = lambda *a, **kw: json.dumps({"blockdevices": []}).encode()
    # 同名不同卷 → 都保留，label 加 (卷名)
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

    # 自定义项 value 与配置项完整标题相同 → 合并；显示配置项 label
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

print("\n=== 结果: %d PASS, %d FAIL ===" % (P, F))
sys.exit(1 if F else 0)
