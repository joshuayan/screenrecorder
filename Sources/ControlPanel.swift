import AVFoundation
import Cocoa

/// 自定义控制窗口：在 `.accessory` 菜单栏应用形态下，macOS WindowServer 会忽略
/// 标准的 Dock 最小化操作；通过覆写 miniaturize / performMiniaturize 将窗口优雅
/// 收起到菜单栏，保证黄色最小化按钮与 `⌘M` 始终可用。
private final class ControlWindow: NSWindow {
    var onMinimize: (() -> Void)?

    override func miniaturize(_ sender: Any?) {
        orderOut(sender)
        onMinimize?()
    }

    override func performMiniaturize(_ sender: Any?) {
        miniaturize(sender)
    }
}

/// 悬浮控制面板：支持「完整面板」与「单行工具栏」两种显示模式，可最小化到菜单栏。
final class ControlPanelController: NSObject, NSWindowDelegate {

    enum DisplayMode: String {
        case panel
        case toolbar
    }

    private static let displayModeKey = "ScreenRecorder.displayMode"
    private static let panelContentSize = NSSize(width: 436, height: 658)
    private static let toolbarHeight: CGFloat = 50

    private weak var coordinator: AppCoordinator?
    private let window: ControlWindow
    private(set) var displayMode: DisplayMode = .panel
    var onVisibilityChange: (() -> Void)?

    var isWindowVisible: Bool { window.isVisible }
    var windowForTesting: NSWindow { window }
    var micSwitchStateForTesting: NSControl.StateValue { micSwitch.state }
    var toolbarMicSwitchStateForTesting: NSControl.StateValue { toolbarMicSwitch.state }
    var systemAudioSwitchStateForTesting: NSControl.StateValue { systemAudioSwitch.state }
    var toolbarSystemAudioSwitchStateForTesting: NSControl.StateValue { toolbarSysSwitch.state }
    var micDevicePopupTitlesForTesting: [String] { micDevicePopup.itemTitles }
    var selectedMicDeviceIDForTesting: String {
        (micDevicePopup.selectedItem?.representedObject as? String) ?? ""
    }

    private var hasPositionedOnce = false
    private let panelContentView = NSView(frame: NSRect(origin: .zero, size: panelContentSize))
    private let toolbarContentView = NSVisualEffectView()
    private let toolbarStack = NSStackView()

    // MARK: - 完整面板控件
    private let statusLabel = NSTextField(labelWithString: "就绪")
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let resultLabel = NSTextField(wrappingLabelWithString: "")
    private let micHint = NSTextField(labelWithString: "")

    private let recordFullButton = NSButton(title: "▶ 全屏录制", target: nil, action: nil)
    private let recordRegionButton = NSButton(title: "▭ 区域录制…", target: nil, action: nil)
    private let recordAppButton = NSButton(title: "🪟 应用录制…", target: nil, action: nil)
    private let recordAudioButton = NSButton(title: "🎙 只录音", target: nil, action: nil)
    private let stopButton = NSButton(title: "⏹ 停止录制", target: nil, action: nil)
    private let shotFullButton = NSButton(title: "📷 全屏截图", target: nil, action: nil)
    private let shotRegionButton = NSButton(title: "🖼 区域截图…", target: nil, action: nil)
    private let micSwitch = NSSwitch()
    private let micSwitchIcon = NSImageView()
    private let micSwitchLabel = NSTextField(labelWithString: "麦克风")
    private let systemAudioSwitch = NSSwitch()
    private let systemAudioSwitchIcon = NSImageView()
    private let systemAudioSwitchLabel = NSTextField(labelWithString: "系统声音")
    private let micVolSlider = NSSlider(value: 1.0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let micVolLabel = NSTextField(labelWithString: "100%")
    private let sysVolSlider = NSSlider(value: 0.85, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let sysVolLabel = NSTextField(labelWithString: "85%")
    private let mixStatusLabel = NSTextField(labelWithString: "")
    private let micDeviceLabel = NSTextField(labelWithString: "录音设备")
    private let micDevicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let refreshDevicesButton = NSButton(title: "", target: nil, action: nil)
    private let cursorSwitch = NSSwitch()
    private let cursorSwitchIcon = NSImageView()
    private let cursorSwitchLabel = NSTextField(labelWithString: "鼠标轨迹")
    private let micPermButton = NSButton(title: "🎙 申请麦克风权限", target: nil, action: nil)
    private let screenPermButton = NSButton(title: "🎬 申请屏幕录制权限", target: nil, action: nil)
    private let permission = NSTextField(wrappingLabelWithString: "")
    private let prompterButton = NSButton(title: "📝 提示稿", target: nil, action: nil)
    private let switchToolbarButton = NSButton(title: "▬ 工具栏", target: nil, action: nil)
    private let folderSettingsButton = NSButton(title: "📁 目录设置", target: nil, action: nil)
    private let openShotFolderButton = NSButton(title: "📷 截图", target: nil, action: nil)
    private let openVideoFolderButton = NSButton(title: "🎬 视频", target: nil, action: nil)
    private let openAudioFolderButton = NSButton(title: "🎙 音频", target: nil, action: nil)
    private let quitButton = NSButton(title: "⏻ 退出", target: nil, action: nil)

    // MARK: - 单行工具栏控件
    private let toolbarTimerLabel = NSTextField(labelWithString: "00:00")
    private let toolbarScreenPermButton = NSButton(title: "去授权", target: nil, action: nil)
    private let toolbarFullButton = NSButton(title: "全屏", target: nil, action: nil)
    private let toolbarRegionButton = NSButton(title: "区域", target: nil, action: nil)
    private let toolbarAppButton = NSButton(title: "应用", target: nil, action: nil)
    private let toolbarAudioButton = NSButton(title: "录音", target: nil, action: nil)
    private let toolbarStopButton = NSButton(title: "停止", target: nil, action: nil)
    private let toolbarTargetLabel = NSTextField(labelWithString: "")
    private let toolbarShotButton = NSButton(title: "截图", target: nil, action: nil)
    private let toolbarMicGroup = NSStackView()
    private let toolbarMicIcon = NSImageView()
    private let toolbarMicLabel = NSTextField(labelWithString: "麦")
    private let toolbarMicSwitch = NSSwitch()
    private let toolbarSysGroup = NSStackView()
    private let toolbarSysIcon = NSImageView()
    private let toolbarSysLabel = NSTextField(labelWithString: "系统声")
    private let toolbarSysSwitch = NSSwitch()
    private let toolbarCursorButton = NSButton(title: "录鼠标", target: nil, action: nil)
    private let toolbarPrompterButton = NSButton(title: "提示稿", target: nil, action: nil)
    private let toolbarExpandButton = NSButton(title: "面板", target: nil, action: nil)
    private let toolbarQuitButton = NSButton(title: "退出", target: nil, action: nil)

    init(coordinator: AppCoordinator, restoreSavedMode: Bool = true) {
        self.coordinator = coordinator
        window = ControlWindow(
            contentRect: NSRect(origin: .zero, size: Self.panelContentSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        window.delegate = self
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.onMinimize = { [weak self] in
            self?.onVisibilityChange?()
        }

        buildPanelUI()
        buildToolbarUI()

        let initialMode: DisplayMode
        if restoreSavedMode,
           let saved = UserDefaults.standard.string(forKey: Self.displayModeKey),
           let parsed = DisplayMode(rawValue: saved) {
            initialMode = parsed
        } else {
            initialMode = .panel
        }
        applyDisplayMode(initialMode, preservePosition: false)
    }

    // MARK: - 公共控制

    func show() {
        if !hasPositionedOnce {
            positionInitially()
            hasPositionedOnce = true
        }
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        onVisibilityChange?()
    }

    func minimize() {
        window.performMiniaturize(nil)
    }

    func hideForTesting() {
        window.orderOut(nil)
    }

    func setDisplayMode(_ mode: DisplayMode, persist: Bool = true) {
        if persist {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.displayModeKey)
        }
        applyDisplayMode(mode, preservePosition: true)
        onVisibilityChange?()
    }

    func toggleDisplayMode() {
        let next: DisplayMode = (displayMode == .panel) ? .toolbar : .panel
        setDisplayMode(next, persist: true)
    }

    @objc private func toggleDisplayModeClicked() {
        toggleDisplayMode()
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChange?()
        }
    }

    // MARK: - 布局切换

    private func applyDisplayMode(_ mode: DisplayMode, preservePosition: Bool) {
        let oldFrame = window.frame
        let oldMidX = oldFrame.midX
        let oldMaxY = oldFrame.maxY

        displayMode = mode
        let targetContentSize: NSSize

        switch mode {
        case .panel:
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.title = "录屏工具 ScreenRecorder"
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
            window.contentView = panelContentView
            targetContentSize = Self.panelContentSize
        case .toolbar:
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.title = ""
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.contentView = toolbarContentView
            syncToolbarLayoutState()
            toolbarContentView.layoutSubtreeIfNeeded()
            let fitWidth = ceil(toolbarStack.fittingSize.width) + 78
            targetContentSize = NSSize(width: max(560, fitWidth), height: Self.toolbarHeight)
        }

        // 变更 styleMask 后必须重新应用这些窗口属性
        window.level = .floating
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true

        var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
        if preservePosition && hasPositionedOnce {
            newFrame.origin.x = oldMidX - newFrame.width / 2
            newFrame.origin.y = oldMaxY - newFrame.height
            newFrame = clampToScreen(newFrame)
        }
        window.setFrame(newFrame, display: true, animate: false)
    }

    private func resizeToolbarToFitIfNeeded() {
        guard displayMode == .toolbar else { return }
        toolbarContentView.layoutSubtreeIfNeeded()
        let desiredWidth = max(560, ceil(toolbarStack.fittingSize.width) + 78)
        let targetContentSize = NSSize(width: desiredWidth, height: Self.toolbarHeight)
        var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
        guard abs(newFrame.width - window.frame.width) > 4 else { return }
        newFrame.origin.x = window.frame.midX - newFrame.width / 2
        newFrame.origin.y = window.frame.maxY - newFrame.height
        newFrame = clampToScreen(newFrame)
        window.setFrame(newFrame, display: true, animate: false)
    }

    private func positionInitially() {
        let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin: NSPoint
        switch displayMode {
        case .panel:
            origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        case .toolbar:
            origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 24)
        }
        window.setFrameOrigin(origin)
    }

    private func clampToScreen(_ frame: NSRect) -> NSRect {
        let screen = ScreenGeometry.screenContaining(frame)
        let visible = screen.visibleFrame
        var clamped = frame
        if clamped.maxX > visible.maxX { clamped.origin.x = visible.maxX - clamped.width }
        if clamped.minX < visible.minX { clamped.origin.x = visible.minX }
        if clamped.maxY > visible.maxY { clamped.origin.y = visible.maxY - clamped.height }
        if clamped.minY < visible.minY { clamped.origin.y = visible.minY }
        return clamped
    }

    // MARK: - UI 构建（完整面板）

    private func configure(_ button: NSButton, action: Selector, target: AnyObject? = nil) {
        button.target = target ?? coordinator
        button.action = action
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 13, weight: .medium)
    }

    private func buildPanelUI() {
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 44, weight: .bold)
        timerLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        statusLabel.alignment = .center

        configure(recordFullButton, action: #selector(AppCoordinator.toggleRecordFullscreen))
        configure(recordRegionButton, action: #selector(AppCoordinator.toggleRecordRegion))
        configure(recordAppButton, action: #selector(AppCoordinator.toggleRecordApp))
        configure(recordAudioButton, action: #selector(AppCoordinator.toggleRecordAudioOnly))
        configure(stopButton, action: #selector(AppCoordinator.stopRecording))
        stopButton.hasDestructiveAction = true
        configure(shotFullButton, action: #selector(AppCoordinator.takeScreenshot))
        configure(shotRegionButton, action: #selector(AppCoordinator.takeRegionScreenshot))
        configure(prompterButton, action: #selector(AppCoordinator.togglePrompter))
        prompterButton.toolTip = "打开/关闭提示稿窗口 ⇧⌘P"
        configure(switchToolbarButton, action: #selector(toggleDisplayModeClicked), target: self)
        switchToolbarButton.toolTip = "切换为单行悬浮工具栏"
        configure(folderSettingsButton, action: #selector(AppCoordinator.openFolderSettings))
        folderSettingsButton.toolTip = "分别设置截图、视频与音频的保存文件夹"
        configure(openShotFolderButton, action: #selector(AppCoordinator.openScreenshotFolder))
        openShotFolderButton.toolTip = "打开截图保存文件夹"
        configure(openVideoFolderButton, action: #selector(AppCoordinator.openVideoFolder))
        openVideoFolderButton.toolTip = "打开视频保存文件夹"
        configure(openAudioFolderButton, action: #selector(AppCoordinator.openAudioFolder))
        openAudioFolderButton.toolTip = "打开音频保存文件夹"
        configure(quitButton, action: #selector(AppCoordinator.quitApp))
        micSwitch.target = coordinator
        micSwitch.action = #selector(AppCoordinator.toggleMic(_:))
        micSwitch.controlSize = .small
        micSwitchIcon.image = symbolImage("mic.fill")
        micSwitchIcon.contentTintColor = .secondaryLabelColor
        micSwitchLabel.font = .systemFont(ofSize: 13, weight: .medium)

        systemAudioSwitch.target = coordinator
        systemAudioSwitch.action = #selector(AppCoordinator.toggleSystemAudio(_:))
        systemAudioSwitch.controlSize = .small
        systemAudioSwitchIcon.image = symbolImage("speaker.wave.2.fill")
        systemAudioSwitchIcon.contentTintColor = .secondaryLabelColor
        systemAudioSwitchLabel.font = .systemFont(ofSize: 13, weight: .medium)

        micVolSlider.target = coordinator
        micVolSlider.action = #selector(AppCoordinator.micVolumeChanged(_:))
        micVolSlider.controlSize = .small
        micVolSlider.isContinuous = true
        micVolSlider.translatesAutoresizingMaskIntoConstraints = false
        micVolSlider.widthAnchor.constraint(equalToConstant: 96).isActive = true

        micVolLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        micVolLabel.textColor = .secondaryLabelColor
        micVolLabel.alignment = .right
        micVolLabel.translatesAutoresizingMaskIntoConstraints = false
        micVolLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        sysVolSlider.target = coordinator
        sysVolSlider.action = #selector(AppCoordinator.systemAudioVolumeChanged(_:))
        sysVolSlider.controlSize = .small
        sysVolSlider.isContinuous = true
        sysVolSlider.translatesAutoresizingMaskIntoConstraints = false
        sysVolSlider.widthAnchor.constraint(equalToConstant: 96).isActive = true

        sysVolLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        sysVolLabel.textColor = .secondaryLabelColor
        sysVolLabel.alignment = .right
        sysVolLabel.translatesAutoresizingMaskIntoConstraints = false
        sysVolLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true

        mixStatusLabel.font = .systemFont(ofSize: 11)
        mixStatusLabel.textColor = .secondaryLabelColor

        micDeviceLabel.font = .systemFont(ofSize: 12, weight: .medium)
        micDeviceLabel.textColor = .secondaryLabelColor
        micDevicePopup.controlSize = .small
        micDevicePopup.font = .systemFont(ofSize: 12)
        micDevicePopup.target = coordinator
        micDevicePopup.action = #selector(AppCoordinator.selectMicDevice(_:))
        micDevicePopup.translatesAutoresizingMaskIntoConstraints = false
        micDevicePopup.widthAnchor.constraint(equalToConstant: 248).isActive = true

        refreshDevicesButton.image = symbolImage("arrow.clockwise")
        refreshDevicesButton.bezelStyle = .rounded
        refreshDevicesButton.controlSize = .small
        refreshDevicesButton.target = coordinator
        refreshDevicesButton.action = #selector(AppCoordinator.refreshAudioDevices)
        refreshDevicesButton.toolTip = "刷新录音设备列表"

        cursorSwitch.target = coordinator
        cursorSwitch.action = #selector(AppCoordinator.toggleCursor(_:))
        cursorSwitch.controlSize = .small
        cursorSwitchIcon.image = symbolImage("cursorarrow.click.2")
        cursorSwitchIcon.contentTintColor = .secondaryLabelColor
        cursorSwitchLabel.font = .systemFont(ofSize: 13, weight: .medium)

        let micRow = NSStackView(views: [micSwitchIcon, micSwitchLabel, micSwitch])
        micRow.orientation = .horizontal
        micRow.spacing = 6
        micRow.alignment = .centerY

        let sysRow = NSStackView(views: [systemAudioSwitchIcon, systemAudioSwitchLabel, systemAudioSwitch])
        sysRow.orientation = .horizontal
        sysRow.spacing = 6
        sysRow.alignment = .centerY

        let audioSwitchesRow = NSStackView(views: [micRow, sysRow])
        audioSwitchesRow.orientation = .horizontal
        audioSwitchesRow.spacing = 24
        audioSwitchesRow.alignment = .centerY

        let micVolGroup = NSStackView(views: [micVolSlider, micVolLabel])
        micVolGroup.orientation = .horizontal
        micVolGroup.spacing = 4
        micVolGroup.alignment = .centerY

        let sysVolGroup = NSStackView(views: [sysVolSlider, sysVolLabel])
        sysVolGroup.orientation = .horizontal
        sysVolGroup.spacing = 4
        sysVolGroup.alignment = .centerY

        let volumesRow = NSStackView(views: [micVolGroup, sysVolGroup])
        volumesRow.orientation = .horizontal
        volumesRow.spacing = 18
        volumesRow.alignment = .centerY

        let deviceRow = NSStackView(views: [micDeviceLabel, micDevicePopup, refreshDevicesButton])
        deviceRow.orientation = .horizontal
        deviceRow.spacing = 8
        deviceRow.alignment = .centerY

        let cursorRow = NSStackView(views: [cursorSwitchIcon, cursorSwitchLabel, cursorSwitch])
        cursorRow.orientation = .horizontal
        cursorRow.spacing = 6
        cursorRow.alignment = .centerY

        let cursorMixRow = NSStackView(views: [cursorRow, mixStatusLabel])
        cursorMixRow.orientation = .horizontal
        cursorMixRow.spacing = 16
        cursorMixRow.alignment = .centerY
        configure(micPermButton, action: #selector(AppCoordinator.requestMicPermission))
        configure(screenPermButton, action: #selector(AppCoordinator.requestScreenPermission))

        micHint.font = .systemFont(ofSize: 11)
        micHint.textColor = .secondaryLabelColor
        micHint.lineBreakMode = .byTruncatingMiddle

        resultLabel.font = .systemFont(ofSize: 11)
        resultLabel.textColor = .secondaryLabelColor
        resultLabel.alignment = .center
        resultLabel.lineBreakMode = .byTruncatingMiddle
        resultLabel.maximumNumberOfLines = 2

        let hotkeys = NSTextField(wrappingLabelWithString:
            "快捷键：⇧⌘R 全屏 · ⇧⌘A 区域 · ⇧⌘W 应用 · ⇧⌘U 只录音 · ⇧⌘P 提示稿 · ⇧⌘S 截图 · ⇧⌘X 区域截图 · ⇧⌘M 麦克风 · ⌘M 最小化 · ⌘Q 退出")
        hotkeys.font = .systemFont(ofSize: 11)
        hotkeys.textColor = .secondaryLabelColor
        hotkeys.alignment = .center

        permission.font = .systemFont(ofSize: 11)
        permission.textColor = .systemOrange
        permission.alignment = .center
        permission.maximumNumberOfLines = 3

        func row(_ views: [NSView]) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            stack.spacing = 10
            stack.alignment = .centerY
            stack.distribution = .fillEqually
            return stack
        }

        let column = NSStackView(views: [
            screenPermButton,
            statusLabel,
            timerLabel,
            row([recordFullButton, recordRegionButton]),
            row([recordAppButton, recordAudioButton]),
            stopButton,
            row([shotFullButton, shotRegionButton]),
            audioSwitchesRow,
            volumesRow,
            deviceRow,
            cursorMixRow,
            micHint,
            micPermButton,
            row([folderSettingsButton, openShotFolderButton, openVideoFolderButton, openAudioFolderButton]),
            row([prompterButton, switchToolbarButton, quitButton]),
            hotkeys,
            permission,
            resultLabel
        ])
        column.orientation = .vertical
        column.spacing = 10
        column.alignment = .centerX
        column.translatesAutoresizingMaskIntoConstraints = false

        panelContentView.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: panelContentView.topAnchor, constant: 20),
            column.leadingAnchor.constraint(equalTo: panelContentView.leadingAnchor, constant: 20),
            column.trailingAnchor.constraint(equalTo: panelContentView.trailingAnchor, constant: -20),
            column.bottomAnchor.constraint(lessThanOrEqualTo: panelContentView.bottomAnchor, constant: -16)
        ])
    }

    // MARK: - UI 构建（单行工具栏）

    private func symbolImage(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private func styleToolbarButton(_ button: NSButton,
                                    title: String,
                                    symbol: String,
                                    tint: NSColor = .secondaryLabelColor,
                                    textColor: NSColor = .labelColor) {
        button.image = symbolImage(symbol)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.contentTintColor = tint
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                .foregroundColor: textColor
            ]
        )
    }

    private func configureToolbarButton(_ button: NSButton,
                                        action: Selector,
                                        target: AnyObject? = nil,
                                        toolTip: String) {
        button.target = target ?? coordinator
        button.action = action
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.font = .systemFont(ofSize: 12.5, weight: .medium)
        button.toolTip = toolTip
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 1),
            box.heightAnchor.constraint(equalToConstant: 18)
        ])
        return box
    }

    private func buildToolbarUI() {
        toolbarContentView.material = .windowBackground
        toolbarContentView.blendingMode = .behindWindow
        toolbarContentView.state = .active

        toolbarTimerLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        toolbarTimerLabel.textColor = .secondaryLabelColor
        toolbarTimerLabel.alignment = .center
        toolbarTimerLabel.setContentHuggingPriority(.required, for: .horizontal)
        toolbarTimerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureToolbarButton(toolbarScreenPermButton,
                               action: #selector(AppCoordinator.requestScreenPermission),
                               toolTip: "申请屏幕录制权限")
        styleToolbarButton(toolbarScreenPermButton,
                           title: "去授权",
                           symbol: "lock.shield",
                           tint: .systemOrange,
                           textColor: .systemOrange)

        configureToolbarButton(toolbarFullButton,
                               action: #selector(AppCoordinator.toggleRecordFullscreen),
                               toolTip: "全屏录制 ⇧⌘R")
        styleToolbarButton(toolbarFullButton, title: "全屏", symbol: "display")

        configureToolbarButton(toolbarRegionButton,
                               action: #selector(AppCoordinator.toggleRecordRegion),
                               toolTip: "区域录制 ⇧⌘A")
        styleToolbarButton(toolbarRegionButton, title: "区域", symbol: "rectangle.dashed")

        configureToolbarButton(toolbarAppButton,
                               action: #selector(AppCoordinator.toggleRecordApp),
                               toolTip: "应用/窗口录制 ⇧⌘W")
        styleToolbarButton(toolbarAppButton, title: "应用", symbol: "macwindow")

        configureToolbarButton(toolbarAudioButton,
                               action: #selector(AppCoordinator.toggleRecordAudioOnly),
                               toolTip: "只录音（不录画面） ⇧⌘U")
        styleToolbarButton(toolbarAudioButton, title: "录音", symbol: "waveform")

        configureToolbarButton(toolbarStopButton,
                               action: #selector(AppCoordinator.stopRecording),
                               toolTip: "停止录制 ⇧⌘R")
        toolbarStopButton.bezelColor = .systemRed
        styleToolbarButton(toolbarStopButton,
                           title: "停止",
                           symbol: "stop.fill",
                           tint: .white,
                           textColor: .white)

        toolbarTargetLabel.font = .systemFont(ofSize: 12)
        toolbarTargetLabel.textColor = .secondaryLabelColor
        toolbarTargetLabel.lineBreakMode = .byTruncatingTail
        toolbarTargetLabel.translatesAutoresizingMaskIntoConstraints = false
        toolbarTargetLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true

        configureToolbarButton(toolbarShotButton,
                               action: #selector(AppCoordinator.takeScreenshot),
                               toolTip: "截图 ⇧⌘S")
        styleToolbarButton(toolbarShotButton, title: "截图", symbol: "camera")

        toolbarMicIcon.image = symbolImage("mic.fill")
        toolbarMicIcon.contentTintColor = .secondaryLabelColor
        toolbarMicIcon.setContentHuggingPriority(.required, for: .horizontal)

        toolbarMicLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        toolbarMicLabel.textColor = .labelColor
        toolbarMicLabel.setContentHuggingPriority(.required, for: .horizontal)
        toolbarMicLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        toolbarMicSwitch.target = coordinator
        toolbarMicSwitch.action = #selector(AppCoordinator.toggleMic(_:))
        toolbarMicSwitch.controlSize = .mini
        toolbarMicSwitch.setContentHuggingPriority(.required, for: .horizontal)
        toolbarMicSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)

        toolbarMicGroup.addArrangedSubview(toolbarMicIcon)
        toolbarMicGroup.addArrangedSubview(toolbarMicLabel)
        toolbarMicGroup.addArrangedSubview(toolbarMicSwitch)
        toolbarMicGroup.orientation = .horizontal
        toolbarMicGroup.spacing = 4
        toolbarMicGroup.alignment = .centerY
        toolbarMicGroup.toolTip = "开/关麦克风录音 ⇧⌘M"

        toolbarSysIcon.image = symbolImage("speaker.wave.2.fill")
        toolbarSysIcon.contentTintColor = .secondaryLabelColor
        toolbarSysIcon.setContentHuggingPriority(.required, for: .horizontal)

        toolbarSysLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        toolbarSysLabel.textColor = .labelColor
        toolbarSysLabel.setContentHuggingPriority(.required, for: .horizontal)
        toolbarSysLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        toolbarSysSwitch.target = coordinator
        toolbarSysSwitch.action = #selector(AppCoordinator.toggleSystemAudio(_:))
        toolbarSysSwitch.controlSize = .mini
        toolbarSysSwitch.setContentHuggingPriority(.required, for: .horizontal)
        toolbarSysSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)

        toolbarSysGroup.addArrangedSubview(toolbarSysIcon)
        toolbarSysGroup.addArrangedSubview(toolbarSysLabel)
        toolbarSysGroup.addArrangedSubview(toolbarSysSwitch)
        toolbarSysGroup.orientation = .horizontal
        toolbarSysGroup.spacing = 4
        toolbarSysGroup.alignment = .centerY
        toolbarSysGroup.toolTip = "开/关系统声音（与应用声混音）"

        configureToolbarButton(toolbarCursorButton,
                               action: #selector(AppCoordinator.toggleCursor(_:)),
                               toolTip: "开/关鼠标轨迹录制")
        styleToolbarButton(toolbarCursorButton, title: "录鼠标", symbol: "cursorarrow.click.2")

        configureToolbarButton(toolbarPrompterButton,
                               action: #selector(AppCoordinator.togglePrompter),
                               toolTip: "打开/关闭提示稿 ⇧⌘P")
        styleToolbarButton(toolbarPrompterButton, title: "提示稿", symbol: "doc.text")

        configureToolbarButton(toolbarExpandButton,
                               action: #selector(toggleDisplayModeClicked),
                               target: self,
                               toolTip: "展开完整面板")
        styleToolbarButton(toolbarExpandButton, title: "面板", symbol: "rectangle.expand.vertical")

        configureToolbarButton(toolbarQuitButton,
                               action: #selector(AppCoordinator.quitApp),
                               toolTip: "退出应用 ⌘Q")
        styleToolbarButton(toolbarQuitButton, title: "退出", symbol: "power")

        let items: [NSView] = [
            toolbarTimerLabel,
            toolbarScreenPermButton,
            makeSeparator(),
            toolbarFullButton,
            toolbarRegionButton,
            toolbarAppButton,
            toolbarAudioButton,
            toolbarStopButton,
            toolbarTargetLabel,
            toolbarShotButton,
            toolbarMicGroup,
            toolbarSysGroup,
            toolbarCursorButton,
            toolbarPrompterButton,
            makeSeparator(),
            toolbarExpandButton,
            toolbarQuitButton
        ]
        for view in items {
            toolbarStack.addArrangedSubview(view)
        }
        toolbarStack.orientation = .horizontal
        toolbarStack.spacing = 8
        toolbarStack.alignment = .centerY
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false

        toolbarContentView.addSubview(toolbarStack)
        NSLayoutConstraint.activate([
            toolbarStack.leadingAnchor.constraint(equalTo: toolbarContentView.leadingAnchor, constant: 62),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbarContentView.trailingAnchor, constant: -14),
            toolbarStack.centerYAnchor.constraint(equalTo: toolbarContentView.centerYAnchor)
        ])
    }

    // MARK: - 状态刷新

    func refresh() {
        guard let coordinator else { return }
        let recorder = coordinator.recorder

        if recorder.isRecording {
            switch recorder.recordingTarget {
            case .window(let w):
                statusLabel.stringValue = "● 录制窗口：\(w.displayAppName)"
                toolbarTargetLabel.stringValue = w.displayAppName
            case .application(let a):
                statusLabel.stringValue = "● 录制应用：\(a.displayAppName)"
                toolbarTargetLabel.stringValue = a.displayAppName
            case .region:
                statusLabel.stringValue = "● 区域录制中"
                toolbarTargetLabel.stringValue = "区域"
            case .audioOnly(let devName):
                statusLabel.stringValue = devName.isEmpty ? "● 仅录音中（系统声）" : "● 仅录音：\(devName)"
                toolbarTargetLabel.stringValue = "录音"
            case .display, .none:
                statusLabel.stringValue = "● 全屏录制中"
                toolbarTargetLabel.stringValue = "全屏"
            }
            statusLabel.textColor = .systemRed
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = true
            shotFullButton.title = "📷 截取当前画面 ⇧⌘S"
            toolbarShotButton.toolTip = "截取当前录制画面 ⇧⌘S"
        } else if recorder.isStarting {
            statusLabel.stringValue = "⏳ 正在启动录制…"
            statusLabel.textColor = .secondaryLabelColor
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
            toolbarTargetLabel.stringValue = "启动中…"
            toolbarShotButton.toolTip = "截图 ⇧⌘S"
        } else if recorder.isStopping {
            statusLabel.stringValue = "⏳ 正在保存…"
            statusLabel.textColor = .secondaryLabelColor
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
            toolbarTargetLabel.stringValue = "保存中…"
            toolbarShotButton.toolTip = "截图 ⇧⌘S"
        } else {
            statusLabel.stringValue = "◎ 就绪"
            statusLabel.textColor = nil
            recordFullButton.isEnabled = true
            recordRegionButton.isEnabled = true
            recordAppButton.isEnabled = true
            recordAudioButton.isEnabled = true
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
            toolbarTargetLabel.stringValue = ""
            toolbarShotButton.toolTip = "截图 ⇧⌘S"
        }

        let busy = recorder.isRecording || recorder.isStarting || recorder.isStopping
        micSwitch.state = recorder.micWanted ? .on : .off
        micSwitch.isEnabled = !busy && recorder.micExists
        toolbarMicSwitch.state = recorder.micWanted ? .on : .off
        toolbarMicSwitch.isEnabled = !busy && recorder.micExists

        systemAudioSwitch.state = recorder.systemAudioWanted ? .on : .off
        systemAudioSwitch.isEnabled = !busy
        toolbarSysSwitch.state = recorder.systemAudioWanted ? .on : .off
        toolbarSysSwitch.isEnabled = !busy

        // 混音音量滑块录制中也可实时调整
        micVolSlider.doubleValue = Double(recorder.micVolume)
        micVolSlider.isEnabled = recorder.micWanted && recorder.micExists
        sysVolSlider.doubleValue = Double(recorder.systemAudioVolume)
        sysVolSlider.isEnabled = recorder.systemAudioWanted
        refreshVolumeLabels()

        refreshMicDevicePopup(disabled: busy)
        mixStatusLabel.stringValue = "当前：\(recorder.plannedAudioSummary)"

        if recorder.systemAudioWanted {
            systemAudioSwitchIcon.image = symbolImage("speaker.wave.2.fill")
            systemAudioSwitchIcon.contentTintColor = .controlAccentColor
            toolbarSysIcon.image = symbolImage("speaker.wave.2.fill")
            toolbarSysIcon.contentTintColor = .controlAccentColor
            toolbarSysLabel.textColor = .labelColor
            let tip = "系统声音已开启（混音音量 \(Int(round(recorder.systemAudioVolume * 100)))%）"
            toolbarSysGroup.toolTip = tip
            toolbarSysSwitch.toolTip = tip
        } else {
            systemAudioSwitchIcon.image = symbolImage("speaker.slash")
            systemAudioSwitchIcon.contentTintColor = .secondaryLabelColor
            toolbarSysIcon.image = symbolImage("speaker.slash")
            toolbarSysIcon.contentTintColor = .secondaryLabelColor
            toolbarSysLabel.textColor = .secondaryLabelColor
            let tip = "系统声音已关闭"
            toolbarSysGroup.toolTip = tip
            toolbarSysSwitch.toolTip = tip
        }

        cursorSwitch.state = recorder.showCursor ? .on : .off
        cursorSwitch.isEnabled = !busy
        shotRegionButton.isEnabled = !busy

        if !recorder.micExists {
            micHint.stringValue = "⚠️ 未检测到麦克风输入设备，将只录画面"
            micSwitchIcon.image = symbolImage("mic.slash")
            micSwitchIcon.contentTintColor = .secondaryLabelColor
            toolbarMicIcon.image = symbolImage("mic.slash")
            toolbarMicIcon.contentTintColor = .secondaryLabelColor
            toolbarMicLabel.textColor = .secondaryLabelColor
            toolbarMicGroup.toolTip = "未检测到麦克风"
            toolbarMicSwitch.toolTip = "未检测到麦克风"
        } else if !recorder.micAuthorized {
            let denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
            micHint.stringValue = denied
                ? "⚠️ 麦克风已被拒绝：请到 系统设置 → 隐私与安全性 → 麦克风 手动开启"
                : "⚠️ 麦克风未授权：打开开关或点击下方按钮申请权限"
            micSwitchIcon.image = symbolImage(recorder.micWanted ? "mic.fill" : "mic.slash")
            micSwitchIcon.contentTintColor = recorder.micWanted ? .systemOrange : .secondaryLabelColor
            toolbarMicIcon.image = symbolImage(recorder.micWanted ? "mic.fill" : "mic.slash")
            toolbarMicIcon.contentTintColor = recorder.micWanted ? .systemOrange : .secondaryLabelColor
            toolbarMicLabel.textColor = .secondaryLabelColor
            let tip = denied
                ? "麦克风已被拒绝（打开开关跳转系统设置）"
                : "麦克风未授权（打开开关申请权限 ⇧⌘M）"
            toolbarMicGroup.toolTip = tip
            toolbarMicSwitch.toolTip = tip
        } else if recorder.micWanted {
            let name = recorder.activeMicDeviceName
            micHint.stringValue = "🎙 已开启录音：\(name)"
            micSwitchIcon.image = symbolImage("mic.fill")
            micSwitchIcon.contentTintColor = .controlAccentColor
            toolbarMicIcon.image = symbolImage("mic.fill")
            toolbarMicIcon.contentTintColor = .controlAccentColor
            toolbarMicLabel.textColor = .labelColor
            let tip = "录音已开启：\(name)（⇧⌘M）"
            toolbarMicGroup.toolTip = tip
            toolbarMicSwitch.toolTip = tip
        } else {
            micHint.stringValue = "当前仅录制画面（打开上方开关可同步录音）"
            micSwitchIcon.image = symbolImage("mic.slash")
            micSwitchIcon.contentTintColor = .secondaryLabelColor
            toolbarMicIcon.image = symbolImage("mic.slash")
            toolbarMicIcon.contentTintColor = .secondaryLabelColor
            toolbarMicLabel.textColor = .secondaryLabelColor
            let tip = "录音已关闭（⇧⌘M）"
            toolbarMicGroup.toolTip = tip
            toolbarMicSwitch.toolTip = tip
        }
        if recorder.showCursor {
            styleToolbarButton(toolbarCursorButton,
                               title: "录鼠标",
                               symbol: "cursorarrow.click.2",
                               tint: .controlAccentColor,
                               textColor: .labelColor)
            toolbarCursorButton.toolTip = "录制鼠标轨迹：已开启（点击隐藏）"
        } else {
            styleToolbarButton(toolbarCursorButton,
                               title: "隐鼠标",
                               symbol: "cursorarrow",
                               tint: .secondaryLabelColor,
                               textColor: .secondaryLabelColor)
            toolbarCursorButton.toolTip = "已隐藏鼠标轨迹（点击开启）"
        }
        toolbarCursorButton.isEnabled = !busy

        if coordinator.prompter.isVisible {
            styleToolbarButton(toolbarPrompterButton,
                               title: "提示稿",
                               symbol: "doc.text",
                               tint: .controlAccentColor,
                               textColor: .labelColor)
        } else {
            styleToolbarButton(toolbarPrompterButton,
                               title: "提示稿",
                               symbol: "doc.text",
                               tint: .secondaryLabelColor,
                               textColor: .secondaryLabelColor)
        }

        micPermButton.isHidden = recorder.micAuthorized || !recorder.micExists
        micPermButton.isEnabled = !busy

        let screenOK = recorder.screenAuthorized
        screenPermButton.isHidden = screenOK
        screenPermButton.isEnabled = !busy
        toolbarScreenPermButton.isHidden = screenOK
        toolbarScreenPermButton.isEnabled = !busy
        if screenOK {
            permission.stringValue = ""
        } else if busy {
            permission.stringValue = "⏳ 正在申请屏幕录制权限…"
        } else {
            permission.stringValue = "⚠️ 未获得「屏幕录制」权限。点击上方按钮打开系统设置；若更新过应用且列表中已有旧条目，请先点「-」移除再重新添加勾选，最后退出并重启本应用。"
        }

        resultLabel.stringValue = coordinator.lastResult
        syncToolbarLayoutState()
        refreshTimer()
        resizeToolbarToFitIfNeeded()
    }

    func refreshVolumeLabels() {
        guard let recorder = coordinator?.recorder else { return }
        micVolLabel.stringValue = "\(Int(round(recorder.micVolume * 100)))%"
        sysVolLabel.stringValue = "\(Int(round(recorder.systemAudioVolume * 100)))%"
    }

    private func refreshMicDevicePopup(disabled: Bool) {
        guard let recorder = coordinator?.recorder else { return }
        let devices = recorder.availableAudioInputDevices()
        let selectedID = recorder.selectedMicDeviceID
        micDevicePopup.removeAllItems()

        let defaultName = devices.first(where: { $0.isDefault })?.name ?? ""
        let defaultTitle = defaultName.isEmpty ? "系统默认（未检测到设备）" : "系统默认（\(defaultName)）"
        micDevicePopup.addItem(withTitle: defaultTitle)
        micDevicePopup.lastItem?.representedObject = ""

        if !devices.isEmpty {
            micDevicePopup.menu?.addItem(.separator())
            for d in devices {
                let title = d.isDefault ? "\(d.name)（系统默认）" : d.name
                micDevicePopup.addItem(withTitle: title)
                micDevicePopup.lastItem?.representedObject = d.id
            }
        }

        var selectedIndex = 0
        if !selectedID.isEmpty {
            for (idx, item) in micDevicePopup.itemArray.enumerated() {
                if let obj = item.representedObject as? String, obj == selectedID {
                    selectedIndex = idx
                    break
                }
            }
        }
        micDevicePopup.selectItem(at: selectedIndex)
        micDevicePopup.isEnabled = !disabled && !devices.isEmpty
        refreshDevicesButton.isEnabled = !disabled
    }

    private func syncToolbarLayoutState() {
        guard let recorder = coordinator?.recorder else { return }
        let recording = recorder.isRecording
        let busy = recorder.isRecording || recorder.isStarting || recorder.isStopping

        toolbarFullButton.isHidden = recording
        toolbarRegionButton.isHidden = recording
        toolbarAppButton.isHidden = recording
        toolbarAudioButton.isHidden = recording
        toolbarStopButton.isHidden = !recording
        toolbarTargetLabel.isHidden = !busy

        toolbarFullButton.isEnabled = !busy
        toolbarRegionButton.isEnabled = !busy
        toolbarAppButton.isEnabled = !busy
        toolbarAudioButton.isEnabled = !busy
        toolbarStopButton.isEnabled = recording
        toolbarScreenPermButton.isHidden = recorder.screenAuthorized
        toolbarScreenPermButton.isEnabled = !busy
    }

    func refreshTimer() {
        guard let recorder = coordinator?.recorder else { return }
        if let started = recorder.startedAt {
            let text = elapsedText(since: started)
            timerLabel.stringValue = text
            toolbarTimerLabel.stringValue = "● \(text)"
            toolbarTimerLabel.textColor = .systemRed
        } else if recorder.isStarting {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = "启动中…"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        } else if recorder.isStopping {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = "保存中…"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        } else {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = "00:00"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        }
    }
}
