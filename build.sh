#!/bin/bash
# 编译并打包 ScreenRecorder.app（无需 Xcode 工程，直接 swiftc）
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ScreenRecorder.app"
BIN="$APP/Contents/MacOS/ScreenRecorder"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "🔨 编译中…"
swiftc -O -swift-version 5 \
  -target arm64-apple-macos13.0 \
  -o "$BIN" \
  Sources/*.swift

cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f README.md ] && cp README.md "$APP/Contents/Resources/README.md" || true

# 本地 ad-hoc 签名：TCC 权限归属应用本身
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "✅ 构建完成: $APP"
echo "   运行: open $APP"
echo "   自检: $BIN --selftest"
