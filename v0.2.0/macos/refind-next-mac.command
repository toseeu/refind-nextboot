#!/bin/bash
# 双击运行：请求管理员权限后进入交互式菜单。
# 不要求与 refind-next.py 同目录——按以下顺序查找 py：
#   1) 环境变量 REFIND_NEXT_PY 指定的路径
#   2) 本 .command 所在目录
#   3) 用户主目录下的默认安装位置（本文件单独放桌面时用）
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
BUILTIN="$HOME/refind-nextboot/macos/refind-next.py"

if [ -n "${REFIND_NEXT_PY:-}" ] && [ -f "$REFIND_NEXT_PY" ]; then
  SCRIPT="$REFIND_NEXT_PY"
elif [ -f "$DIR/refind-next.py" ]; then
  SCRIPT="$DIR/refind-next.py"
elif [ -f "$BUILTIN" ]; then
  SCRIPT="$BUILTIN"
else
  echo "找不到 refind-next.py。请把 py 放在本文件同目录，或设置 REFIND_NEXT_PY 环境变量。" >&2
  exit 1
fi

PY="$(command -v python3 || true)"
[ -z "$PY" ] && PY=/usr/bin/python3

if [ "$EUID" -ne 0 ]; then
  exec sudo "$PY" "$SCRIPT" "$@"
fi
exec "$PY" "$SCRIPT" "$@"
