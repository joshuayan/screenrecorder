# ScreenRecorder Desktop（Windows & Linux）

基于 **Rust + Tauri v2 + 原生采集（`xcap` / `cpal` / `FFmpeg`）** 实现的跨平台桌面录屏工具，功能与仓库根目录的 macOS 原生 Swift 版保持一致：

- 全屏录制 / 区域框选录制 / 指定应用与窗口录制（`xcap` 独立窗口捕获）
- 只录音模式（48kHz 立体声 192kbps AAC `.m4a`）与麦克风录音设备选择（断连自动回退系统默认）
- 悬浮提示稿（提词器）：支持编辑、导入 `.txt` / `.md`、随录音自动滚动、字号/速度/透明度调节
- 完整控制面板（`440 × 668`）与精简悬浮工具栏（横排 `436 × 46` / 竖排 `50 × 300`，支持贴边吸附与靠边自动缩为细条把手，录制中自动缩为极简胶囊）一键切换
- 最小化到系统托盘（关闭主窗口自动隐藏到托盘，托盘菜单提供全部操作与安全退出）
- 实时双路混音：
  - **麦克风**：`cpal` 跨平台采集
  - **系统声音**：Windows 原生 WASAPI Loopback（`cpal`）；Linux PulseAudio / PipeWire Monitor（`parec` / `pactl`）
  - **混音引擎**：48kHz 立体声重采样、60ms 滑动时间窗对齐、软限幅防破音、录制中实时调节两路音量
- 鼠标轨迹开关（Windows `gdigrab -draw_mouse` / Linux `x11grab -draw_mouse`）
- 录制中截图 / 空闲全屏与区域截图
- 全局快捷键（Windows/Linux：`Ctrl+Shift+R/A/W/U/P/S/X/M`；macOS：`Cmd+Shift+R/A/W/U/P/S/X/M`）
- 输出目录：默认 `~/Videos/ScreenRecorder/`，可在「目录设置」中分别为**截图**（`.png`）、**视频**（`.mp4`）、**音频**（`.m4a`）自定义保存文件夹

## 运行依赖

- **Windows**：需要安装 [FFmpeg](https://ffmpeg.org/) 并加入 `PATH`（推荐 `winget install Gyan.FFmpeg`）。
- **Linux**：
  - 运行依赖：`ffmpeg`、`pulseaudio-utils`（用于 `parec` / `pactl` 内录系统声音，PipeWire 需启用 `pipewire-pulse`）。
  - X11 桌面下全屏/区域录制自动使用 `x11grab`；Wayland 下自动回退至 `xcap` 采集（具体窗口捕获能力取决于桌面合成器支持）。

## 本地构建

### Windows（PowerShell）

```powershell
powershell -ExecutionPolicy Bypass -File desktop/scripts/build-windows.ps1
```

产物位于 `desktop/src-tauri/target/release/bundle/`（NSIS `.exe` 与 `.msi`）。

### Linux（Ubuntu / Debian）

先安装系统开发库：

```bash
sudo apt-get update && sudo apt-get install -y \
  libwebkit2gtk-4.1-dev libayatana-appindicator3-dev librsvg2-dev patchelf \
  libasound2-dev libxcb1-dev libxcb-randr0-dev libxcb-res0-dev \
  libpipewire-0.3-dev libspa-0.2-dev libclang-dev libdbus-1-dev \
  ffmpeg pulseaudio-utils
```

再执行构建脚本：

```bash
chmod +x desktop/scripts/build-linux.sh
./desktop/scripts/build-linux.sh
```

产物位于 `desktop/src-tauri/target/release/bundle/`（`.deb` 与 `.AppImage`）。

## GitHub Actions 自动构建

仓库已配置 [.github/workflows/build-desktop.yml](../.github/workflows/build-desktop.yml)，推送 `desktop/**` 或手动触发 `workflow_dispatch` 时会自动在 `windows-latest` 与 `ubuntu-24.04` 上运行测试并打包上传 Windows（`.exe` / `.msi`）和 Linux（`.deb` / `.AppImage`）产物。

## 目录结构

```
desktop/
  package.json
  scripts/
    gen-icons.py          纯 Python 生成应用与托盘图标
    build-windows.ps1     Windows 本地测试与打包脚本
    build-linux.sh        Linux 本地测试与打包脚本
  ui/                     轻量化 Web UI（适配深浅色模式）
    index.html / styles.css / app.js   完整面板 + 单行悬浮工具栏
    picker.html / picker.js            应用/窗口选择器
    overlay.html / overlay.js          全屏框选遮罩
    prompter.html / prompter.js        悬浮提示稿（提词器）
    folders.html / folders.js          保存文件夹设置（截图 / 视频 / 音频）
  src-tauri/
    Cargo.toml / build.rs / tauri.conf.json / capabilities/
    icons/
    src/
      main.rs / lib.rs    Tauri 入口、托盘、全局快捷键与 IPC 命令
      config.rs           持久化设置、输出命名与偶像素尺寸计算
      catalog.rs          应用与窗口枚举（过滤系统外壳进程）
      audio_mixer.rs      48kHz 立体声实时混音器与软限幅
      audio_capture.rs    麦克风 + WASAPI Loopback / PulseAudio Monitor 采集
      screenshot.rs       全屏 / 区域 / 单窗口截图
      recorder.rs         FFmpeg 管线（gdigrab / x11grab / RGBA pipe + TCP 混音）
```
