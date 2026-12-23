#!/usr/bin/env bash
# Build Linux packages (.deb / .AppImage) for ScreenRecorder Desktop
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v cargo >/dev/null 2>&1; then
  echo "❌ Rust / Cargo 未安装：https://rustup.rs" >&2
  exit 1
fi
if ! command -v node >/dev/null 2>&1; then
  echo "❌ Node.js 未安装：https://nodejs.org" >&2
  exit 1
fi
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "⚠️ 未检测到 ffmpeg，运行时录屏需要安装（如 sudo apt install ffmpeg）"
fi
if ! command -v parec >/dev/null 2>&1; then
  echo "⚠️ 未检测到 parec（pulseaudio-utils），Linux 系统声音内录需要安装（如 sudo apt install pulseaudio-utils）"
fi

echo "📦 安装前端依赖…"
if [ -f package-lock.json ]; then
  npm ci
else
  npm install
fi

echo "🧪 运行 Rust 单元与集成测试…"
cargo test --manifest-path src-tauri/Cargo.toml

echo "🔨 构建 Linux 安装包（.deb / .AppImage）…"
APPIMAGE_EXTRACT_AND_RUN=1 NO_STRIP=true npx tauri build

echo ""
echo "✅ 构建完成，产物位置："
find src-tauri/target/release/bundle -type f \( -name "*.deb" -o -name "*.AppImage" -o -name "*.rpm" \) 2>/dev/null | sed 's/^/   /'
