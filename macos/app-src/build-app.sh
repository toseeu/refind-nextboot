#!/bin/bash
# 从 macos/app-src/ 的源码重建 NextBoot.app，并打包成 DMG。
# 在 macOS 上运行：bash build-app.sh [输出目录]
# 依赖：macOS 自带的 osacompile / hdiutil / iconutil，无需第三方软件。

set -e
SRC="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SRC/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
OUT="${1:-$REPO/dist}"
APP="$OUT/NextBoot.app"
DMG="$OUT/NextBoot-macOS.dmg"

echo "== 1/5 组装 App 骨架 =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
cp "$SRC/launch" "$APP/Contents/MacOS/launch"
chmod 755 "$APP/Contents/MacOS/launch"

echo "== 2/5 编译 AppleScript =="
for name in main-menu pre-note workflow; do
  /usr/bin/osacompile -o "$APP/Contents/Resources/$name.scpt" "$SRC/$name.applescript"
done

echo "== 3/5 放入 Python 核心、原生对话框与图标 =="
cp "$ROOT/refind-next.py" "$APP/Contents/Resources/refind-next.py"
cp "$REPO/assets/app.icns" "$APP/Contents/Resources/app.icns"
# 原生重启确认对话框（带真复选框）；依赖 macOS 自带 swiftc
/usr/bin/xcrun swiftc "$SRC/NextBootDialog.swift" -o "$APP/Contents/Resources/NextBootDialog"
chmod 755 "$APP/Contents/Resources/NextBootDialog"

echo "== 4/5 校验产物 =="
[ -x "$APP/Contents/MacOS/launch" ]
[ -f "$APP/Contents/Resources/workflow.scpt" ]
[ -f "$APP/Contents/Resources/refind-next.py" ]
[ -f "$APP/Contents/Resources/app.icns" ]
[ -x "$APP/Contents/Resources/NextBootDialog" ]
echo "   App 组装完成: $APP"

echo "== 5/5 打包 DMG =="
mkdir -p "$OUT/.dmgroot"
rm -rf "$OUT/.dmgroot/NextBoot.app"
cp -R "$APP" "$OUT/.dmgroot/"
cp "$REPO/LICENSE" "$REPO/NOTICE" "$OUT/.dmgroot/" 2>/dev/null || true
/usr/bin/hdiutil create -volname NextBoot -srcfolder "$OUT/.dmgroot" -ov -format UDZO "$DMG"
rm -rf "$OUT/.dmgroot"
echo "   完成: $DMG"
