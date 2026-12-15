#!/bin/bash
# 从 macos/app-src-test/ 构建 NextBoot-test.app（单窗口实验版，与日常版隔离）
set -e
SRC="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SRC/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
OUT="${1:-$REPO/dist}"
APP="$OUT/NextBoot-test.app"

echo "== 组装 test App =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
cp "$SRC/launch" "$APP/Contents/MacOS/launch"
chmod 755 "$APP/Contents/MacOS/launch"

echo "== 编译 AppleScript =="
for name in main-menu pre-note workflow; do
  /usr/bin/osacompile -o "$APP/Contents/Resources/$name.scpt" "$SRC/$name.applescript"
done

echo "== 放入核心、对话框、图标 =="
cp "$ROOT/refind-next.py" "$APP/Contents/Resources/refind-next.py"
cp "$REPO/assets/app.icns" "$APP/Contents/Resources/app.icns"
/usr/bin/xcrun swiftc "$SRC/NextBootDialog.swift" -o "$APP/Contents/Resources/NextBootDialog"
chmod 755 "$APP/Contents/Resources/NextBootDialog"

echo "== 校验 =="
[ -x "$APP/Contents/MacOS/launch" ]
[ -f "$APP/Contents/Resources/workflow.scpt" ]
[ -x "$APP/Contents/Resources/NextBootDialog" ]
echo "   test App 完成: $APP"
