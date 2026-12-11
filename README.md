# refind-nextboot

<p align="center">
  <img src="assets/icon_128.png" alt="NextBoot logo" width="128">
</p>

[English](README_en.md) · 简体中文

> 在 macOS / Windows / Linux 上，一键决定「下次开机进哪个系统」；不运行它时，rEFInd 仍按“默认进入上次系统”的习惯工作。

[下载 Release 打包文件](https://github.com/toseeu/refind-nextboot/releases)

平台：**macOS** · **Windows** · **Linux**　|　许可证：Apache-2.0

---

## 关于 rEFInd

本项目是 rEFInd 的辅助工具，**不是 rEFInd 本体**。如果你还没安装它，请先到 [rEFInd 官网](https://www.rodsbooks.com/refind/) 或 [SourceForge 下载页](https://sourceforge.net/projects/refind/) 获取。

## 它解决什么

多系统机器装了 rEFInd 后，通常希望平时保持“上次进哪个系统，下次还进哪个”。
但偶尔需要**只切换一次**到另一个系统，重启后又自动回到原来的习惯。

`refind-nextboot` 就做这一件事：改掉 rEFInd 的 `PreviousBoot`，让下一次启动进入你选的系统；
目标系统启动后，rEFInd 会正常把真实启动项写回，无需再改回来。

## 原理

- rEFInd 的“上次启动项”是 EFI 变量 `PreviousBoot`（GUID `36d08fa7-cf0b-42f5-8f14-68df73ed3740`）。
- 在 `use_nvram false` 下，它实际是 ESP 上的文件 `EFI/refind/vars/PreviousBoot`（UTF-16LE + NUL 结尾）。
- 工具只写这个文件；匹配规则与 rEFInd 一致：`PreviousBoot` 是子串、菜单标题是母串，大小写不敏感，首次命中即停。
- 启动项列表来自 `refind.conf` **及其主配置里的 `include`**（include 不递归），自动隐藏 `disabled` 示例项。

## v0.2.0 更新说明 / What's New

相对 v0.1.0，这一版让「下次启动」精确对应到菜单上选中的那一项，配置里的 `volume` 开始生效，Windows 新增图形界面。

**中文**

- **按 rEFInd 真实菜单标题注入**：写入的是菜单上显示的完整标题 `Boot <标题> from <卷名>`（例如 `Boot opencore from EFI`），与菜单项一一对应；选择哪一项，下次就进入哪一项。
- **支持 `volume` 字段**：`menuentry` 写了卷名，就按该卷名写入；写的是 GUID，会自动解析成对应分区名；没写 `volume`，标题里就不带 `from`；卷本身没有名字时，使用 `EFI System Partition`。
- **候选列表聚焦配置与捕获项**：菜单列出配置中的 `menuentry` 和你在「更多设置」里捕获的自定义项，当前启动项就在其中标出。
- **当前项标记在行尾 `← 当前`**：位置固定在名字最右侧，编号列保持整齐。
- **自定义项只显示你取的名字**：别名直接作为显示名，完整标题保存在记录里用于注入。
- **Windows 新增图形界面**：`NextBoot-GUI.exe` 支持鼠标点选，原有的 `NextBoot-Windows.exe` 键盘菜单版继续提供；Windows 版操作完成后会自动卸载临时挂载的 EFI 分区。
- 附件从 5 个增加到 6 个（新增 `NextBoot-GUI.exe`）。

**English**

Compared with v0.1.0, this release makes "boot next time" match the exact entry you picked in the menu, honors the `volume` field in your config, and adds a Windows graphical interface.

- **Injection uses rEFInd's real menu titles.** The value written is the full title shown in the menu, `Boot <title> from <volume>` (for example `Boot opencore from EFI`), so each choice maps to exactly one menu entry.
- **`volume` support.** A volume label in a `menuentry` is used directly; a GUID is resolved to its partition name; with no `volume`, no `from` clause is added; a nameless volume uses `EFI System Partition`.
- **A focused candidate list.** The menu shows configured `menuentry` entries plus custom entries you captured in "More settings", with the current entry marked in place.
- **The current entry is marked with a trailing `← 当前`**, always at the far right of the name so the reboot-number column stays aligned.
- **Custom entries show only the name you chose.** The alias is the display name; the full title stays in the record for injection.
- **New Windows GUI.** `NextBoot-GUI.exe` offers point-and-click selection; the original `NextBoot-Windows.exe` keyboard menu remains. The Windows version automatically unmounts the temporary EFI partition when it finishes.
- Six assets instead of five (the new `NextBoot-GUI.exe`).

## 功能

- 三端一致的交互菜单：实时列出真实启动项，当前项仅在行尾标 `← 当前`；候选只含配置 menuentry 与已捕获自定义项。
- 编号跳过 10 的倍数：`1~9, 11~19, 21...`；输入**编号×10** = 设置并立即重启。
- `m` 更多设置：捕获当前启动项、自定义别名、查看状态、删除记录、启用磁盘变量。
- 自动扫描出来的系统（配置里没有的）也能捕获为别名，写入 `refind-nextboot-aliases.json`。
- JSON 首键带 `_note` 来源说明，防误删；读写时自动剥离，不混进菜单；记录删空时文件自动删除。
- 自提权入口：macOS 原生 App / `.command`，Windows UAC exe 或 bat，Linux sudo/pkexec 脚本 + 桌面项。
- 只写必要位置，不写 ESP 根目录的 `refind-vars/`。

## 目录结构

```text
refind-nextboot/
├── assets/            图标源 SVG、各尺寸 PNG、icns/ico、重建脚本
├── macos/             refind-next.py + refind-next-mac.command
│   └── app-src/       NextBoot.app 的 AppleScript / plist / launch 源码与 build-app.sh
├── linux/             refind-next.py + refind-next-linux.sh + install-linux.sh + 使用说明
├── windows/           NextBoot-GUI.exe + NextBoot.exe + refind-next.bat/.ps1 + 源码 + 诊断脚本
└── .github/workflows/ 语法检查 CI（bash / Python / PowerShell / AppleScript）
```

## 快速开始

### macOS

```bash
chmod +x macos/refind-next-mac.command
open macos/refind-next-mac.command
```

也可直接用命令行：

```bash
sudo python3 macos/refind-next.py show
sudo python3 macos/refind-next.py
```

> 另外还有封装好的 `~/Applications/NextBoot.app`（原生对话框版），它不在本仓库里，功能与脚本一致。

### Windows

- 双击 `windows/NextBoot-GUI.exe`：**原生窗口、鼠标点选**，普通用户首选。
- 双击 `windows/NextBoot.exe`：单文件控制台版，键盘菜单。
- 或把 `windows/refind-next.bat` 和 `windows/refind-next.ps1` 放同目录，双击 bat（极客版，改逻辑无需重编译）。

> 三者共用同一份 ps1 逻辑，功能一致，只是交互方式不同。GUI 版尚未在真机验证窗口显示，首次使用建议先试「仅设置下次启动」。

> EFI 分区盘符只在操作期间临时挂载：非 rEFInd 分区扫描后立即卸载，每个命令结束都会卸载，选择重启时会在 `shutdown` 之前显式卸载。只清理工具自己创建的盘符，不碰用户已挂载的盘符；残留盘符可用 `refind-next.ps1 app-cleanup` 清理。

> ps1 必须保持 **UTF-8 BOM + CRLF**，否则 PowerShell 5.1 会误读中文并破坏语法。

### Linux

```bash
cd linux
chmod +x *.sh
./refind-next-linux.sh show
./refind-next-linux.sh
```

生成可双击的桌面启动项：

```bash
./install-linux.sh
```

安装器只写 `~/.local/share/nextboot` 和 `~/.local/bin`，不碰系统目录，适合 Bazzite 这类不可变发行版。
若系统没有 sudo，可用 `NEXTBOOT_USE_PKEXEC=1 ./refind-next-linux.sh`。

详细用法、ESP 中转拷贝方法（例如 Bazzite 读不了 macOS 分区时）见 [`linux/Linux使用说明.txt`](linux/Linux使用说明.txt)。

## 前置条件

- UEFI 启动，ESP 可写，且已安装 rEFInd。
- 生效配置里是 `use_nvram false`。若还是 `true`，先运行 `enable-disk-vars`（会生成 `.bak` 备份）。
- 需要管理员/root 权限：读取 ESP 本身就需要提权，密码不是只在写入时才弹。

## 它只会改这些地方

| 位置 | 什么时候写 |
|---|---|
| `EFI/refind/vars/PreviousBoot` | 每次设置下次启动时 |
| `EFI/refind/refind-nextboot-aliases.json` | 仅当你捕获了自定义别名；删空自动删除 |
| `refind.conf` 或其生效 `include` | 仅当你主动执行 `enable-disk-vars`，且留 `.bak` |

不修改 Bazzite/Windows/macOS 系统分区，不改 NVRAM，不写 ESP 根目录的 `refind-vars/`。

## 和已有项目的关系

GitHub 上已有一些同类工具，定位各有不同：

- [`lidiaoo/anyboot`](https://github.com/lidiaoo/anyboot)：功能更全，Tauri GUI + 远程控制，统一管理 rEFInd / GRUB / OpenCore / systemd-boot / Clover（Apache-2.0）。
- [`ilivetruth/refind-next-boot-toolkit`](https://github.com/ilivetruth/refind-next-boot-toolkit)：较早的 Windows + Linux 命令行工具，需手工找启动项字符串。
- [`cyperous/refind-next-boot`](https://github.com/cyperous/refind-next-boot)：C# 实现的 rEFInd 启动顺序工具（Linux/Windows）。
- [`Darkhogg` 的 gist](https://gist.github.com/Darkhogg/82a651f40f835196df3b1bd1362f5b8c)：社区里 `PreviousBoot` 思路的常见源头。

`refind-nextboot` 的定位是：**只做 rEFInd 的“下次启动”，三端脚本级实现，无运行时依赖，逻辑透明可审计**。

## 致谢

感谢 rEFInd 官方文档与源码，以及社区对 `PreviousBoot` 文件式变量的早期实践。

## License

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE)

保留原作者归属声明；修改过的文件需标注改动。详见 LICENSE 第 4 条。
