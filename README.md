# ScreenRecorder · 录屏工具

原生 macOS 录屏工具（Swift + AVFoundation + ScreenCaptureKit + Carbon 全局热键），支持：

- 🖥 **全屏录制**（鼠标所在屏幕）
- ▭ **区域录制**（拖拽框选，带尺寸标注，Enter 确认 / Esc 取消）
- 🪟 **应用/窗口录制**（基于 ScreenCaptureKit，默认采用独立窗口捕获模式，切到其他应用/台前调度/被遮挡仍可后台录制不空白）
- 🎙 **纯录音模式（`.m4a`）与录音设备选择**（支持只录麦克风、只录系统声或双路混音；可指定具体麦克风输入设备，断连自动回退系统默认）
- 📝 **悬浮提示稿（提词器）**（录音时可同步显示文稿，支持 `.txt`/`.md` 导入、随录音自动滚动、字号/速度/透明度调节及录屏隐藏）
- ▬ **精简悬浮工具栏（横排/竖排 + 贴边自动缩小 + 录屏隐藏）**（低频开关收进「设置」菜单，录制中自动缩为极简胶囊；拖到屏幕左/右边缘自动切换竖排窄条并贴边吸附，离开自动缩为细条把手；默认开启录屏隐藏，不入镜）
- 🎙 **双路实时混音（麦克风 + 系统声音）**（基于 ScreenCaptureKit 系统内录与 `AudioMixer` 48kHz 立体声软限幅混音；完整面板与单行工具栏均提供独立 `NSSwitch` 开关，完整面板支持录制中实时调节两路音量滑块）
- 🖱 **鼠标指针与点击轨迹开关**（默认录制，可在面板 / 工具栏 / 菜单栏一键隐藏）
- 📷 **录制过程中截图**（截取当前录制区域），也支持空闲时整屏/区域截图
- ⌨️ **全局快捷键**（Carbon 实现，无需辅助功能权限，应用不在前台也生效）
- ⏱ 录像时长与真实时长一致（静止画面自动补帧）
- 💾 输出：默认 `~/Movies/ScreenRecorder/`，可在「目录设置」中分别为**截图**（`.png`）、**视频**（`.mov`）、**音频**（`.m4a`）自定义保存文件夹

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⇧⌘R` | 开始全屏录制 / 停止录制 |
| `⇧⌘A` | 区域录制（框选后开始；录制中按下 = 停止） |
| `⇧⌘W` | 应用录制（选择具体应用窗口或整个应用；录制中按下 = 停止） |
| `⇧⌘U` | 只录音（输出 `.m4a`，纯麦克风无需屏幕录制权限；录制中按下 = 停止） |
| `⇧⌘P` | 打开/关闭悬浮提示稿（提词器）窗口 |
| `⇧⌘S` | 截图（录制中截取当前录制区域；空闲时整屏截图） |
| `⇧⌘X` | 区域截图（框选后截图；录制中禁用，避免遮罩入镜） |
| `⇧⌘M` | 开/关麦克风（下一次录制生效） |
| `Enter` / **双击选区内** | 确认选区 |
| `Esc` / 右键 | 取消选区 |
| `Backspace` | 清除当前选区，重新框选 |
| `⌘M` | 最小化控制面板/工具栏到菜单栏（也可点击左上角黄色 `−` 按钮） |
| `⌘Q`（菜单栏菜单） | 退出应用（录制中会先安全落盘再退出） |

菜单栏右侧有 `● REC` 状态图标（录制中显示红点与计时），等价提供全部操作。

**选区交互细节**：拖拽框选（位移超过 3pt 才重选，避免手抖清掉已有选区）；选区内单击保留选区、选区外单击清除重选；双击选区内（含 10pt 容差）确认。选区期间覆盖层位于 screenSaver 层级盖住整屏（含菜单栏/程序坞），应用被激活并周期性夺回键盘焦点——期间所有键盘输入只发给选区层，其他快捷键与菜单动作一律拦截（蜂鸣提示），不会影响其他应用。

## 构建与运行

需要 Xcode Command Line Tools（`xcode-select --install`），无需 Xcode 工程：

```bash
./build.sh                 # 编译打包 build/ScreenRecorder.app（swiftc 直接构建）
open build/ScreenRecorder.app
./test.sh                  # 构建 + 无人值守自检（见下）
```

应用为菜单栏工具形态（无 Dock 图标）：悬浮控制面板 / 单行悬浮工具栏 + 菜单栏状态图标。关闭或最小化窗口后应用继续驻留，从菜单栏 `🪟 显示控制面板` / `▬ 显示工具栏` 可重新打开，并通过 `▬ 工具栏` / `⤢` 或菜单栏一键切换显示方式。

## 打包 DMG（分发）

```bash
./dist.sh                  # 产出 build/ScreenRecorder-<版本>-arm64.dmg
```

DMG 为压缩格式（UDZO/zlib-9），内含 `ScreenRecorder.app` 与 `/Applications` 符号链接，并带美化安装窗口（浅色渐变背景 + 拖拽箭头 + 图标注布局）。双击挂载后把 ScreenRecorder 拖入 Applications 即完成安装。

说明：布局美化通过 Finder 自动化（osascript）完成，若系统提示「终端想控制 Finder」允许即可；未授权时脚本会自动降级为无美化的普通 DMG，内容不受影响。每次 `dist.sh` 都会重新编译并覆盖旧 DMG（ad-hoc 签名会变化，系统可能要求重新授予屏幕录制/麦克风权限）。

## 首次使用的权限（macOS 强制，QuickTime/OBS 同样要求）

1. 启动后首次开始录制时，如系统提示「屏幕录制」权限：在 **系统设置 → 隐私与安全性 → 屏幕录制** 中允许本应用，然后**完全退出并重启应用**（未授权时录制内容为空/失败）。
2. 麦克风权限**不会自动弹出**——菜单栏应用（`LSUIElement`）启动时不在前台，macOS 会吞掉自动发起的授权弹窗。请在控制面板点击 **「🎙 申请麦克风权限」** 按钮主动申请，或手动到 **系统设置 → 隐私与安全性 → 麦克风** 开启。授权前仍可纯画面录制。
3. `build.sh` 每次重新编译都会重新做 ad-hoc 签名，系统可能视为新应用需要重新授权一次；如不想重复授权，保持使用同一个构建产物。

自查权限状态（须在 App 自身身份下运行，裸二进制读到的 TCC 状态不属于本应用）：

```bash
./build/ScreenRecorder.app/Contents/MacOS/ScreenRecorder --miccheck
# 麦克风权限: 3 · 已允许
# 麦克风设备: MacBook Pro麦克风
# 屏幕录制权限: 已授权
```

端到端语音验证（走 LaunchServices，与双击运行同一条路径；结果写入 `/tmp/sr_voicetest.log`）：

```bash
open build/ScreenRecorder.app --args --voicetest
```

授权后也可以在**应用内**一键验证：菜单栏 `● REC` → **🧪 语音自检**（录 3.5 秒并检查成片音轨能量）。推荐用这个——macOS 的 TCC 按「责任进程」判定权限，从终端直接执行二进制时读到的授权状态与应用实例不一致（实测同一构建：CLI 报「未决定」而 GUI 实例已授权），只有应用进程内的结果才与实际使用一致。

## 自检（无人值守验证）

```bash
./build/ScreenRecorder.app/Contents/MacOS/ScreenRecorder --selftest
```

在屏幕左上短暂显示一张绿色测试卡片，对以下各项做**像素级**验证，退出码 0 = 全部通过：

- 输出目录、全局快捷键注册与事件派发、麦克风设备
- 整屏截图的 AppKit→CG 坐标换算（卡片中心采样）
- 区域录制：cropRect 裁剪正确性、录像时长≈真实时长（静止画面补帧）、视频轨
- 录制过程中截图及其内容
- 全屏录制：文件、时长、内容、视频轨（麦克风已授权时还验证语音音轨）
- 音频编码链路：合成 440Hz 音调走与录制**相同**的 AAC 配置，编码后解码回来
  比对峰值（应≈0.50）。此检查不依赖麦克风权限，因此无授权也能验证"带声音"的编码环节

> 坐标系说明：`AVCaptureScreenInput.cropRect` 为显示器局部坐标、原点左下（见 SDK 头文件 `AVCaptureInput.h`）；`CGWindowListCreateImage` 为 CG 全局坐标、原点左上。换算集中在 `Sources/ScreenGeometry.swift`。
>
> 活桌面上自检卡片可能被其他窗口遮挡（如全屏应用、macOS 独立 Space——全屏窗口层级高于 `.floating`）。自检会在全屏录制前先确认卡片仍可见，被遮挡时该项标记为「跳过」而非失败。因此**自检期间请勿切到全屏应用或最小化窗口**。
>
> **屏幕锁定时**（`loginwindow` 在 layer ≥ 2000 铺全屏遮罩），本进程的窗口能注册进窗口列表但不会真正合成上屏、也无法成为 key window。此时自检会自动识别锁屏状态，把 5 项依赖「窗口是否真的上屏」的像素/焦点校验标记为「⏭️ 跳过」并以退出码 0 结束，不会抛出一串误导性的 ❌。想拿到完整结论，请先解锁屏幕。

## 项目结构

```
Sources/
  main.swift              入口（.accessory 菜单栏应用，--selftest 分支）
  AppCoordinator.swift    协调器：快捷键/选区/应用选择/录制/截图/UI 状态机、菜单栏、退出前安全落盘
  AppWindowCatalog.swift  ScreenCaptureKit 应用与窗口枚举模型
  AppPickerPanel.swift    应用/窗口选择面板（搜索、模式切换、图标列表）
  RecorderController.swift 录制引擎：屏幕/窗口/应用 + 麦克风/系统声混音 → AVAssetWriter(H.264/AAC)，静止画面补帧
  AudioMixer.swift         实时双路混音器（48kHz 立体声重采样、时间对齐与软限幅）
  Screenshotter.swift     截图（CGWindowListCreateImage，Retina @2x PNG）
  SelectionOverlay.swift  全屏框选覆盖层（遮罩/红框/尺寸标注/键盘操作）
  HotKeyCenter.swift      Carbon RegisterEventHotKey 全局热键
  ControlPanel.swift      悬浮控制面板
  TeleprompterPanel.swift 悬浮提示稿（提词器，支持导入/自动滚动/录屏隐藏）
  FolderSettingsPanel.swift 保存文件夹设置（截图 / 视频 / 音频独立目录）
  ScreenGeometry.swift    三套坐标系换算
  OutputStore.swift       输出目录与文件命名
  SelfTest.swift          无人值守自检
Scripts/
  make_background.swift   生成 DMG 安装窗口背景（渐变+箭头+文案）
  dmg_layout.applescript  设置 DMG 窗口图标布局与背景
Resources/Info.plist      应用描述与隐私权限文案
build.sh / dist.sh / test.sh  构建 / 打包 DMG / 构建+自检
```

## Windows 与 Linux 版本

仓库 `desktop/` 目录提供基于 **Rust + Tauri v2 + 原生采集（`xcap` / `cpal` / `FFmpeg`）** 的 Windows 与 Linux 跨平台版本（支持全屏/区域/应用窗口录制、完整面板与单行悬浮工具栏、系统托盘、实时双路混音、鼠标轨迹开关、全局快捷键与截图），并通过 GitHub Actions 自动构建 `.exe` / `.msi` / `.deb` / `.AppImage` 安装包。

详见 [desktop/README.md](desktop/README.md) 与 [.github/workflows/build-desktop.yml](.github/workflows/build-desktop.yml)。

## 已知边界

- 输出为 `.mov`（macOS 原生播放；如需 mp4 可用 `ffmpeg -i in.mov -c copy out.mp4`）。
- 麦克风状态与鼠标轨迹开关在录制开始后不可切换（AVFoundation 不支持运行中增删输入），请在录制间隙切换。
- 应用后台录制在切换应用、被其他窗口遮挡、台前调度/多桌面切换时均可正常继续；但若将目标窗口最小化到程序坞或按 `⌘H` 隐藏，macOS 会暂停其画面重绘，录像会停留在最后一帧（而非变空白），直到恢复显示。
- 区域截图在录制中禁用（避免选区遮罩被录进画面）；录制中用 `⇧⌘S` 直接截取当前录制区域。
- 快捷键为系统级注册，若与其他应用冲突（如个别应用的 ⇧⌘S）以本工具为先，可在菜单栏退出本工具临时让出。
