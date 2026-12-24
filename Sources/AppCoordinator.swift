import AVFoundation
import Carbon
import Cocoa

/// 应用协调器：串联快捷键、选区、录制、截图、控制面板与菜单栏状态。
final class AppCoordinator: NSObject {
    static let shared = AppCoordinator()

    let recorder = RecorderController.shared
    let overlay = SelectionOverlayController()
    let appPicker = AppPickerController()
    let prompter = TeleprompterController()
    let folderSettings = FolderSettingsController()

    private var panelController: ControlPanelController?
    private var statusItem: NSStatusItem?
    private var ticker: Timer?
    private(set) var lastResult = "就绪"

    // MARK: - 启动

    func start() {
        recorder.probeAudio()
        // 启动即检查屏幕录制权限：缺失时主动申请，并在控制面板上以醒目按钮暴露入口
        // （面板的权限提示条已说明原因，这里不再重复写进 lastResult，避免两条橙色警告重叠）
        if !recorder.screenAuthorized {
            recorder.requestScreenAccess()
        }
        recorder.onStateChange = { [weak self] in self?.refreshUI() }
        recorder.onFinish = { [weak self] url, error in
            guard let self else { return }
            if let error {
                self.lastResult = "❌ 保存失败：\(error.localizedDescription)"
            } else {
                let audio = self.recorder.lastSessionAudioSummary
                let extra = self.recorder.lastStopNote.map { "，\($0)" } ?? ""
                self.lastResult = "✅ 已保存 \(url.lastPathComponent)（\(audio)\(extra)）"
                NSSound.beep()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            self.refreshUI()
        }

        panelController = ControlPanelController(coordinator: self)
        panelController?.onVisibilityChange = { [weak self] in
            self?.rebuildStatusMenu()
        }
        prompter.coordinator = self
        prompter.onVisibilityChange = { [weak self] in
            self?.rebuildStatusMenu()
            self?.panelController?.refresh()
        }
        folderSettings.onChange = { [weak self] in
            self?.refreshUI()
        }
        panelController?.show()
        installMainMenu()
        installStatusItem()
        registerHotKeys()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recorder.refreshMicStatus()
            self?.refreshUI()
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recorder.refreshMicStatus()
            self?.refreshUI()
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recorder.refreshMicStatus()
            self?.refreshUI()
        }
        refreshUI()
    }

    // MARK: - 主菜单（确保面板聚焦时 ⌘Q / ⌘W / ⌘C / ⌘V / ⌘A 生效）

    func installMainMenu() {
        let mainMenu = NSMenu()

        // 应用菜单
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let quitItem = NSMenuItem(title: "退出录屏工具", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 编辑菜单（支持搜索框等输入框内的拷贝/粘贴/全选）
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 窗口菜单
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - 全局快捷键（Carbon，无需辅助功能权限）

    private func registerHotKeys() {
        let cmdShift = UInt32(cmdKey | shiftKey)
        let bindings: [(Int, () -> Void, String)] = [
            (kVK_ANSI_R, { [weak self] in self?.toggleRecordFullscreen() }, "⇧⌘R 全屏录制/停止"),
            (kVK_ANSI_A, { [weak self] in self?.toggleRecordRegion() }, "⇧⌘A 区域录制"),
            (kVK_ANSI_W, { [weak self] in self?.toggleRecordApp() }, "⇧⌘W 应用录制"),
            (kVK_ANSI_U, { [weak self] in self?.toggleRecordAudioOnly() }, "⇧⌘U 只录音"),
            (kVK_ANSI_P, { [weak self] in self?.togglePrompter() }, "⇧⌘P 提示稿"),
            (kVK_ANSI_S, { [weak self] in self?.takeScreenshot() }, "⇧⌘S 截图"),
            (kVK_ANSI_X, { [weak self] in self?.takeRegionScreenshot() }, "⇧⌘X 区域截图"),
            (kVK_ANSI_M, { [weak self] in self?.toggleMic(nil) }, "⇧⌘M 麦克风")
        ]
        for (code, action, name) in bindings {
            if !HotKeyCenter.shared.register(keyCode: code, modifiers: cmdShift, action: action) {
                NSLog("⚠️ 快捷键注册失败：\(name)（可能与其他应用冲突）")
                lastResult = "⚠️ 快捷键 \(name) 注册失败（与其他应用冲突）"
            }
        }
    }

    // MARK: - 动作（按钮与快捷键共用）

    /// ⇧⌘R：空闲=开始全屏录制（鼠标所在屏）；录制中=停止
    @objc func toggleRecordFullscreen() {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard !overlay.isActive, !appPicker.isActive, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            return
        }
        guard let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main else { return }
        let audio = recorder.plannedAudioSummary
        recorder.start(target: .display(ScreenGeometry.displayID(of: screen))) { [weak self] err in
            guard let self else { return }
            if let err {
                self.lastResult = "❌ \(err)"
            } else {
                self.lastResult = "● 全屏录制中（\(audio)）"
            }
            self.refreshUI()
        }
    }

    /// ⇧⌘A：空闲=框选区域开始录制；录制中=停止
    @objc func toggleRecordRegion() {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard !overlay.isActive, !appPicker.isActive, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            return
        }
        overlay.begin(on: nil) { [weak self] rect in
            guard let self else { return }
            guard let rect, rect.width >= 8, rect.height >= 8 else {
                self.lastResult = "已取消选区"
                self.refreshUI()
                return
            }
            let screen = ScreenGeometry.screenContaining(rect)
            let audio = self.recorder.plannedAudioSummary
            self.recorder.start(target: .region(display: ScreenGeometry.displayID(of: screen), rect: rect)) { [weak self] err in
                guard let self else { return }
                if let err {
                    self.lastResult = "❌ \(err)"
                } else {
                    self.lastResult = "● 区域录制中（\(audio)）"
                }
                self.refreshUI()
            }
        }
        lastResult = "请在屏幕上框选录制区域…"
        refreshUI()
    }

    /// ⇧⌘W：空闲=选择具体应用或窗口开始录制；录制中=停止
    @objc func toggleRecordApp() {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard !recorder.isStarting, !recorder.isStopping, !overlay.isActive, !appPicker.isActive else {
            NSSound.beep()
            return
        }
        appPicker.begin { [weak self] target in
            guard let self else { return }
            guard let target else {
                self.lastResult = "已取消选择应用"
                self.refreshUI()
                return
            }
            if let pid = target.targetPID {
                NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateIgnoringOtherApps])
            }
            let startRecordingWithTarget: (CaptureTarget) -> Void = { [weak self] finalTarget in
                guard let self else { return }
                self.lastResult = "⏳ 正在启动应用录制…"
                self.refreshUI()
                let audio = self.recorder.plannedAudioSummary
                self.recorder.start(target: finalTarget) { [weak self] err in
                    guard let self else { return }
                    if let err {
                        self.lastResult = "❌ \(err)"
                    } else {
                        self.lastResult = "● 应用录制中：\(finalTarget.displayLabel)（\(audio)）"
                    }
                    self.refreshUI()
                }
            }
            if case .window(let w) = target, (w.isStageManagerThumbnail || !w.isOnScreen) {
                self.lastResult = "⏳ 正在展开目标窗口并启动录制…"
                self.refreshUI()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    AppWindowCatalog.refreshWindowTarget(w) { refreshed in
                        startRecordingWithTarget(.window(refreshed))
                    }
                }
            } else if case .application(let a) = target,
                      (a.primaryWindow == nil
                          || a.primaryWindow?.isStageManagerThumbnail == true
                          || a.primaryWindow?.isOnScreen == false) {
                self.lastResult = "⏳ 正在展开目标应用窗口并启动录制…"
                self.refreshUI()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    AppWindowCatalog.refreshApplicationTarget(a) { refreshed in
                        startRecordingWithTarget(.application(refreshed))
                    }
                }
            } else {
                startRecordingWithTarget(target)
            }
        }
        lastResult = "请选择要录制的应用或窗口…"
        refreshUI()
    }

    /// ⇧⌘U：空闲=仅录音（.m4a）；录制中=停止
    @objc func toggleRecordAudioOnly() {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard !overlay.isActive, !appPicker.isActive, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            return
        }
        recorder.refreshMicStatus()
        if recorder.micWanted && recorder.micExists && !recorder.micAuthorized && !recorder.systemAudioWanted {
            requestMicPermission()
            return
        }
        let audio = recorder.plannedAudioSummary
        let devName = recorder.micWillBeUsed ? recorder.activeMicDeviceName : ""
        recorder.start(target: .audioOnly(deviceName: devName)) { [weak self] err in
            guard let self else { return }
            if let err {
                self.lastResult = "❌ \(err)"
            } else {
                self.lastResult = "● 仅录音中（\(audio)）"
                if self.prompter.hasScript && !self.prompter.isVisible {
                    self.prompter.show()
                }
            }
            self.refreshUI()
        }
    }

    /// ⇧⌘P：打开/关闭提示稿悬浮窗
    @objc func togglePrompter() {
        prompter.toggle()
        refreshUI()
    }

    /// 切换录音设备（支持 NSPopUpButton 与 NSMenuItem）
    @objc func selectMicDevice(_ sender: Any?) {
        guard !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            refreshUI()
            return
        }
        let deviceID: String
        if let popup = sender as? NSPopUpButton {
            deviceID = (popup.selectedItem?.representedObject as? String) ?? ""
        } else if let item = sender as? NSMenuItem {
            deviceID = (item.representedObject as? String) ?? ""
        } else {
            return
        }
        recorder.selectedMicDeviceID = deviceID
        refreshUI()
    }

    /// 手动刷新可用录音设备列表
    @objc func refreshAudioDevices() {
        recorder.refreshMicStatus()
        refreshUI()
    }

    @objc func stopRecording() {
        guard !overlay.isActive else { NSSound.beep(); return }
        recorder.stop()
    }

    /// ⇧⌘S：录制中=截取当前录制目标；空闲=整屏截图
    @objc func takeScreenshot() {
        guard !overlay.isActive else { NSSound.beep(); return }
        let savedURL: URL?
        if recorder.isRecording {
            switch recorder.recordingTarget {
            case .window(let w):
                savedURL = recorder.snapshotCurrentFrame().flatMap(Screenshotter.save(cgImage:))
                    ?? Screenshotter.captureWindow(windowID: w.windowID)
            case .application:
                savedURL = recorder.snapshotCurrentFrame().flatMap(Screenshotter.save(cgImage:))
                    ?? Screenshotter.capture(region: nil)
            case .audioOnly:
                savedURL = Screenshotter.capture(region: nil)
            default:
                let region = recorder.recordingRegion
                    ?? (recorder.recordingDisplayFrame.isNull ? nil : recorder.recordingDisplayFrame)
                savedURL = Screenshotter.capture(region: region)
            }
        } else {
            savedURL = Screenshotter.capture(region: nil)
        }
        if let url = savedURL {
            lastResult = "✅ 已保存 \(url.lastPathComponent)"
            NSSound.beep()
        } else {
            lastResult = "❌ 截图失败（可能缺少「屏幕录制」权限）"
        }
        refreshUI()
    }

    /// ⇧⌘X：框选区域截图（录制中禁用，避免选区遮罩被录进画面）
    @objc func takeRegionScreenshot() {
        guard !overlay.isActive, !appPicker.isActive,
              !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            return
        }
        overlay.begin(on: nil) { [weak self] rect in
            guard let self else { return }
            guard let rect, rect.width >= 8, rect.height >= 8 else { return }
            if let url = Screenshotter.capture(region: rect) {
                self.lastResult = "✅ 已保存 \(url.lastPathComponent)"
                NSSound.beep()
            } else {
                self.lastResult = "❌ 截图失败"
            }
            self.refreshUI()
        }
        lastResult = "请在屏幕上框选截图区域…"
        refreshUI()
    }

    /// ⇧⌘M：开关麦克风录音（下一次录制生效；AVFoundation 不支持录制中途增删输入）
    @objc func toggleMic(_ sender: Any? = nil) {
        guard !overlay.isActive, !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            refreshUI()
            return
        }
        if let sw = sender as? NSSwitch {
            recorder.micWanted = (sw.state == .on)
        } else {
            recorder.micWanted.toggle()
        }
        if recorder.micWanted && recorder.micExists && !recorder.micAuthorized {
            requestMicPermission()
        }
        refreshUI()
    }

    /// 开关系统/应用声音录制（下一次录制生效）
    @objc func toggleSystemAudio(_ sender: Any? = nil) {
        guard !overlay.isActive, !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            refreshUI()
            return
        }
        if let sw = sender as? NSSwitch {
            recorder.systemAudioWanted = (sw.state == .on)
        } else {
            recorder.systemAudioWanted.toggle()
        }
        refreshUI()
    }

    /// 实时调整麦克风混音音量（0.0...1.0，录制中也可调整）
    @objc func micVolumeChanged(_ sender: NSSlider) {
        recorder.micVolume = Float(sender.doubleValue)
        panelController?.refreshVolumeLabels()
    }

    /// 实时调整系统声音混音音量（0.0...1.0，录制中也可调整）
    @objc func systemAudioVolumeChanged(_ sender: NSSlider) {
        recorder.systemAudioVolume = Float(sender.doubleValue)
        panelController?.refreshVolumeLabels()
    }

    /// 开关鼠标指针与点击轨迹（下一次录制生效）
    @objc func toggleCursor(_ sender: Any? = nil) {
        guard !overlay.isActive, !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            refreshUI()
            return
        }
        if let sw = sender as? NSSwitch {
            recorder.showCursor = (sw.state == .on)
        } else {
            recorder.showCursor.toggle()
        }
        refreshUI()
    }

    /// 控制面板「申请屏幕录制权限」：macOS 不会因为取不到帧就自动弹窗，
    /// 必须显式调用 CGRequestScreenCaptureAccess；若仍未授权则直达系统设置对应页。
    @objc func requestScreenPermission() {
        guard !overlay.isActive else { NSSound.beep(); return }
        lastResult = "⏳ 正在申请屏幕录制权限…"
        refreshUI()
        NSApp.activate(ignoringOtherApps: true)
        recorder.requestScreenAccess()
        if !recorder.screenAuthorized,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            self.lastResult = self.recorder.screenAuthorized
                ? "✅ 已获得屏幕录制权限，请完全退出并重启本应用后生效"
                : "⚠️ 若列表中已有旧条目，请先点「-」移除再重新勾选，随后完全退出并重启"
            self.refreshUI()
        }
    }

    /// 控制面板「申请麦克风权限」：用户主动点击时发起，此时应用在前台，
    /// 系统弹窗才会真正显示（启动时自动请求会被菜单栏应用身份吞掉）。
    @objc func requestMicPermission() {
        guard !overlay.isActive else { NSSound.beep(); return }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            lastResult = "⚠️ 请在 系统设置 → 隐私与安全性 → 麦克风 中允许本应用"
        } else {
            NSApp.activate(ignoringOtherApps: true)
            recorder.requestMicAccess()
        }
        refreshUI()
    }

    /// 菜单栏「语音自检」：在 App 自身进程内跑一次端到端语音验证。
    /// 必须在这里跑而非命令行——TCC 按责任进程判定授权，CLI 直启读到的状态不可信。
    @objc func runVoiceCheck() {
        guard !overlay.isActive, !appPicker.isActive,
              !recorder.isRecording, !recorder.isStarting, !recorder.isStopping else {
            NSSound.beep()
            return
        }
        lastResult = "⏳ 语音自检中（3.5 秒，请对着麦克风说话）…"
        refreshUI()

        var lines: [String] = []
        let result = VoiceCheck.run { lines.append($0) }
        lastResult = (result.ok ? "✅ " : "❌ ") + result.summary
        if result.ok { NSSound.beep() } else { NSSound.beep() }
        for line in lines { NSLog("[语音自检] %@", line) }
        refreshUI()
    }

    @objc func openFolder() {
        guard !overlay.isActive else { NSSound.beep(); return }
        NSWorkspace.shared.open(OutputStore.folder(for: .video))
    }

    @objc func openFolderSettings() {
        guard !overlay.isActive else { NSSound.beep(); return }
        folderSettings.show()
    }

    @objc func openScreenshotFolder() {
        guard !overlay.isActive else { NSSound.beep(); return }
        NSWorkspace.shared.open(OutputStore.folder(for: .screenshot))
    }

    @objc func openVideoFolder() {
        guard !overlay.isActive else { NSSound.beep(); return }
        NSWorkspace.shared.open(OutputStore.folder(for: .video))
    }

    @objc func openAudioFolder() {
        guard !overlay.isActive else { NSSound.beep(); return }
        NSWorkspace.shared.open(OutputStore.folder(for: .audio))
    }

    @objc func showPanel() {
        guard !overlay.isActive else { NSSound.beep(); return }
        panelController?.show()
    }

    @objc func minimizePanel() {
        guard !overlay.isActive else { NSSound.beep(); return }
        panelController?.minimize()
        refreshUI()
    }

    @objc func togglePanelMode() {
        guard !overlay.isActive else { NSSound.beep(); return }
        panelController?.toggleDisplayMode()
        if panelController?.isWindowVisible != true {
            panelController?.show()
        }
        refreshUI()
    }

    @objc func toggleToolbarHideFromCapture() {
        guard !overlay.isActive else { NSSound.beep(); return }
        panelController?.toggleToolbarHideFromCapture()
        refreshUI()
    }

    /// 菜单栏「退出」。注意不能把菜单项 action 直接绑到 NSApplication.terminate(_:)：
    /// 菜单项 target 是本对象，若目标不响应该选择器，点击将静默无效（曾导致无法退出）。
    @objc func quitApp() {
        overlay.cancel()          // 收起选区覆盖层，停掉焦点自愈定时器
        appPicker.cancel()        // 收起应用选择面板
        NSApp.terminate(nil)      // 走 applicationShouldTerminate（录制中先安全落盘）
    }

    // MARK: - 退出前安全落盘

    func handleTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        overlay.cancel()
        appPicker.cancel()
        guard recorder.isRecording || recorder.isStopping else { return .terminateNow }
        recorder.onFinishOnce = { _, _ in
            app.reply(toApplicationShouldTerminate: true)
        }
        recorder.stop()
        // 兜底：8 秒后无论如何放行
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - UI 刷新

    func refreshUI() {
        panelController?.refresh()
        prompter.syncRecordingState(
            isRecording: recorder.isRecording,
            startedAt: recorder.startedAt,
            isStarting: recorder.isStarting,
            isStopping: recorder.isStopping
        )
        rebuildStatusMenu()
        updateStatusTitle()
        restartTickerIfNeeded()
    }

    private func restartTickerIfNeeded() {
        if recorder.isRecording, ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.updateStatusTitle()
            }
        } else if !recorder.isRecording, ticker != nil {
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        statusItem = item
    }

    private func rebuildStatusMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()

        func addItem(_ title: String, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }

        if recorder.isRecording {
            addItem("⏹ 停止录制    ⇧⌘R", #selector(stopRecording))
        } else {
            addItem("▶ 全屏录制    ⇧⌘R", #selector(toggleRecordFullscreen))
        }
        addItem("▭ 区域录制…    ⇧⌘A", #selector(toggleRecordRegion))
        addItem("🪟 应用录制…    ⇧⌘W", #selector(toggleRecordApp))
        let audioOnlyItem = NSMenuItem(title: "🎙 只录音    ⇧⌘U", action: #selector(toggleRecordAudioOnly), keyEquivalent: "")
        audioOnlyItem.target = self
        audioOnlyItem.isEnabled = !recorder.isRecording && !recorder.isStarting && !recorder.isStopping
        menu.addItem(audioOnlyItem)
        menu.addItem(.separator())
        addItem("📷 截图    ⇧⌘S", #selector(takeScreenshot))
        addItem("🖼 区域截图…    ⇧⌘X", #selector(takeRegionScreenshot))
        menu.addItem(.separator())
        let mic = NSMenuItem(title: "🎙 录制麦克风    ⇧⌘M", action: #selector(toggleMic(_:)), keyEquivalent: "")
        mic.target = self
        mic.state = recorder.micWanted ? .on : .off
        menu.addItem(mic)
        let sysAudio = NSMenuItem(title: "🔊 录制系统声音", action: #selector(toggleSystemAudio(_:)), keyEquivalent: "")
        sysAudio.target = self
        sysAudio.state = recorder.systemAudioWanted ? .on : .off
        menu.addItem(sysAudio)

        let devMenuItem = NSMenuItem(title: "🎧 录音设备", action: nil, keyEquivalent: "")
        let devSubmenu = NSMenu(title: "录音设备")
        let devices = recorder.availableAudioInputDevices()
        let defaultName = devices.first(where: { $0.isDefault })?.name ?? ""
        let defaultTitle = defaultName.isEmpty ? "系统默认（未检测到设备）" : "系统默认（\(defaultName)）"
        let defaultItem = NSMenuItem(title: defaultTitle, action: #selector(selectMicDevice(_:)), keyEquivalent: "")
        defaultItem.target = self
        defaultItem.representedObject = ""
        defaultItem.state = recorder.selectedMicDeviceID.isEmpty ? .on : .off
        defaultItem.isEnabled = !recorder.isRecording && !recorder.isStarting && !recorder.isStopping
        devSubmenu.addItem(defaultItem)
        if !devices.isEmpty {
            devSubmenu.addItem(.separator())
            for d in devices {
                let title = d.isDefault ? "\(d.name)（系统默认）" : d.name
                let mi = NSMenuItem(title: title, action: #selector(selectMicDevice(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = d.id
                mi.state = (recorder.selectedMicDeviceID == d.id) ? .on : .off
                mi.isEnabled = !recorder.isRecording && !recorder.isStarting && !recorder.isStopping
                devSubmenu.addItem(mi)
            }
        }
        devMenuItem.submenu = devSubmenu
        menu.addItem(devMenuItem)
        let cursor = NSMenuItem(title: "🖱 录制鼠标轨迹", action: #selector(toggleCursor(_:)), keyEquivalent: "")
        cursor.target = self
        cursor.state = recorder.showCursor ? .on : .off
        menu.addItem(cursor)
        if panelController?.isWindowVisible == true {
            addItem("➖ 最小化控制面板    ⌘M", #selector(minimizePanel))
        } else {
            let showTitle = (panelController?.displayMode == .toolbar) ? "▬ 显示工具栏" : "🪟 显示控制面板"
            addItem(showTitle, #selector(showPanel))
        }
        let toggleTitle = (panelController?.displayMode == .toolbar) ? "🪟 切换为完整面板" : "▬ 切换为精简工具栏"
        addItem(toggleTitle, #selector(togglePanelMode))
        let hideTbItem = NSMenuItem(title: "🙈 录屏隐藏工具栏", action: #selector(toggleToolbarHideFromCapture), keyEquivalent: "")
        hideTbItem.target = self
        hideTbItem.state = (panelController?.hideToolbarFromCapture ?? true) ? .on : .off
        menu.addItem(hideTbItem)
        let prompterItem = NSMenuItem(title: "📝 提示稿    ⇧⌘P", action: #selector(togglePrompter), keyEquivalent: "")
        prompterItem.target = self
        prompterItem.state = prompter.isVisible ? .on : .off
        menu.addItem(prompterItem)

        let folderMenuItem = NSMenuItem(title: "📂 保存文件夹", action: nil, keyEquivalent: "")
        let folderSubmenu = NSMenu(title: "保存文件夹")
        let cfgItem = NSMenuItem(title: "⚙️ 保存文件夹设置…", action: #selector(openFolderSettings), keyEquivalent: "")
        cfgItem.target = self
        folderSubmenu.addItem(cfgItem)
        folderSubmenu.addItem(.separator())
        let shotDirItem = NSMenuItem(title: "📷 打开截图文件夹", action: #selector(openScreenshotFolder), keyEquivalent: "")
        shotDirItem.target = self
        folderSubmenu.addItem(shotDirItem)
        let vidDirItem = NSMenuItem(title: "🎬 打开视频文件夹", action: #selector(openVideoFolder), keyEquivalent: "")
        vidDirItem.target = self
        folderSubmenu.addItem(vidDirItem)
        let audDirItem = NSMenuItem(title: "🎙 打开音频文件夹", action: #selector(openAudioFolder), keyEquivalent: "")
        audDirItem.target = self
        folderSubmenu.addItem(audDirItem)
        folderMenuItem.submenu = folderSubmenu
        menu.addItem(folderMenuItem)
        menu.addItem(.separator())
        addItem("🧪 语音自检（录 3.5 秒验证声音）", #selector(runVoiceCheck))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出录屏工具    ⌘Q", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
    }

    private func updateStatusTitle() {
        guard let button = statusItem?.button else { return }
        if recorder.isRecording, let started = recorder.startedAt {
            button.title = "● REC \(elapsedText(since: started))"
            button.contentTintColor = .systemRed
        } else if recorder.isStarting {
            button.title = "… 启动中"
            button.contentTintColor = .secondaryLabelColor
        } else if recorder.isStopping {
            button.title = "… 保存中"
            button.contentTintColor = .secondaryLabelColor
        } else {
            button.title = "◎ REC"
            button.contentTintColor = nil
        }
        panelController?.refreshTimer()
        prompter.refreshTimer(
            startedAt: recorder.startedAt,
            isRecording: recorder.isRecording,
            isStarting: recorder.isStarting,
            isStopping: recorder.isStopping
        )
    }
}
