#!/bin/bash
# 从源 SVG 一键重建全套图标：各尺寸 PNG + macOS icns + Windows ico。
# 用法：cd assets && ./build-icons.sh
# 依赖：swiftc / sips / iconutil（均为 macOS 自带），python3。
set -e
cd "$(dirname "$0")"

SVG="refind-edit-boot-wrench-icon.svg"
[ -f "$SVG" ] || { echo "找不到 $SVG"; exit 1; }

# 1) 编译 SVG 渲染器
swiftc -O svg2png.swift -o /tmp/nextboot-svg2png

# 2) 从 SVG 直接渲染 1024 主图（而不是从 icns 反解，源头更干净）
/tmp/nextboot-svg2png "$SVG" icon_1024.png 1024

# 3) 派生各尺寸
for s in 16 32 48 64 128 256 512; do
  sips -z $s $s icon_1024.png --out "icon_${s}.png" >/dev/null 2>&1
done

# 4) macOS icns（标准 iconset 命名）
SET=$(mktemp -d /tmp/nextboot-iconset.XXXX)
cp icon_16.png  "$SET/icon_16x16.png"
cp icon_32.png  "$SET/icon_16x16@2x.png"
cp icon_32.png  "$SET/icon_32x32.png"
cp icon_64.png  "$SET/icon_32x32@2x.png"
cp icon_128.png "$SET/icon_128x128.png"
cp icon_256.png "$SET/icon_128x128@2x.png"
cp icon_256.png "$SET/icon_256x256.png"
cp icon_512.png "$SET/icon_256x256@2x.png"
cp icon_512.png "$SET/icon_512x512.png"
cp icon_1024.png "$SET/icon_512x512@2x.png"
iconutil -c icns "$SET" -o app.icns
rm -rf "$SET"

# 5) Windows ico（PNG 压缩，16/32/48/64/128/256）
python3 - <<'PY'
import struct
from pathlib import Path
sizes = [16, 32, 48, 64, 128, 256]
imgs = {s: Path(f'icon_{s}.png').read_bytes() for s in sizes}
out = bytearray(struct.pack('<HHH', 0, 1, len(sizes)))
off = 6 + 16 * len(sizes)
for s in sizes:
    d = imgs[s]; w = s if s < 256 else 0
    out += struct.pack('<BBBBHHII', w, w, 0, 0, 1, 32, len(d), off)
    off += len(d)
for s in sizes:
    out += imgs[s]
Path('app.ico').write_bytes(out)
print('ico:', len(out), '字节')
PY

# 6) 同步到使用中的 App 与 exe 源码构建目录
APP="$HOME/Applications/NextBoot.app/Contents/Resources/app.icns"
if [ -f "$APP" ]; then
  cp app.icns "$APP"
  lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  [ -x "$lsregister" ] && "$lsregister" -f "$HOME/Applications/NextBoot.app" 2>/dev/null || true
  echo "已同步 macOS App 图标"
fi

echo "完成：PNG(7) + app.icns + app.ico"
file app.icns app.ico
