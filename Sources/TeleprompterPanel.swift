import Cocoa
import UniformTypeIdentifiers

/// 悬浮提示稿（提词器）：录音/录屏时显示演讲或旁白文稿，支持编辑、导入 .txt/.md、自动滚动、字号/速度/透明度调节及录屏隐藏。
final class TeleprompterController: NSObject, NSWindowDelegate, NSTextViewDelegate {

    private static let textKey = "ScreenRecorder.prompterText"
    private static let fontSizeKey = "ScreenRecorder.prompterFontSize"
    private static let scrollSpeedKey = "ScreenRecorder.prompterScrollSpeed"
    private static let opacityKey = "ScreenRecorder.prompterOpacity"
    private static let autoScrollKey = "ScreenRecorder.prompterAutoScroll"
    private static let hideFromCaptureKey = "ScreenRecorder.prompterHideFromCapture"

    weak var coordinator: AppCoordinator?
    var onVisibilityChange: (() -> Void)?

    private let window: NSWindow
    private var hasPositionedOnce = false
    private var scrollTimer: Timer?
    private var wasRecording = false
    private(set) var isAutoScrolling = false

    // MARK: - 持久化设置

    var scriptText: String = UserDefaults.standard.string(forKey: textKey) ?? "" {
        didSet {
            UserDefaults.standard.set(scriptText, forKey: Self.textKey)
            if textView.string != scriptText {
                textView.string = scriptText
            }
            placeholderLabel.isHidden = !scriptText.isEmpty
        }
    }

    var fontSize: Double = {
        let obj = UserDefaults.standard.object(forKey: fontSizeKey)
        let raw = obj == nil ? 22.0 : UserDefaults.standard.double(forKey: fontSizeKey)
        return max(14.0, min(40.0, raw))
    }() {
        didSet {
            let clamped = max(14.0, min(40.0, fontSize))
            if clamped != fontSize { fontSize = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.fontSizeKey)
            applyTextStyle()
            fontSizeLabel.stringValue = "\(Int(round(clamped)))pt"
            fontSizeSlider.doubleValue = clamped
        }
    }

    var scrollSpeed: Double = {
        let obj = UserDefaults.standard.object(forKey: scrollSpeedKey)
        let raw = obj == nil ? 36.0 : UserDefaults.standard.double(forKey: scrollSpeedKey)
        return max(10.0, min(120.0, raw))
    }() {
        didSet {
            let clamped = max(10.0, min(120.0, scrollSpeed))
            if clamped != scrollSpeed { scrollSpeed = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.scrollSpeedKey)
            speedLabel.stringValue = "\(Int(round(clamped)))"
            speedSlider.doubleValue = clamped
        }
    }

    var windowOpacity: Double = {
        let obj = UserDefaults.standard.object(forKey: opacityKey)
        let raw = obj == nil ? 0.94 : UserDefaults.standard.double(forKey: opacityKey)
        return max(0.45, min(1.0, raw))
    }() {
        didSet {
            let clamped = max(0.45, min(1.0, windowOpacity))
            if clamped != windowOpacity { windowOpacity = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.opacityKey)
            window.alphaValue = CGFloat(clamped)
            opacityLabel.stringValue = "\(Int(round(clamped * 100)))%"
            opacitySlider.doubleValue = clamped
        }
    }

    var autoScrollWithRecording: Bool = {
        if UserDefaults.standard.object(forKey: autoScrollKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: autoScrollKey)
    }() {
        didSet {
            UserDefaults.standard.set(autoScrollWithRecording, forKey: Self.autoScrollKey)
            autoScrollCheckbox.state = autoScrollWithRecording ? .on : .off
        }
    }

    var hideFromCapture: Bool = {
        if UserDefaults.standard.object(forKey: hideFromCaptureKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: hideFromCaptureKey)
    }() {
        didSet {
            UserDefaults.standard.set(hideFromCapture, forKey: Self.hideFromCaptureKey)
            window.sharingType = hideFromCapture ? .none : .readOnly
            hideFromCaptureCheckbox.state = hideFromCapture ? .on : .off
        }
    }

    var isVisible: Bool { window.isVisible }
    var hasScript: Bool { !scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: - 控件

    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let recordButton = NSButton(title: "🎙 开始录音", target: nil, action: nil)
    private let scrollToggleButton = NSButton(title: "▶ 自动滚动", target: nil, action: nil)
    private let topButton = NSButton(title: "⤴ 回顶部", target: nil, action: nil)
    private let importButton = NSButton(title: "📂 导入", target: nil, action: nil)
    private let clearButton = NSButton(title: "清空", target: nil, action: nil)

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let placeholderLabel = NSTextField(labelWithString: "在此粘贴或输入提示稿，或点击上方「导入」加载 .txt / .md 文件…")

    private let fontSizeSlider = NSSlider(value: 22, minValue: 14, maxValue: 40, target: nil, action: nil)
    private let fontSizeLabel = NSTextField(labelWithString: "22pt")
    private let speedSlider = NSSlider(value: 36, minValue: 10, maxValue: 120, target: nil, action: nil)
    private let speedLabel = NSTextField(labelWithString: "36")
    private let opacitySlider = NSSlider(value: 0.94, minValue: 0.45, maxValue: 1.0, target: nil, action: nil)
    private let opacityLabel = NSTextField(labelWithString: "94%")
    private let autoScrollCheckbox = NSButton(checkboxWithTitle: "随录音滚动", target: nil, action: nil)
    private let hideFromCaptureCheckbox = NSButton(checkboxWithTitle: "录屏隐藏", target: nil, action: nil)

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 400),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.delegate = self
        window.title = "提示稿 · ScreenRecorder"
        window.minSize = NSSize(width: 420, height: 260)
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.alphaValue = CGFloat(windowOpacity)
        window.sharingType = hideFromCapture ? .none : .readOnly

        buildUI()
        syncControls()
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

    func hide() {
        stopAutoScroll()
        window.orderOut(nil)
        onVisibilityChange?()
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func scrollToTop() {
        let clipView = scrollView.contentView
        clipView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(clipView)
    }

    func startAutoScroll() {
        guard !isAutoScrolling else { return }
        isAutoScrolling = true
        scrollToggleButton.title = "⏸ 暂停滚动"
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.stepScroll()
        }
    }

    func stopAutoScroll() {
        guard isAutoScrolling || scrollTimer != nil else { return }
        scrollTimer?.invalidate()
        scrollTimer = nil
        isAutoScrolling = false
        scrollToggleButton.title = "▶ 自动滚动"
    }

    func syncRecordingState(isRecording: Bool, startedAt: Date?, isStarting: Bool, isStopping: Bool) {
        if isRecording {
            recordButton.title = "⏹ 停止录音"
            recordButton.hasDestructiveAction = true
            recordButton.isEnabled = true
        } else if isStarting {
            recordButton.title = "启动中…"
            recordButton.hasDestructiveAction = false
            recordButton.isEnabled = false
        } else if isStopping {
            recordButton.title = "保存中…"
            recordButton.hasDestructiveAction = false
            recordButton.isEnabled = false
        } else {
            recordButton.title = "🎙 开始录音"
            recordButton.hasDestructiveAction = false
            recordButton.isEnabled = true
        }

        if isRecording && !wasRecording {
            if isVisible && autoScrollWithRecording && hasScript {
                startAutoScroll()
            }
        } else if !isRecording && wasRecording {
            stopAutoScroll()
        }
        wasRecording = isRecording
        refreshTimer(startedAt: startedAt, isRecording: isRecording, isStarting: isStarting, isStopping: isStopping)
    }

    func refreshTimer(startedAt: Date?, isRecording: Bool, isStarting: Bool, isStopping: Bool) {
        if isRecording, let startedAt {
            timerLabel.stringValue = "● \(elapsedText(since: startedAt))"
            timerLabel.textColor = .systemRed
        } else if isStarting {
            timerLabel.stringValue = "启动中…"
            timerLabel.textColor = .secondaryLabelColor
        } else if isStopping {
            timerLabel.stringValue = "保存中…"
            timerLabel.textColor = .secondaryLabelColor
        } else {
            timerLabel.stringValue = "00:00"
            timerLabel.textColor = .secondaryLabelColor
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopAutoScroll()
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChange?()
        }
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        scriptText = textView.string
    }

    // MARK: - UI 构建

    private func buildUI() {
        guard let contentView = window.contentView else { return }

        // Top toolbar
        timerLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timerLabel.textColor = .secondaryLabelColor
        timerLabel.setContentHuggingPriority(.required, for: .horizontal)

        func configureBtn(_ btn: NSButton, action: Selector, target: AnyObject? = nil, tip: String = "") {
            btn.target = target ?? self
            btn.action = action
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: 12, weight: .medium)
            if !tip.isEmpty { btn.toolTip = tip }
        }

        configureBtn(recordButton, action: #selector(recordClicked), tip: "开始/停止纯录音 ⇧⌘U")
        configureBtn(scrollToggleButton, action: #selector(toggleScrollClicked), tip: "开始或暂停提示稿自动滚动")
        configureBtn(topButton, action: #selector(topClicked), tip: "回到提示稿顶部")
        configureBtn(importButton, action: #selector(importClicked), tip: "导入 .txt 或 .md 提示稿")
        configureBtn(clearButton, action: #selector(clearClicked), tip: "清空提示稿")

        let topBar = NSStackView(views: [timerLabel, recordButton, scrollToggleButton, topButton, importButton, clearButton])
        topBar.orientation = .horizontal
        topBar.spacing = 6
        topBar.alignment = .centerY
        topBar.translatesAutoresizingMaskIntoConstraints = false

        // Center scroll view & editor
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.usesFindBar = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 24, height: 20)
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.delegate = self
        textView.string = scriptText

        scrollView.documentView = textView

        placeholderLabel.font = .systemFont(ofSize: 14)
        placeholderLabel.textColor = .placeholderTextColor
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isHidden = !scriptText.isEmpty

        // Bottom controls bar
        func makeSmallLabel(_ text: String) -> NSTextField {
            let lbl = NSTextField(labelWithString: text)
            lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
            lbl.textColor = .secondaryLabelColor
            return lbl
        }

        func configureSlider(_ slider: NSSlider, action: Selector, width: CGFloat) {
            slider.target = self
            slider.action = action
            slider.controlSize = .small
            slider.isContinuous = true
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.widthAnchor.constraint(equalToConstant: width).isActive = true
        }

        configureSlider(fontSizeSlider, action: #selector(fontSizeChanged(_:)), width: 64)
        configureSlider(speedSlider, action: #selector(speedChanged(_:)), width: 64)
        configureSlider(opacitySlider, action: #selector(opacityChanged(_:)), width: 64)

        for lbl in [fontSizeLabel, speedLabel, opacityLabel] {
            lbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            lbl.textColor = .secondaryLabelColor
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.widthAnchor.constraint(equalToConstant: 34).isActive = true
        }

        autoScrollCheckbox.target = self
        autoScrollCheckbox.action = #selector(autoScrollToggled(_:))
        autoScrollCheckbox.controlSize = .small
        autoScrollCheckbox.font = .systemFont(ofSize: 11.5)

        hideFromCaptureCheckbox.target = self
        hideFromCaptureCheckbox.action = #selector(hideFromCaptureToggled(_:))
        hideFromCaptureCheckbox.controlSize = .small
        hideFromCaptureCheckbox.font = .systemFont(ofSize: 11.5)
        hideFromCaptureCheckbox.toolTip = "开启后录屏与截图不会拍到提示稿窗口"

        let slidersRow = NSStackView(views: [
            makeSmallLabel("字号"), fontSizeSlider, fontSizeLabel,
            makeSmallLabel("速度"), speedSlider, speedLabel,
            makeSmallLabel("透明"), opacitySlider, opacityLabel
        ])
        slidersRow.orientation = .horizontal
        slidersRow.spacing = 4
        slidersRow.alignment = .centerY

        let checksRow = NSStackView(views: [autoScrollCheckbox, hideFromCaptureCheckbox])
        checksRow.orientation = .horizontal
        checksRow.spacing = 14
        checksRow.alignment = .centerY

        let bottomBar = NSStackView(views: [slidersRow, checksRow])
        bottomBar.orientation = .horizontal
        bottomBar.spacing = 12
        bottomBar.alignment = .centerY
        bottomBar.distribution = .gravityAreas
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(topBar)
        contentView.addSubview(scrollView)
        contentView.addSubview(placeholderLabel)
        contentView.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            scrollView.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),

            placeholderLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 22),
            placeholderLabel.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor, constant: 28),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -28),

            bottomBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            bottomBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            bottomBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10)
        ])

        applyTextStyle()
    }

    private func syncControls() {
        fontSizeSlider.doubleValue = fontSize
        fontSizeLabel.stringValue = "\(Int(round(fontSize)))pt"
        speedSlider.doubleValue = scrollSpeed
        speedLabel.stringValue = "\(Int(round(scrollSpeed)))"
        opacitySlider.doubleValue = windowOpacity
        opacityLabel.stringValue = "\(Int(round(windowOpacity * 100)))%"
        autoScrollCheckbox.state = autoScrollWithRecording ? .on : .off
        hideFromCaptureCheckbox.state = hideFromCapture ? .on : .off
        placeholderLabel.isHidden = !scriptText.isEmpty
    }

    private func applyTextStyle() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 8
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .regular),
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: paragraph
        ]
        textView.typingAttributes = attrs
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttributes(attrs, range: NSRange(location: 0, length: storage.length))
        }
    }

    private func positionInitially() {
        let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 36
        )
        window.setFrameOrigin(origin)
    }

    private func stepScroll() {
        let clipView = scrollView.contentView
        guard let docView = scrollView.documentView else { return }
        let maxY = max(0, docView.bounds.height - clipView.bounds.height)
        guard maxY > 1 else {
            stopAutoScroll()
            return
        }
        let nextY = min(maxY, clipView.bounds.origin.y + CGFloat(scrollSpeed / 30.0))
        clipView.scroll(to: NSPoint(x: 0, y: nextY))
        scrollView.reflectScrolledClipView(clipView)
        if nextY >= maxY {
            stopAutoScroll()
        }
    }

    // MARK: - 交互事件

    @objc private func recordClicked() {
        coordinator?.toggleRecordAudioOnly()
    }

    @objc private func toggleScrollClicked() {
        if isAutoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    @objc private func topClicked() {
        scrollToTop()
    }

    @objc private func importClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择提示稿文件"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType.plainText]
        panel.allowsOtherFileTypes = true
        if panel.runModal() == .OK, let url = panel.url {
            if let content = try? String(contentsOf: url, encoding: .utf8) {
                scriptText = content
                applyTextStyle()
                scrollToTop()
            }
        }
    }

    @objc private func clearClicked() {
        stopAutoScroll()
        scriptText = ""
        scrollToTop()
    }

    @objc private func fontSizeChanged(_ sender: NSSlider) {
        fontSize = sender.doubleValue
    }

    @objc private func speedChanged(_ sender: NSSlider) {
        scrollSpeed = sender.doubleValue
    }

    @objc private func opacityChanged(_ sender: NSSlider) {
        windowOpacity = sender.doubleValue
    }

    @objc private func autoScrollToggled(_ sender: NSButton) {
        autoScrollWithRecording = (sender.state == .on)
    }

    @objc private func hideFromCaptureToggled(_ sender: NSButton) {
        hideFromCapture = (sender.state == .on)
    }
}
