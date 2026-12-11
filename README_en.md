# refind-nextboot

<p align="center">
  <img src="assets/icon_128.png" alt="NextBoot logo" width="128">
</p>

[简体中文](README.md) · English

> On macOS, Windows, and Linux, choose which OS boots **next time**. When you do nothing, rEFInd keeps its usual “boot the last system again” behavior.

[Download release packages](https://github.com/toseeu/refind-nextboot/releases)

Platforms: **macOS** · **Windows** · **Linux**　|　License: Apache-2.0

---

## About rEFInd

This project is a companion tool for rEFInd, **not rEFInd itself**. If you have not installed it yet, get it from the [official rEFInd site](https://www.rodsbooks.com/refind/) or the [SourceForge download page](https://sourceforge.net/projects/refind/).

## What it solves

On a multi-boot machine with [rEFInd](https://www.rodsbooks.com/refind/), you usually want the default to stay with whichever OS you booted last. But sometimes you need to switch **once** to another OS, then return to the old habit after that reboot.

`refind-nextboot` does exactly that: it changes rEFInd's `PreviousBoot` so the next boot enters the OS you picked. After that OS starts, rEFInd writes the real entry name back by itself — nothing to undo.

## How it works

- rEFInd's “last booted entry” is the EFI variable `PreviousBoot` (GUID `36d08fa7-cf0b-42f5-8f14-68df73ed3740`).
- With `use_nvram false`, it is actually the file `EFI/refind/vars/PreviousBoot` on the ESP (UTF-16LE + NUL terminator).
- The tool only writes this file. Matching follows rEFInd: `PreviousBoot` is the substring and the menu title is the container (case-insensitive), first match wins.
- The menu is parsed from `refind.conf` **and its effective `include`** (includes are not recursive); disabled example entries are hidden.

## What's New in v0.2.0 / v0.2.0 更新说明

**English**

- Injected titles now match rEFInd's real menu titles: `menuentry "opencore"` becomes `Boot opencore from <volume>`, or just `Boot opencore` when no `volume` is set. Short keywords no longer match auto-scanned entries by mistake.
- `volume` accepts a label or a GUID; GUIDs are resolved to the partition name. An empty label falls back to `EFI System Partition` — never `NO NAME`, and never the raw GUID.
- The candidate list contains only configured `menuentry` entries and captured custom entries; unrecorded auto-detected systems are no longer inserted.
- The current entry is marked only with `← 当前` at the end of the row (first match wins), with no header hint and no misaligned reboot-number column.
- Custom entries show only the name you chose — no full title, no special icon.
- Windows only: temporary EFI drive letters are unmounted after each operation, before reboot and on exit; a failed unmount cancels the reboot.

**简体中文**

- 注入标题改为 rEFInd 真实标题：配置里的 `menuentry "opencore"` 写成 `Boot opencore from <卷名>`；没写 `volume` 就只写 `Boot opencore`，不再让短关键词误命中自动扫描项。
- `volume` 支持卷名或 GUID：GUID 反查分区名；空卷标回退 `EFI System Partition`，不会写 `NO NAME`，也不会把 GUID 原文写进 `from`。
- 候选列表只显示配置里的 `menuentry` 和已捕获的自定义项；未录入的自动扫描系统不会被塞进列表。
- 当前启动项只在行尾标 `← 当前`，首次命中即停；删掉多余表头提示，重启编号列保持对齐。
- 自定义项只显示你取的名字，不再追加完整标题，也不加任何特殊图标。
- Windows 额外修复：EFI 临时盘符在操作结束、重启前和退出时都会卸载，卸载失败则取消重启。

## Features

- Consistent interactive menu on all three platforms; the current entry is marked only by `← 当前` at the end of its row, and the list contains configured and captured entries only.
- Numbers skip multiples of ten: `1–9, 11–19, 21...`. Enter **number × 10** to set and reboot immediately.
- `m` opens more settings: capture the current entry, custom aliases, status, delete records, enable disk variables.
- Auto-detected systems (not in the config) can be captured as aliases into `refind-nextboot-aliases.json`.
- The JSON starts with a `_note` key explaining its origin so it is not deleted by mistake. The key is stripped on read and never shown in the menu; the file is removed when the last record is deleted.
- Self-elevating entry points: native macOS App / `.command`, UAC exe or bat on Windows, sudo/pkexec script plus desktop launcher on Linux.
- Only writes where needed; never writes the ESP root `refind-vars/`.

## Repository layout

```text
refind-nextboot/
├── assets/            SVG/PNG/icns/ico sources and rebuild scripts
├── macos/             refind-next.py + refind-next-mac.command
│   └── app-src/       AppleScript / plist / launch sources for NextBoot.app + build-app.sh
├── linux/             refind-next.py + self-elevating script + desktop installer + docs
├── windows/           NextBoot-GUI.exe + NextBoot.exe + refind-next.bat/.ps1 + sources + diagnostics
└── .github/workflows/ Syntax-check CI (bash / Python / PowerShell / AppleScript)
```

## Quick start

### macOS

```bash
chmod +x macos/refind-next-mac.command
open macos/refind-next-mac.command
```

Or from the command line:

```bash
sudo python3 macos/refind-next.py show
sudo python3 macos/refind-next.py
```

> A packaged native App (`~/Applications/NextBoot.app`) also exists. It uses native dialogs and is not stored in this repository; its behavior matches the script.

### Windows

- Double-click `windows/NextBoot-GUI.exe`: a **native window with mouse-only controls**, recommended for most users.
- Double-click `windows/NextBoot.exe`: single-file console version with a keyboard menu.
- Or place `windows/refind-next.bat` and `windows/refind-next.ps1` in the same folder and double-click the bat (for tinkerers; edit logic without recompiling).

> All three share the same ps1 logic and behave identically — only the interface differs. The GUI build has not been verified on a real Windows desktop yet; first try "set only" before using "set and reboot".

> EFI drive letters are mounted only while an operation runs: non-rEFInd partitions are unmounted right after scanning, every command unmounts on exit, and rebooting explicitly unmounts before `shutdown`. Only mounts created by this tool are removed; leftovers can be cleared with `refind-next.ps1 app-cleanup`.

> The ps1 must stay **UTF-8 with BOM + CRLF**, otherwise PowerShell 5.1 misreads Chinese text and breaks the syntax.

### Linux

```bash
cd linux
chmod +x *.sh
./refind-next-linux.sh show
./refind-next-linux.sh
```

Create a double-clickable desktop launcher:

```bash
./install-linux.sh
```

The installer only writes `~/.local/share/nextboot` and `~/.local/bin`; it never touches system directories, so it works on immutable distributions such as Bazzite.
If sudo is unavailable, use `NEXTBOOT_USE_PKEXEC=1 ./refind-next-linux.sh`.

See [`linux/Linux使用说明.txt`](linux/Linux使用说明.txt) for full details, including how to copy the files onto a machine whose Linux partition cannot be read from macOS.

## Requirements

- UEFI boot, a writable ESP, and rEFInd already installed.
- Effective config uses `use_nvram false`. If it is still `true`, run `enable-disk-vars` first (a `.bak` backup is created).
- Administrator/root privileges: reading the ESP already requires elevation, so the password is not only needed when writing.

## What it changes

| Location | When |
|---|---|
| `EFI/refind/vars/PreviousBoot` | Every time you set the next boot |
| `EFI/refind/refind-nextboot-aliases.json` | Only when you capture a custom alias; removed when empty |
| `refind.conf` or its effective `include` | Only if you explicitly run `enable-disk-vars`, with a `.bak` backup |

It does not modify the Bazzite/Windows/macOS system partitions, does not write NVRAM, and does not write the ESP root `refind-vars/`.

## Related projects

Similar tools exist, with different scopes:

- [`lidiaoo/anyboot`](https://github.com/lidiaoo/anyboot): a much larger Tauri GUI with remote control, managing rEFInd / GRUB / OpenCore / systemd-boot / Clover (Apache-2.0).
- [`ilivetruth/refind-next-boot-toolkit`](https://github.com/ilivetruth/refind-next-boot-toolkit): an earlier Windows + Linux CLI tool that requires finding boot strings by hand.
- [`cyperous/refind-next-boot`](https://github.com/cyperous/refind-next-boot): a C# rEFInd boot-order tool for Linux/Windows.
- [Darkhogg's gist](https://gist.github.com/Darkhogg/82a651f40f835196df3b1bd1362f5b8c): a common origin of the community's `PreviousBoot` approach.

`refind-nextboot` focuses on one thing: **next-boot switching for rEFInd only, with script-level implementations on all three platforms, no runtime dependencies, and transparent logic you can audit.**

## Credits

Thanks to the official rEFInd documentation and source code, and to the community's early work on file-backed `PreviousBoot`.

## License

[Apache License 2.0](LICENSE) · [NOTICE](NOTICE)

Original attribution notices must be preserved; modified files must be marked as changed. See section 4 of the LICENSE.
