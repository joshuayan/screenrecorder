#!/bin/bash
# 打包发布 DMG：build/ScreenRecorder-<版本>-arm64.dmg
# 内容：ScreenRecorder.app + /Applications 拖拽安装（含背景与图标布局美化）
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ScreenRecorder.app"
VERSION=$(defaults read "$(pwd)/$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 1.0)
DMG="build/ScreenRecorder-${VERSION}-arm64.dmg"
VOL="ScreenRecorder"
STAGING=$(mktemp -d /tmp/sr_staging.XXXXXX)
RW=$(mktemp /tmp/sr_rw.XXXXXX).dmg

./build.sh

# 1) 组织安装内容：app + Applications 符号链接 + 背景
cp -R "$APP" "$STAGING/"
ln -sfn /Applications "$STAGING/Applications"
mkdir -p "$STAGING/.background"
swift Scripts/make_background.swift "$STAGING/.background/background.png" >/dev/null

# 2) 可写镜像 → 设置 Finder 布局
hdiutil create -volname "$VOL" -srcfolder "$STAGING" -ov -format UDRW "$RW" >/dev/null
hdiutil detach "/Volumes/$VOL" -force >/dev/null 2>&1 || true
hdiutil attach "$RW" -mountpoint "/Volumes/$VOL" -nobrowse >/dev/null

echo "🎨 应用安装窗口布局…（若系统询问“终端想控制 Finder”，允许即可；不授权则跳过美化）"
osascript Scripts/dmg_layout.applescript >/dev/null 2>&1 &
OSA_PID=$!
timed_out=0
for _ in $(seq 1 30); do
    kill -0 "$OSA_PID" 2>/dev/null || break
    sleep 0.5
done
if kill -0 "$OSA_PID" 2>/dev/null; then
    timed_out=1
    kill "$OSA_PID" 2>/dev/null || true
    sleep 1
    kill -9 "$OSA_PID" 2>/dev/null || true
fi
wait "$OSA_PID" 2>/dev/null || true
[ "$timed_out" = "1" ] && echo "⚠️ 布局脚本超时（Finder 自动化未授权），已降级为普通布局"

sleep 1
hdiutil detach "/Volumes/$VOL" >/dev/null

# 3) 压缩为发布格式
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG" >/dev/null
rm -rf "$STAGING" "$RW"

echo "✅ 打包完成: ${DMG}（$(du -h "$DMG" | cut -f1 | tr -d ' ')）"
echo "   双击挂载后，将 ScreenRecorder 拖入 Applications 即完成安装"
