#!/usr/bin/env bash
# NextBoot for Linux —— 自提权启动脚本
# 直接双击/终端运行均可；会优先用 sudo 提权，再调用同目录的 refind-next.py。

set -euo pipefail

SELF="$0"
if command -v readlink >/dev/null 2>&1; then
    SELF="$(readlink -f "$0" 2>/dev/null || printf '%s\n' "$0")"
fi
DIR="$(cd -- "$(dirname -- "$SELF")" && pwd)"
PY="$DIR/refind-next.py"
PYTHON_BIN="$(command -v python3 2>/dev/null || printf 'python3\n')"

if [ ! -f "$PY" ]; then
    echo "错误：找不到核心脚本 $PY" >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    # 显式要求 pkexec：适合桌面环境、没有 sudo 权限的图形会话
    if [ "${NEXTBOOT_USE_PKEXEC:-0}" = "1" ] && command -v pkexec >/dev/null 2>&1; then
        exec pkexec env PYTHON_BIN="$PYTHON_BIN" NEXTBOOT_USE_PKEXEC=1 "$SELF" "$@"
    fi
    if command -v sudo >/dev/null 2>&1; then
        exec sudo -p "NextBoot 需要管理员权限（读取/修改 EFI 分区）：" "$SELF" "$@"
    fi
    if command -v pkexec >/dev/null 2>&1; then
        exec pkexec env PYTHON_BIN="$PYTHON_BIN" NEXTBOOT_USE_PKEXEC=1 "$SELF" "$@"
    fi
    echo "错误：需要 root 权限，但系统里既没有 sudo 也没有 pkexec。" >&2
    echo "请用：sudo $SELF $*" >&2
    exit 1
fi

if ! command -v "$PYTHON_BIN" >/dev/null 2>&1 && [ ! -x "$PYTHON_BIN" ]; then
    echo "错误：找不到 python3（当前记录为 $PYTHON_BIN）" >&2
    exit 1
fi

exec "$PYTHON_BIN" "$PY" "$@"
