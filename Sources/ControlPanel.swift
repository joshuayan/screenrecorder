import AVFoundation
import Cocoa
import QuartzCore

/// 自定义控制窗口：在 `.accessory` 菜单栏应用形态下，macOS WindowServer 会忽略
/// 标准的 Dock 最小化操作；通过覆写 miniaturize / performMiniaturize 将窗口优雅
/// 收起到菜单栏，保证黄色最小化按钮与 `⌘M` 始终可用。
private final class ControlWindow: NSWindow {
    var onMinimize: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func miniaturize(_ sender: Any?) {
        orderOut(sender)
        onMinimize?()
    }

    override func performMiniaturize(_ sender: Any?) {
        miniaturize(sender)
    }
}

private final class ToolbarTrackingView: NSVisualEffectView {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?
    var onMouseDown: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseEntered?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseExited?()
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
}

/// 悬浮控制面板：支持「完整面板」与「精简悬浮工具栏（横排/竖排、贴边吸附、靠边自动缩小、录屏隐藏）」，可最小化到菜单栏。
final class ControlPanelController: NSObject, NSWindowDelegate {

    enum DisplayMode: String {
        case panel
        case toolbar
    }

    enum ToolbarOrientation: String {
        case horizontal
        case vertical
    }

    enum ToolbarDockEdge: String {
        case none
        case left
        case right
        case top
    }

    private static let displayModeKey = "ScreenRecorder.displayMode"
    private static let toolbarOrientationKey = "ScreenRecorder.toolbarOrientation"
    private static let toolbarDockEdgeKey = "ScreenRecorder.toolbarDockEdge"
    private static let toolbarAutoHideKey = "ScreenRecorder.toolbarAutoHide"
    private static let hideToolbarFromCaptureKey = "ScreenRecorder.hideToolbarFromCapture"

    private static let panelContentSize = NSSize(width: 436, height: 658)
    private static let toolbarHorizontalHeight: CGFloat = 46
    private static let toolbarVerticalWidth: CGFloat = 48
    private static let collapsedThickness: CGFloat = 24
    private static let collapsedLength: CGFloat = 96

    private weak var coordinator: AppCoordinator?
    private var window: ControlWindow
    private(set) var displayMode: DisplayMode = .panel
    private(set) var toolbarOrientation: ToolbarOrientation = .horizontal
    private(set) var toolbarDockEdge: ToolbarDockEdge = .none
    private(set) var isToolbarCollapsed = false
    var onVisibilityChange: (() -> Void)?

    var autoHideDockedToolbar: Bool = {
        if UserDefaults.standard.object(forKey: toolbarAutoHideKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: toolbarAutoHideKey)
    }() {
        didSet {
            UserDefaults.standard.set(autoHideDockedToolbar, forKey: Self.toolbarAutoHideKey)
            if !autoHideDockedToolbar && isToolbarCollapsed {
                setToolbarCollapsed(false, animated: true)
            }
            if !autoHideDockedToolbar {
                collapseTimer?.invalidate()
                collapseTimer = nil
            }
        }
    }

    var hideToolbarFromCapture: Bool = {
        if UserDefaults.standard.object(forKey: hideToolbarFromCaptureKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: hideToolbarFromCaptureKey)
    }() {
        didSet {
            UserDefaults.standard.set(hideToolbarFromCapture, forKey: Self.hideToolbarFromCaptureKey)
            applyWindowSharingType()
        }
    }

    var isWindowVisible: Bool { window.isVisible }
    var windowForTesting: NSWindow { window }
    var micSwitchStateForTesting: NSControl.StateValue { micSwitch.state }
    var toolbarMicSwitchStateForTesting: NSControl.StateValue {
        coordinator?.recorder.micWanted == true ? .on : .off
    }
    var systemAudioSwitchStateForTesting: NSControl.StateValue { systemAudioSwitch.state }
    var toolbarSystemAudioSwitchStateForTesting: NSControl.StateValue {
        coordinator?.recorder.systemAudioWanted == true ? .on : .off
    }
    var toolbarOrientationForTesting: ToolbarOrientation { toolbarOrientation }
    var toolbarDockEdgeForTesting: ToolbarDockEdge { toolbarDockEdge }
    var isToolbarCollapsedForTesting: Bool { isToolbarCollapsed }
    var windowSharingTypeForTesting: NSWindow.SharingType { window.sharingType }
    var micDevicePopupTitlesForTesting: [String] { micDevicePopup.itemTitles }
    var selectedMicDeviceIDForTesting: String {
        (micDevicePopup.selectedItem?.representedObject as? String) ?? ""
    }

    private var hasPositionedOnce = false
    private var isMenuOpen = false
    private var isProgrammaticFrameUpdate = false
    private var programmaticMoveSeq: UInt64 = 0
    private var collapseTimer: Timer?
    private var moveDebounceTimer: Timer?
    private var lastExpandedFrame: NSRect = .zero

    private let panelContentView = NSView(frame: NSRect(origin: .zero, size: panelContentSize))
    private let toolbarContentView = ToolbarTrackingView()
    private let toolbarStack = NSStackView()
    private var stackLeadingConstraint: NSLayoutConstraint?
    private var stackTrailingConstraint: NSLayoutConstraint?
    private var stackTopConstraint: NSLayoutConstraint?
    private var stackBottomConstraint: NSLayoutConstraint?
    private var stackCenterXConstraint: NSLayoutConstraint?
    private var stackCenterYConstraint: NSLayoutConstraint?

    private let collapsedPillView = NSView()
    private let collapsedStack = NSStackView()
    private let collapsedIconView = NSImageView()
    private let collapsedTitleLabel = NSTextField(labelWithString: "录屏")
    private let collapsedChevronView = NSImageView()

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

    // MARK: - 精简工具栏控件
    private let toolbarTimerLabel = NSTextField(labelWithString: "00:00")
    private let toolbarScreenPermButton = NSButton(title: "授权", target: nil, action: nil)
    private let toolbarRecordMenuButton = NSButton(title: "录屏", target: nil, action: nil)
    private let toolbarAudioButton = NSButton(title: "录音", target: nil, action: nil)
    private let toolbarStopButton = NSButton(title: "停止", target: nil, action: nil)
    private let toolbarShotButton = NSButton(title: "截图", target: nil, action: nil)
    private let toolbarPrompterButton = NSButton(title: "提示稿", target: nil, action: nil)
    private let toolbarSettingsButton = NSButton(title: "设置", target: nil, action: nil)
    private let toolbarExpandButton = NSButton(title: "面板", target: nil, action: nil)

    private var toolbarDivider1: NSBox?
    private var toolbarDivider2: NSBox?
    private var toolbarButtonConstraints: [NSLayoutConstraint] = []

    init(coordinator: AppCoordinator, restoreSavedMode: Bool = true) {
        self.coordinator = coordinator
        window = ControlWindow(
            contentRect: NSRect(origin: .zero, size: Self.panelContentSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()
        configureControlWindow(window)

        if restoreSavedMode {
            if let savedOri = UserDefaults.standard.string(forKey: Self.toolbarOrientationKey),
               let parsedOri = ToolbarOrientation(rawValue: savedOri) {
                toolbarOrientation = parsedOri
            }
            if let savedEdge = UserDefaults.standard.string(forKey: Self.toolbarDockEdgeKey),
               let parsedEdge = ToolbarDockEdge(rawValue: savedEdge) {
                toolbarDockEdge = parsedEdge
            }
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
        collapseTimer?.invalidate()
        collapseTimer = nil
        window.performMiniaturize(nil)
    }

    func hideForTesting() {
        collapseTimer?.invalidate()
        collapseTimer = nil
        moveDebounceTimer?.invalidate()
        moveDebounceTimer = nil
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

    func setToolbarOrientation(_ orientation: ToolbarOrientation, persist: Bool = true) {
        toolbarOrientation = orientation
        if persist {
            UserDefaults.standard.set(orientation.rawValue, forKey: Self.toolbarOrientationKey)
        }
        if isToolbarCollapsed {
            isToolbarCollapsed = false
            collapsedPillView.isHidden = true
            restoreToolbarStackIfNeeded()
        }
        if displayMode == .toolbar {
            applyToolbarOrientationStyles()
            updateToolbarFrame(preserveAnchor: true, animated: false)
        }
        onVisibilityChange?()
    }

    func dockToolbar(to edge: ToolbarDockEdge, persist: Bool = true) {
        toolbarDockEdge = edge
        if persist {
            UserDefaults.standard.set(edge.rawValue, forKey: Self.toolbarDockEdgeKey)
        }
        collapseTimer?.invalidate()
        collapseTimer = nil
        if isToolbarCollapsed {
            isToolbarCollapsed = false
            collapsedPillView.isHidden = true
            restoreToolbarStackIfNeeded()
        }

        switch edge {
        case .left, .right:
            toolbarOrientation = .vertical
            if persist {
                UserDefaults.standard.set(toolbarOrientation.rawValue, forKey: Self.toolbarOrientationKey)
            }
        case .top:
            toolbarOrientation = .horizontal
            if persist {
                UserDefaults.standard.set(toolbarOrientation.rawValue, forKey: Self.toolbarOrientationKey)
            }
        case .none:
            break
        }

        if displayMode == .toolbar {
            applyToolbarOrientationStyles()
            updateToolbarFrame(preserveAnchor: true, animated: false)
        }
        onVisibilityChange?()
    }

    func setToolbarCollapsed(_ collapsed: Bool, animated: Bool = false) {
        guard displayMode == .toolbar else { return }
        if collapsed && toolbarDockEdge == .none { return }
        guard isToolbarCollapsed != collapsed else { return }

        collapseTimer?.invalidate()
        collapseTimer = nil

        let targetFrame: NSRect
        if collapsed {
            lastExpandedFrame = window.frame
            removeToolbarStackForCollapse()
            isToolbarCollapsed = true
            collapsedPillView.isHidden = false
            updateCollapsedBarAppearance()
            targetFrame = computeToolbarFrame(forCollapsed: true, reference: lastExpandedFrame)
        } else {
            let reference = lastExpandedFrame.isEmpty ? window.frame : lastExpandedFrame
            isToolbarCollapsed = false
            collapsedPillView.isHidden = true
            restoreToolbarStackIfNeeded()
            targetFrame = computeToolbarFrame(forCollapsed: false, reference: reference)
            lastExpandedFrame = targetFrame
        }

        setWindowFrameProgrammatically(targetFrame, animated: animated)
    }

    private func removeToolbarStackForCollapse() {
        NSLayoutConstraint.deactivate([
            stackLeadingConstraint, stackTrailingConstraint,
            stackTopConstraint, stackBottomConstraint,
            stackCenterXConstraint, stackCenterYConstraint
        ].compactMap { $0 })
        toolbarStack.isHidden = true
        toolbarStack.removeFromSuperview()
    }

    private func restoreToolbarStackIfNeeded() {
        if toolbarStack.superview == nil {
            toolbarContentView.addSubview(toolbarStack, positioned: .below, relativeTo: collapsedPillView)
        }
        toolbarStack.isHidden = false
        applyToolbarOrientationStyles()
    }

    func toggleToolbarHideFromCapture() {
        hideToolbarFromCapture.toggle()
        onVisibilityChange?()
    }

    private func configureControlWindow(_ w: ControlWindow) {
        w.delegate = self
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.standardWindowButton(.zoomButton)?.isHidden = true
        w.onMinimize = { [weak self] in
            self?.onVisibilityChange?()
        }
    }

    private func applyWindowSharingType() {
        let desired: NSWindow.SharingType = (displayMode == .toolbar && hideToolbarFromCapture)
            ? .none
            : .readOnly
        if desired == .readOnly && window.sharingType == .none {
            // macOS 27+ 中 NSWindow.sharingType 从 .none 切回 .readOnly 在同一实例上会被忽略，需重建窗口实例
            let wasVisible = window.isVisible
            let oldFrame = window.frame
            let oldContent = window.contentView
            let oldStyle = window.styleMask
            let oldOpaque = window.isOpaque
            let oldBg = window.backgroundColor
            let oldShadow = window.hasShadow
            let oldTitle = window.title
            let oldTitleVis = window.titleVisibility
            let oldTitleTrans = window.titlebarAppearsTransparent

            window.delegate = nil
            window.orderOut(nil)
            window.contentView = nil

            let fresh = ControlWindow(
                contentRect: oldFrame,
                styleMask: oldStyle,
                backing: .buffered,
                defer: false
            )
            configureControlWindow(fresh)
            fresh.isOpaque = oldOpaque
            fresh.backgroundColor = oldBg
            fresh.hasShadow = oldShadow
            fresh.title = oldTitle
            fresh.titleVisibility = oldTitleVis
            fresh.titlebarAppearsTransparent = oldTitleTrans
            fresh.contentView = oldContent
            fresh.setFrame(oldFrame, display: false)
            window = fresh
            if wasVisible {
                window.orderFrontRegardless()
            }
            return
        }
        window.sharingType = desired
    }

    @objc private func toggleDisplayModeClicked() {
        toggleDisplayMode()
    }

    func windowWillClose(_ notification: Notification) {
        collapseTimer?.invalidate()
        collapseTimer = nil
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChange?()
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard displayMode == .toolbar,
              !isProgrammaticFrameUpdate,
              !isToolbarCollapsed,
              window.isVisible else { return }
        moveDebounceTimer?.invalidate()
        moveDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            self?.snapToolbarToNearestEdgeIfNeeded()
        }
    }

    // MARK: - 布局切换

    private func applyDisplayMode(_ mode: DisplayMode, preservePosition: Bool) {
        collapseTimer?.invalidate()
        collapseTimer = nil
        moveDebounceTimer?.invalidate()
        moveDebounceTimer = nil
        isToolbarCollapsed = false
        collapsedPillView.isHidden = true
        restoreToolbarStackIfNeeded()

        let oldFrame = window.frame
        let oldMidX = oldFrame.midX
        let oldMaxY = oldFrame.maxY

        displayMode = mode
        switch mode {
        case .panel:
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.minSize = Self.panelContentSize
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.hasShadow = true
            window.title = "录屏工具 ScreenRecorder"
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
            window.contentView = panelContentView
            window.level = .floating
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.isMovableByWindowBackground = true
            applyWindowSharingType()

            var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.panelContentSize))
            if preservePosition && hasPositionedOnce {
                newFrame.origin.x = oldMidX - newFrame.width / 2
                newFrame.origin.y = oldMaxY - newFrame.height
                newFrame = clampToScreen(newFrame)
            }
            setWindowFrameProgrammatically(newFrame, animated: false)

        case .toolbar:
            window.styleMask = [.borderless]
            window.minSize = NSSize(width: 8, height: 8)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.contentView = toolbarContentView
            window.level = .floating
            window.isMovableByWindowBackground = true
            applyWindowSharingType()
            syncToolbarLayoutState()
            applyToolbarOrientationStyles()
            updateToolbarFrame(preserveAnchor: preservePosition && hasPositionedOnce, animated: false)
        }
    }

    private func toolbarExpandedContentSize() -> NSSize {
        toolbarContentView.layoutSubtreeIfNeeded()
        if toolbarOrientation == .vertical {
            let fitH = ceil(toolbarStack.fittingSize.height) + 18
            return NSSize(width: Self.toolbarVerticalWidth, height: max(140, fitH))
        } else {
            let fitW = ceil(toolbarStack.fittingSize.width) + 22
            return NSSize(width: max(168, fitW), height: Self.toolbarHorizontalHeight)
        }
    }

    private func computeToolbarFrame(forCollapsed collapsed: Bool, reference: NSRect) -> NSRect {
        let screen = ScreenGeometry.screenContaining(reference)
        let visible = screen.visibleFrame
        let size: NSSize
        if collapsed {
            switch toolbarDockEdge {
            case .left, .right:
                size = NSSize(width: Self.collapsedThickness, height: Self.collapsedLength)
            case .top:
                size = NSSize(width: Self.collapsedLength, height: Self.collapsedThickness)
            case .none:
                size = toolbarExpandedContentSize()
            }
        } else {
            size = toolbarExpandedContentSize()
        }

        var origin = NSPoint(
            x: reference.midX - size.width / 2,
            y: reference.midY - size.height / 2
        )
        switch toolbarDockEdge {
        case .left:
            origin.x = visible.minX
        case .right:
            origin.x = visible.maxX - size.width
        case .top:
            origin.y = visible.maxY - size.height
        case .none:
            origin.y = reference.maxY - size.height
        }
        return clampToScreen(NSRect(origin: origin, size: size))
    }

    private func updateToolbarFrame(preserveAnchor: Bool, animated: Bool) {
        guard displayMode == .toolbar else { return }
        if isToolbarCollapsed {
            let target = computeToolbarFrame(forCollapsed: true, reference: lastExpandedFrame)
            setWindowFrameProgrammatically(target, animated: animated)
            return
        }
        let target: NSRect
        if preserveAnchor {
            target = computeToolbarFrame(forCollapsed: false, reference: window.frame)
        } else {
            let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let size = toolbarExpandedContentSize()
            let origin: NSPoint
            switch toolbarDockEdge {
            case .left:
                origin = NSPoint(x: visible.minX, y: visible.midY - size.height / 2)
            case .right:
                origin = NSPoint(x: visible.maxX - size.width, y: visible.midY - size.height / 2)
            case .top:
                origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height)
            case .none:
                origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 24)
            }
            target = clampToScreen(NSRect(origin: origin, size: size))
        }
        lastExpandedFrame = target
        setWindowFrameProgrammatically(target, animated: animated)
    }

    private func resizeToolbarToFitIfNeeded() {
        guard displayMode == .toolbar, !isToolbarCollapsed else { return }
        let desired = toolbarExpandedContentSize()
        guard abs(desired.width - window.frame.width) > 3 || abs(desired.height - window.frame.height) > 3 else {
            return
        }
        updateToolbarFrame(preserveAnchor: true, animated: false)
    }

    private func setWindowFrameProgrammatically(_ frame: NSRect, animated: Bool) {
        programmaticMoveSeq &+= 1
        let seq = programmaticMoveSeq
        isProgrammaticFrameUpdate = true

        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.window.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    guard let self, self.programmaticMoveSeq == seq else { return }
                    self.isProgrammaticFrameUpdate = false
                }
            })
        } else {
            window.setFrame(frame, display: true, animate: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, self.programmaticMoveSeq == seq else { return }
                self.isProgrammaticFrameUpdate = false
            }
        }
    }

    private func snapToolbarToNearestEdgeIfNeeded() {
        guard displayMode == .toolbar, !isToolbarCollapsed else { return }
        let frame = window.frame
        lastExpandedFrame = frame
        let visible = ScreenGeometry.screenContaining(frame).visibleFrame
        let snapThreshold: CGFloat = 28

        if frame.minX <= visible.minX + snapThreshold {
            dockToolbar(to: .left, persist: true)
        } else if frame.maxX >= visible.maxX - snapThreshold {
            dockToolbar(to: .right, persist: true)
        } else if frame.maxY >= visible.maxY - 24 {
            dockToolbar(to: .top, persist: true)
        } else if toolbarDockEdge != .none {
            let farFromLeft = toolbarDockEdge == .left && frame.minX > visible.minX + 48
            let farFromRight = toolbarDockEdge == .right && frame.maxX < visible.maxX - 48
            let farFromTop = toolbarDockEdge == .top && frame.maxY < visible.maxY - 48
            if farFromLeft || farFromRight || farFromTop {
                toolbarDockEdge = .none
                UserDefaults.standard.set(ToolbarDockEdge.none.rawValue, forKey: Self.toolbarDockEdgeKey)
                collapseTimer?.invalidate()
                collapseTimer = nil
                onVisibilityChange?()
            }
        }
    }

    private func scheduleAutoCollapseIfNeeded() {
        collapseTimer?.invalidate()
        collapseTimer = nil
        guard displayMode == .toolbar,
              toolbarDockEdge != .none,
              autoHideDockedToolbar,
              !isMenuOpen,
              !isToolbarCollapsed,
              window.isVisible else { return }
        collapseTimer = Timer.scheduledTimer(withTimeInterval: 0.85, repeats: false) { [weak self] _ in
            guard let self,
                  self.displayMode == .toolbar,
                  self.toolbarDockEdge != .none,
                  self.autoHideDockedToolbar,
                  !self.isMenuOpen,
                  !self.isToolbarCollapsed else { return }
            let expandedBounds = self.window.frame.insetBy(dx: -8, dy: -8)
            if !expandedBounds.contains(NSEvent.mouseLocation) {
                self.setToolbarCollapsed(true, animated: true)
            }
        }
    }

    private func positionInitially() {
        if displayMode == .toolbar {
            updateToolbarFrame(preserveAnchor: false, animated: false)
            return
        }
        let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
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

    private func makeSeparator(vertical: Bool = true) -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        if vertical {
            box.widthAnchor.constraint(equalToConstant: 1).isActive = true
            box.heightAnchor.constraint(equalToConstant: 18).isActive = true
        } else {
            box.widthAnchor.constraint(equalToConstant: 24).isActive = true
            box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        return box
    }

    private func configureSeparator(_ box: NSBox, vertical: Bool) {
        box.removeConstraints(box.constraints)
        if vertical {
            box.widthAnchor.constraint(equalToConstant: 1).isActive = true
            box.heightAnchor.constraint(equalToConstant: 18).isActive = true
        } else {
            box.widthAnchor.constraint(equalToConstant: 26).isActive = true
            box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
    }

    private func buildToolbarUI() {
        toolbarContentView.material = .windowBackground
        toolbarContentView.blendingMode = .behindWindow
        toolbarContentView.state = .active
        toolbarContentView.wantsLayer = true
        toolbarContentView.layer?.cornerRadius = 12
        toolbarContentView.layer?.masksToBounds = true
        toolbarContentView.layer?.borderWidth = 1
        toolbarContentView.layer?.borderColor = NSColor.separatorColor.cgColor

        toolbarContentView.onMouseEntered = { [weak self] in
            guard let self else { return }
            self.collapseTimer?.invalidate()
            self.collapseTimer = nil
            if self.isToolbarCollapsed {
                self.setToolbarCollapsed(false, animated: true)
            }
        }
        toolbarContentView.onMouseExited = { [weak self] in
            self?.scheduleAutoCollapseIfNeeded()
        }
        toolbarContentView.onMouseDown = { [weak self] in
            guard let self else { return }
            if self.isToolbarCollapsed {
                self.setToolbarCollapsed(false, animated: true)
            }
        }

        toolbarTimerLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        toolbarTimerLabel.textColor = .secondaryLabelColor
        toolbarTimerLabel.alignment = .center
        toolbarTimerLabel.setContentHuggingPriority(.required, for: .horizontal)
        toolbarTimerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureToolbarButton(toolbarScreenPermButton,
                               action: #selector(AppCoordinator.requestScreenPermission),
                               toolTip: "申请屏幕录制权限")
        configureToolbarButton(toolbarRecordMenuButton,
                               action: #selector(showRecordMenu(_:)),
                               target: self,
                               toolTip: "选择录屏方式（全屏/区域/应用）")
        configureToolbarButton(toolbarAudioButton,
                               action: #selector(AppCoordinator.toggleRecordAudioOnly),
                               toolTip: "只录音（不录画面） ⇧⌘U")
        configureToolbarButton(toolbarStopButton,
                               action: #selector(AppCoordinator.stopRecording),
                               toolTip: "停止录制 ⇧⌘R")
        toolbarStopButton.bezelColor = .systemRed
        configureToolbarButton(toolbarShotButton,
                               action: #selector(AppCoordinator.takeScreenshot),
                               toolTip: "截图 ⇧⌘S")
        configureToolbarButton(toolbarPrompterButton,
                               action: #selector(AppCoordinator.togglePrompter),
                               toolTip: "打开/关闭提示稿 ⇧⌘P")
        configureToolbarButton(toolbarSettingsButton,
                               action: #selector(showToolbarSettingsMenu(_:)),
                               target: self,
                               toolTip: "音频、鼠标、停靠与隐藏设置")
        configureToolbarButton(toolbarExpandButton,
                               action: #selector(toggleDisplayModeClicked),
                               target: self,
                               toolTip: "展开完整面板")

        let div1 = makeSeparator(vertical: true)
        let div2 = makeSeparator(vertical: true)
        toolbarDivider1 = div1
        toolbarDivider2 = div2

        let items: [NSView] = [
            toolbarTimerLabel,
            toolbarScreenPermButton,
            div1,
            toolbarRecordMenuButton,
            toolbarAudioButton,
            toolbarStopButton,
            toolbarShotButton,
            toolbarPrompterButton,
            toolbarSettingsButton,
            div2,
            toolbarExpandButton
        ]
        for view in items {
            toolbarStack.addArrangedSubview(view)
        }
        toolbarStack.orientation = .horizontal
        toolbarStack.spacing = 6
        toolbarStack.alignment = .centerY
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false

        toolbarContentView.addSubview(toolbarStack)

        // 贴边收起时的标识把手（图标 + 录屏文字/计时 + 展开箭头）
        collapsedPillView.wantsLayer = true
        collapsedPillView.translatesAutoresizingMaskIntoConstraints = false
        collapsedPillView.isHidden = true
        collapsedPillView.toolTip = "ScreenRecorder 录屏工具（悬停或点击展开）"

        collapsedIconView.imageScaling = .scaleProportionallyDown
        collapsedIconView.setContentHuggingPriority(.required, for: .horizontal)
        collapsedIconView.setContentHuggingPriority(.required, for: .vertical)

        collapsedTitleLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        collapsedTitleLabel.alignment = .center
        collapsedTitleLabel.maximumNumberOfLines = 2
        collapsedTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        collapsedTitleLabel.setContentHuggingPriority(.required, for: .vertical)

        collapsedChevronView.imageScaling = .scaleProportionallyDown
        collapsedChevronView.contentTintColor = .secondaryLabelColor
        collapsedChevronView.setContentHuggingPriority(.required, for: .horizontal)
        collapsedChevronView.setContentHuggingPriority(.required, for: .vertical)

        collapsedStack.orientation = .vertical
        collapsedStack.spacing = 3
        collapsedStack.alignment = .centerX
        collapsedStack.translatesAutoresizingMaskIntoConstraints = false
        collapsedStack.addArrangedSubview(collapsedIconView)
        collapsedStack.addArrangedSubview(collapsedTitleLabel)
        collapsedStack.addArrangedSubview(collapsedChevronView)

        collapsedPillView.addSubview(collapsedStack)
        toolbarContentView.addSubview(collapsedPillView)

        NSLayoutConstraint.activate([
            collapsedPillView.topAnchor.constraint(equalTo: toolbarContentView.topAnchor),
            collapsedPillView.bottomAnchor.constraint(equalTo: toolbarContentView.bottomAnchor),
            collapsedPillView.leadingAnchor.constraint(equalTo: toolbarContentView.leadingAnchor),
            collapsedPillView.trailingAnchor.constraint(equalTo: toolbarContentView.trailingAnchor),
            collapsedStack.centerXAnchor.constraint(equalTo: collapsedPillView.centerXAnchor),
            collapsedStack.centerYAnchor.constraint(equalTo: collapsedPillView.centerYAnchor)
        ])

        stackLeadingConstraint = toolbarStack.leadingAnchor.constraint(equalTo: toolbarContentView.leadingAnchor, constant: 10)
        stackTrailingConstraint = toolbarStack.trailingAnchor.constraint(equalTo: toolbarContentView.trailingAnchor, constant: -10)
        stackTopConstraint = toolbarStack.topAnchor.constraint(equalTo: toolbarContentView.topAnchor, constant: 8)
        stackBottomConstraint = toolbarStack.bottomAnchor.constraint(equalTo: toolbarContentView.bottomAnchor, constant: -8)
        stackCenterXConstraint = toolbarStack.centerXAnchor.constraint(equalTo: toolbarContentView.centerXAnchor)
        stackCenterYConstraint = toolbarStack.centerYAnchor.constraint(equalTo: toolbarContentView.centerYAnchor)

        applyToolbarOrientationStyles()
    }

    private func applyToolbarOrientationStyles() {
        let isVertical = (toolbarOrientation == .vertical)

        // 重新配置 stack 约束
        NSLayoutConstraint.deactivate([
            stackLeadingConstraint, stackTrailingConstraint,
            stackTopConstraint, stackBottomConstraint,
            stackCenterXConstraint, stackCenterYConstraint
        ].compactMap { $0 })

        toolbarStack.orientation = isVertical ? .vertical : .horizontal
        toolbarStack.spacing = isVertical ? 6 : 6
        toolbarStack.alignment = isVertical ? .centerX : .centerY

        if isVertical {
            NSLayoutConstraint.activate([
                stackTopConstraint!,
                stackBottomConstraint!,
                stackCenterXConstraint!
            ])
        } else {
            NSLayoutConstraint.activate([
                stackLeadingConstraint!,
                stackTrailingConstraint!,
                stackCenterYConstraint!
            ])
        }

        if let d1 = toolbarDivider1 { configureSeparator(d1, vertical: !isVertical) }
        if let d2 = toolbarDivider2 { configureSeparator(d2, vertical: !isVertical) }

        // 按钮尺寸约束
        NSLayoutConstraint.deactivate(toolbarButtonConstraints)
        toolbarButtonConstraints.removeAll()
        let compactButtons = [
            toolbarScreenPermButton,
            toolbarRecordMenuButton,
            toolbarAudioButton,
            toolbarStopButton,
            toolbarShotButton,
            toolbarPrompterButton,
            toolbarSettingsButton,
            toolbarExpandButton
        ]
        if isVertical {
            toolbarTimerLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            for btn in compactButtons {
                btn.imagePosition = .imageOnly
                btn.title = ""
                let w = btn.widthAnchor.constraint(equalToConstant: 34)
                let h = btn.heightAnchor.constraint(equalToConstant: 28)
                w.isActive = true
                h.isActive = true
                toolbarButtonConstraints.append(contentsOf: [w, h])
            }
        } else {
            toolbarTimerLabel.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
            for btn in compactButtons {
                btn.imagePosition = .imageLeading
                let h = btn.heightAnchor.constraint(equalToConstant: 28)
                h.isActive = true
                toolbarButtonConstraints.append(h)
            }
        }

        refreshToolbarButtonVisuals()
        updateCollapsedBarAppearance()
    }

    private func updateCollapsedBarAppearance() {
        let recording = coordinator?.recorder.isRecording ?? false
        let isTopEdge = (toolbarDockEdge == .top)

        collapsedStack.orientation = isTopEdge ? .horizontal : .vertical
        collapsedStack.alignment = isTopEdge ? .centerY : .centerX
        collapsedStack.spacing = isTopEdge ? 4 : 3

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let iconName = recording ? "record.circle.fill" : "video.fill"
        collapsedIconView.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "ScreenRecorder")?
            .withSymbolConfiguration(iconConfig)
        collapsedIconView.contentTintColor = recording ? .systemRed : .controlAccentColor

        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
        let chevronName: String
        switch toolbarDockEdge {
        case .left: chevronName = "chevron.right"
        case .right: chevronName = "chevron.left"
        case .top: chevronName = "chevron.down"
        case .none: chevronName = "chevron.right"
        }
        collapsedChevronView.image = NSImage(systemSymbolName: chevronName, accessibilityDescription: "展开")?
            .withSymbolConfiguration(chevronConfig)
        collapsedChevronView.contentTintColor = .secondaryLabelColor

        if recording {
            if let started = coordinator?.recorder.startedAt, isTopEdge {
                collapsedTitleLabel.stringValue = elapsedText(since: started)
            } else {
                collapsedTitleLabel.stringValue = isTopEdge ? "录制中" : "录\n中"
            }
            collapsedTitleLabel.textColor = .systemRed
        } else {
            collapsedTitleLabel.stringValue = isTopEdge ? "录屏" : "录\n屏"
            collapsedTitleLabel.textColor = .labelColor
        }
    }

    private func refreshToolbarButtonVisuals() {
        let isVertical = (toolbarOrientation == .vertical)
        let prompterVisible = coordinator?.prompter.isVisible ?? false
        let recording = coordinator?.recorder.isRecording ?? false

        func setCompact(_ btn: NSButton,
                        title: String,
                        symbol: String,
                        tint: NSColor = .secondaryLabelColor,
                        textColor: NSColor = .labelColor) {
            btn.image = symbolImage(symbol)
            btn.contentTintColor = tint
            if isVertical {
                btn.imagePosition = .imageOnly
                btn.title = ""
            } else {
                btn.imagePosition = .imageLeading
                btn.imageHugsTitle = true
                btn.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                        .foregroundColor: textColor
                    ]
                )
            }
        }

        setCompact(toolbarScreenPermButton,
                   title: "授权",
                   symbol: "lock.shield",
                   tint: .systemOrange,
                   textColor: .systemOrange)
        setCompact(toolbarRecordMenuButton, title: "录屏", symbol: "record.circle")
        setCompact(toolbarAudioButton, title: "录音", symbol: "waveform")
        setCompact(toolbarStopButton,
                   title: "停止",
                   symbol: "stop.fill",
                   tint: .white,
                   textColor: .white)
        setCompact(toolbarShotButton, title: "截图", symbol: "camera")
        setCompact(toolbarPrompterButton,
                   title: "提示稿",
                   symbol: "doc.text",
                   tint: prompterVisible ? .controlAccentColor : .secondaryLabelColor,
                   textColor: prompterVisible ? .labelColor : .secondaryLabelColor)
        setCompact(toolbarSettingsButton, title: "设置", symbol: "slider.horizontal.3")
        setCompact(toolbarExpandButton, title: "面板", symbol: "rectangle.expand.vertical")

        toolbarStopButton.toolTip = recording ? "停止录制 ⇧⌘R" : "停止"
        toolbarShotButton.toolTip = recording ? "截取当前录制画面 ⇧⌘S" : "截图 ⇧⌘S"
    }

    @objc private func showRecordMenu(_ sender: NSButton) {
        let menu = NSMenu()
        func addItem(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = coordinator
            menu.addItem(item)
        }
        addItem("🖥 全屏录制    ⇧⌘R", #selector(AppCoordinator.toggleRecordFullscreen))
        addItem("▭ 区域录制…    ⇧⌘A", #selector(AppCoordinator.toggleRecordRegion))
        addItem("🪟 应用录制…    ⇧⌘W", #selector(AppCoordinator.toggleRecordApp))

        popUpToolbarMenu(menu, from: sender)
    }

    @objc private func showToolbarSettingsMenu(_ sender: NSButton) {
        guard let coordinator else { return }
        let recorder = coordinator.recorder
        let busy = recorder.isRecording || recorder.isStarting || recorder.isStopping
        let menu = NSMenu()

        let micItem = NSMenuItem(title: "🎙 麦克风录音    ⇧⌘M", action: #selector(AppCoordinator.toggleMic(_:)), keyEquivalent: "")
        micItem.target = coordinator
        micItem.state = recorder.micWanted ? .on : .off
        micItem.isEnabled = !busy && recorder.micExists
        menu.addItem(micItem)

        let sysItem = NSMenuItem(title: "🔊 系统声音", action: #selector(AppCoordinator.toggleSystemAudio(_:)), keyEquivalent: "")
        sysItem.target = coordinator
        sysItem.state = recorder.systemAudioWanted ? .on : .off
        sysItem.isEnabled = !busy
        menu.addItem(sysItem)

        let cursorItem = NSMenuItem(title: "🖱 鼠标轨迹", action: #selector(AppCoordinator.toggleCursor(_:)), keyEquivalent: "")
        cursorItem.target = coordinator
        cursorItem.state = recorder.showCursor ? .on : .off
        cursorItem.isEnabled = !busy
        menu.addItem(cursorItem)

        menu.addItem(.separator())

        let oriItem = NSMenuItem(
            title: toolbarOrientation == .vertical ? "↔ 切换为横排" : "↕ 切换为竖排",
            action: #selector(toggleToolbarOrientationClicked),
            keyEquivalent: ""
        )
        oriItem.target = self
        menu.addItem(oriItem)

        let dockMenu = NSMenu(title: "停靠位置")
        for (title, edge, tag) in [
            ("停靠左侧（竖排）", ToolbarDockEdge.left, 1),
            ("停靠右侧（竖排）", ToolbarDockEdge.right, 2),
            ("停靠顶部（横排）", ToolbarDockEdge.top, 3),
            ("取消停靠", ToolbarDockEdge.none, 0)
        ] {
            let item = NSMenuItem(title: title, action: #selector(dockMenuClicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = (toolbarDockEdge == edge) ? .on : .off
            dockMenu.addItem(item)
        }
        let dockParent = NSMenuItem(title: "📌 停靠边缘", action: nil, keyEquivalent: "")
        dockParent.submenu = dockMenu
        menu.addItem(dockParent)

        let autoHideItem = NSMenuItem(title: "靠边自动缩小", action: #selector(toggleAutoHideClicked), keyEquivalent: "")
        autoHideItem.target = self
        autoHideItem.state = autoHideDockedToolbar ? .on : .off
        menu.addItem(autoHideItem)

        let hideCapItem = NSMenuItem(title: "录屏隐藏工具栏", action: #selector(toggleHideFromCaptureClicked), keyEquivalent: "")
        hideCapItem.target = self
        hideCapItem.state = hideToolbarFromCapture ? .on : .off
        menu.addItem(hideCapItem)

        menu.addItem(.separator())

        let folderItem = NSMenuItem(title: "📁 保存文件夹设置…", action: #selector(AppCoordinator.openFolderSettings), keyEquivalent: "")
        folderItem.target = coordinator
        menu.addItem(folderItem)

        let minItem = NSMenuItem(title: "➖ 最小化到菜单栏    ⌘M", action: #selector(AppCoordinator.minimizePanel), keyEquivalent: "")
        minItem.target = coordinator
        menu.addItem(minItem)

        let quitItem = NSMenuItem(title: "⏻ 退出应用    ⌘Q", action: #selector(AppCoordinator.quitApp), keyEquivalent: "")
        quitItem.target = coordinator
        menu.addItem(quitItem)

        popUpToolbarMenu(menu, from: sender)
    }

    private func popUpToolbarMenu(_ menu: NSMenu, from button: NSButton) {
        isMenuOpen = true
        collapseTimer?.invalidate()
        collapseTimer = nil
        let point = NSPoint(x: 0, y: button.bounds.height + 4)
        menu.popUp(positioning: nil, at: point, in: button)
        isMenuOpen = false
        scheduleAutoCollapseIfNeeded()
    }

    @objc private func toggleToolbarOrientationClicked() {
        let next: ToolbarOrientation = (toolbarOrientation == .vertical) ? .horizontal : .vertical
        setToolbarOrientation(next, persist: true)
    }

    @objc private func dockMenuClicked(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: dockToolbar(to: .left, persist: true)
        case 2: dockToolbar(to: .right, persist: true)
        case 3: dockToolbar(to: .top, persist: true)
        default: dockToolbar(to: .none, persist: true)
        }
    }

    @objc private func toggleAutoHideClicked() {
        autoHideDockedToolbar.toggle()
    }

    @objc private func toggleHideFromCaptureClicked() {
        toggleToolbarHideFromCapture()
    }

    // MARK: - 状态刷新

    func refresh() {
        guard let coordinator else { return }
        let recorder = coordinator.recorder

        if recorder.isRecording {
            switch recorder.recordingTarget {
            case .window(let w):
                statusLabel.stringValue = "● 录制窗口：\(w.displayAppName)"
            case .application(let a):
                statusLabel.stringValue = "● 录制应用：\(a.displayAppName)"
            case .region:
                statusLabel.stringValue = "● 区域录制中"
            case .audioOnly(let devName):
                statusLabel.stringValue = devName.isEmpty ? "● 仅录音中（系统声）" : "● 仅录音：\(devName)"
            case .display, .none:
                statusLabel.stringValue = "● 全屏录制中"
            }
            statusLabel.textColor = .systemRed
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = true
            shotFullButton.title = "📷 截取当前画面 ⇧⌘S"
        } else if recorder.isStarting {
            statusLabel.stringValue = "⏳ 正在启动录制…"
            statusLabel.textColor = .secondaryLabelColor
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
        } else if recorder.isStopping {
            statusLabel.stringValue = "⏳ 正在保存…"
            statusLabel.textColor = .secondaryLabelColor
            recordFullButton.isEnabled = false
            recordRegionButton.isEnabled = false
            recordAppButton.isEnabled = false
            recordAudioButton.isEnabled = false
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
        } else {
            statusLabel.stringValue = "◎ 就绪"
            statusLabel.textColor = nil
            recordFullButton.isEnabled = true
            recordRegionButton.isEnabled = true
            recordAppButton.isEnabled = true
            recordAudioButton.isEnabled = true
            stopButton.isEnabled = false
            shotFullButton.title = "📷 全屏截图"
        }

        let busy = recorder.isRecording || recorder.isStarting || recorder.isStopping
        micSwitch.state = recorder.micWanted ? .on : .off
        micSwitch.isEnabled = !busy && recorder.micExists

        systemAudioSwitch.state = recorder.systemAudioWanted ? .on : .off
        systemAudioSwitch.isEnabled = !busy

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
        } else {
            systemAudioSwitchIcon.image = symbolImage("speaker.slash")
            systemAudioSwitchIcon.contentTintColor = .secondaryLabelColor
        }

        cursorSwitch.state = recorder.showCursor ? .on : .off
        cursorSwitch.isEnabled = !busy
        shotRegionButton.isEnabled = !busy

        if !recorder.micExists {
            micHint.stringValue = "⚠️ 未检测到麦克风输入设备，将只录画面"
            micSwitchIcon.image = symbolImage("mic.slash")
            micSwitchIcon.contentTintColor = .secondaryLabelColor
        } else if !recorder.micAuthorized {
            let denied = AVCaptureDevice.authorizationStatus(for: .audio) == .denied
            micHint.stringValue = denied
                ? "⚠️ 麦克风已被拒绝：请到 系统设置 → 隐私与安全性 → 麦克风 手动开启"
                : "⚠️ 麦克风未授权：打开开关或点击下方按钮申请权限"
            micSwitchIcon.image = symbolImage(recorder.micWanted ? "mic.fill" : "mic.slash")
            micSwitchIcon.contentTintColor = recorder.micWanted ? .systemOrange : .secondaryLabelColor
        } else if recorder.micWanted {
            let name = recorder.activeMicDeviceName
            micHint.stringValue = "🎙 已开启录音：\(name)"
            micSwitchIcon.image = symbolImage("mic.fill")
            micSwitchIcon.contentTintColor = .controlAccentColor
        } else {
            micHint.stringValue = "当前仅录制画面（打开上方开关可同步录音）"
            micSwitchIcon.image = symbolImage("mic.slash")
            micSwitchIcon.contentTintColor = .secondaryLabelColor
        }

        micPermButton.isHidden = recorder.micAuthorized || !recorder.micExists
        micPermButton.isEnabled = !busy

        let screenOK = recorder.screenAuthorized
        screenPermButton.isHidden = screenOK
        screenPermButton.isEnabled = !busy
        if screenOK {
            permission.stringValue = ""
        } else if busy {
            permission.stringValue = "⏳ 正在申请屏幕录制权限…"
        } else {
            permission.stringValue = "⚠️ 未获得「屏幕录制」权限。点击上方按钮打开系统设置；若更新过应用且列表中已有旧条目，请先点「-」移除再重新添加勾选，最后退出并重启本应用。"
        }

        resultLabel.stringValue = coordinator.lastResult
        syncToolbarLayoutState()
        refreshToolbarButtonVisuals()
        updateCollapsedBarAppearance()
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

        // 录制中自动进入极简胶囊态：只保留计时、停止、截图与提示稿
        toolbarRecordMenuButton.isHidden = recording
        toolbarAudioButton.isHidden = recording
        toolbarSettingsButton.isHidden = recording
        toolbarExpandButton.isHidden = recording
        toolbarDivider1?.isHidden = false
        toolbarDivider2?.isHidden = recording
        toolbarStopButton.isHidden = !recording
        toolbarScreenPermButton.isHidden = recorder.screenAuthorized || recording

        toolbarRecordMenuButton.isEnabled = !busy
        toolbarAudioButton.isEnabled = !busy
        toolbarStopButton.isEnabled = recording
        toolbarScreenPermButton.isEnabled = !busy
    }

    func refreshTimer() {
        guard let recorder = coordinator?.recorder else { return }
        let isVertical = (toolbarOrientation == .vertical)
        if let started = recorder.startedAt {
            let text = elapsedText(since: started)
            timerLabel.stringValue = text
            toolbarTimerLabel.stringValue = isVertical ? text : "● \(text)"
            toolbarTimerLabel.textColor = .systemRed
            if isToolbarCollapsed && toolbarDockEdge == .top {
                collapsedTitleLabel.stringValue = text
                collapsedTitleLabel.textColor = .systemRed
            }
        } else if recorder.isStarting {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = isVertical ? "启动" : "启动中…"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        } else if recorder.isStopping {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = isVertical ? "保存" : "保存中…"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        } else {
            timerLabel.stringValue = "00:00"
            toolbarTimerLabel.stringValue = "00:00"
            toolbarTimerLabel.textColor = .secondaryLabelColor
        }
    }
}
