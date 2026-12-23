#!/bin/bash
# 构建 + 无人值守自检（退出码 0 = 全部通过）
set -e
cd "$(dirname "$0")"
./build.sh
echo ""
echo "🧪 运行自检…"
exec ./build/ScreenRecorder.app/Contents/MacOS/ScreenRecorder --selftest
