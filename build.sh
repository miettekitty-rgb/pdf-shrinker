#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

echo "正在编译命令行工具 pdf-shrink…"
swiftc -O -swift-version 5 \
  Sources/PDFShrinkCore.swift Sources/PDFToWord.swift Sources/main.swift \
  -o pdf-shrink \
  -framework PDFKit -framework AppKit -framework CoreGraphics -framework ImageIO

echo "正在编译 App：PDF压缩工具.app…"
APP="PDF压缩工具.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 \
  Sources/PDFShrinkCore.swift Sources/PDFToWord.swift Sources/App.swift \
  -o "$APP/Contents/MacOS/PDFShrink" \
  -framework AppKit -framework PDFKit -framework CoreGraphics \
  -framework ImageIO -framework UniformTypeIdentifiers

cp Resources/Info.plist "$APP/Contents/Info.plist"
chmod +x pdf-shrink "$APP/Contents/MacOS/PDFShrink"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "完成："
echo "  命令行：$(pwd)/pdf-shrink"
echo "  App：$(pwd)/$APP"
