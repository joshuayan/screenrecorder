# Build Windows installer (.exe NSIS / .msi) for ScreenRecorder Desktop
$ErrorActionPreference = "Stop"

Set-Location (Join-Path $PSScriptRoot "..")

Write-Host "Checking prerequisites..."
if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Rust / Cargo not found. Install from https://rustup.rs"
}
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    throw "Node.js not found. Install LTS from https://nodejs.org"
}
if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
    Write-Warning "FFmpeg not found on PATH. Runtime recording requires FFmpeg: winget install Gyan.FFmpeg"
}

Write-Host "Installing npm dependencies..."
if (Test-Path "package-lock.json") {
    npm ci
} else {
    npm install
}

Write-Host "Running Rust unit & integration tests..."
cargo test --manifest-path src-tauri/Cargo.toml

Write-Host "Building Tauri Windows installers..."
npx tauri build

Write-Host ""
Write-Host "Build completed. Output artifacts:"
Get-ChildItem -Path "src-tauri/target/release/bundle" -Recurse -File |
    Where-Object { $_.Extension -in ".exe", ".msi" } |
    ForEach-Object { Write-Host "  $($_.FullName)" }
