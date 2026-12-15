#!/usr/bin/env bash
# 把 NextBoot 安装到当前 Linux 用户目录，并生成可双击的桌面启动项。
# 不会改动 ESP、不会改动系统目录；卸载只需删除 ~/.local/share/nextboot 和桌面项。

set -euo pipefail

SRC="$0"
if command -v readlink >/dev/null 2>&1; then
    SRC="$(readlink -f "$0" 2>/dev/null || printf '%s\n' "$0")"
fi
LINUX_DIR="$(cd -- "$(dirname -- "$SRC")" && pwd)"
DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
BIN_HOME="${XDG_BIN_HOME:-$HOME/.local/bin}"
PREFIX="$DATA_HOME/nextboot"
DESKTOP_DIR="$DATA_HOME/applications"
DESKTOP_FILE="$DESKTOP_DIR/nextboot.desktop"
BIN_LINK="$BIN_HOME/nextboot"

for f in refind-next.py refind-next-linux.sh; do
    if [ ! -f "$LINUX_DIR/$f" ]; then
        echo "错误：源文件缺失：$LINUX_DIR/$f" >&2
        exit 1
    fi
done

mkdir -p "$PREFIX" "$DESKTOP_DIR" "$BIN_HOME"
install -m 644 "$LINUX_DIR/refind-next.py" "$PREFIX/refind-next.py"
install -m 755 "$LINUX_DIR/refind-next-linux.sh" "$PREFIX/refind-next-linux.sh"

ICON="$PREFIX/nextboot.png"
if [ -f "$LINUX_DIR/../assets/icon_48.png" ]; then
    install -m 644 "$LINUX_DIR/../assets/icon_48.png" "$ICON"
else
    ICON="preferences-system"
fi

python3 - "$DESKTOP_FILE" "$PREFIX" "$ICON" <<'PY'
import sys
out_path, prefix, icon = sys.argv[1:4]
launcher = prefix + "/refind-next-linux.sh"
try_exec = "" if " " in launcher else "TryExec=" + launcher + "\n"
content = (
    "[Desktop Entry]\n"
    "Type=Application\n"
    "Name=NextBoot (rEFInd)\n"
    "GenericName=Set next boot\n"
    "Comment=只设置下一次启动系统，不改变 rEFInd 默认的“上次启动”\n"
    "Exec=\"{launcher}\"\n"
    "{try_exec}"
    "Path={prefix}\n"
    "Terminal=true\n"
    "Icon={icon}\n"
    "Categories=System;Utility;\n"
    "StartupNotify=false\n"
).format(launcher=launcher, try_exec=try_exec, prefix=prefix, icon=icon)
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(content)
PY
chmod 644 "$DESKTOP_FILE"

if [ -e "$BIN_LINK" ] || [ -L "$BIN_LINK" ]; then
    if [ "$(readlink -f "$BIN_LINK" 2>/dev/null || true)" != "$PREFIX/refind-next-linux.sh" ]; then
        echo "[提示] $BIN_LINK 已存在且不是本工具的链接，未覆盖。"
    fi
else
    ln -s "$PREFIX/refind-next-linux.sh" "$BIN_LINK"
    echo "已创建命令链接：$BIN_LINK"
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
fi

echo "安装完成："
echo "  程序目录: $PREFIX"
echo "  桌面启动项: $DESKTOP_FILE"
echo "  终端命令: $BIN_LINK （若 ~/.local/bin 不在 PATH，请用绝对路径）"
echo "说明：桌面项会打开终端，sudo/pkexec 会在那里询问密码。"
