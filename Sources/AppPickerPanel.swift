import Cocoa
import ScreenCaptureKit

/// 支持 Enter 确认、Esc 取消的浮动选择面板。
private final class PickerPanel: NSPanel {
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return / Keypad Enter
            onConfirm?()
        case 53: // Esc
            onCancel?()
        default:
            super.keyDown(with: event)
        }
    }
}

/// 应用/窗口选择器：供用户挑选单个应用窗口或整个应用作为录制目标。
final class AppPickerController: NSObject,
                                 NSTableViewDataSource,
                                 NSTableViewDelegate,
                                 NSSearchFieldDelegate,
                                 NSWindowDelegate {

    enum Mode: Int {
        case application = 0
        case window = 1
    }

    private(set) var isActive = false
    private var mode: Mode = .application
    private var allWindows: [WindowTarget] = []
    private var allApps: [ApplicationTarget] = []
    private var filteredWindows: [WindowTarget] = []
    private var filteredApps: [ApplicationTarget] = []
    private var searchQuery = ""
    private var completion: ((CaptureTarget?) -> Void)?
    private var panel: PickerPanel?
    private var isFinishing = false

    private let modeControl = NSSegmentedControl(labels: ["选择应用", "指定窗口"],
                                                 trackingMode: .selectOne,
                                                 target: nil,
                                                 action: nil)
    private let searchField = NSSearchField()
    private let refreshButton = NSButton(title: "↻ 刷新", target: nil, action: nil)
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let permButton = NSButton(title: "打开屏幕录制设置", target: nil, action: nil)
    private let hintLabel = NSTextField(labelWithString: "双击或按 Enter 开始 · 切到其他应用仍可后台录制（勿最小化或 ⌘H 隐藏）")
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let startButton = NSButton(title: "▶ 开始录制", target: nil, action: nil)

    private static let cellIdentifier = NSUserInterfaceItemIdentifier("AppPickerCell")

    override init() {
        super.init()
        buildUI()
    }

    // MARK: - 公共入口

    func begin(completion: @escaping (CaptureTarget?) -> Void) {
        guard !isActive else { return }
        isActive = true
        isFinishing = false
        self.completion = completion
        searchQuery = ""
        searchField.stringValue = ""

        let targetPanel = makePanelIfNeeded()
        positionOnCurrentScreen(targetPanel)
        NSApp.activate(ignoringOtherApps: true)
        targetPanel.makeKeyAndOrderFront(nil)
        reloadTargets()
    }

    func cancel() {
        finish(with: nil)
    }

    // MARK: - UI 构建

    private func makePanelIfNeeded() -> PickerPanel {
        if let panel { return panel }
        let newPanel = PickerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 440),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "选择要录制的应用或窗口"
        newPanel.minSize = NSSize(width: 440, height: 340)
        newPanel.level = .floating
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.delegate = self
        newPanel.onConfirm = { [weak self] in self?.confirmSelection() }
        newPanel.onCancel = { [weak self] in self?.cancel() }
        newPanel.contentView = buildContentView()
        panel = newPanel
        return newPanel
    }

    private func buildUI() {
        modeControl.selectedSegment = mode.rawValue
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setContentHuggingPriority(.required, for: .horizontal)

        searchField.placeholderString = "搜索应用或窗口名称…"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true

        refreshButton.target = self
        refreshButton.action = #selector(reloadTargets)
        refreshButton.bezelStyle = .rounded
        refreshButton.setContentHuggingPriority(.required, for: .horizontal)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MainColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 48
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(confirmSelection)
        tableView.selectionHighlightStyle = .regular

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 4
        emptyLabel.isHidden = true

        permButton.target = self
        permButton.action = #selector(openScreenSettings)
        permButton.bezelStyle = .rounded
        permButton.isHidden = true

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"

        startButton.target = self
        startButton.action = #selector(confirmSelection)
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        if #available(macOS 10.14, *) {
            startButton.bezelColor = .controlAccentColor
        }
        startButton.isEnabled = false
    }

    private func buildContentView() -> NSView {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 440))

        let topBar = NSStackView(views: [modeControl, searchField, refreshButton])
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.alignment = .centerY
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        permButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonStack = NSStackView(views: [cancelButton, startButton])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.alignment = .centerY
        buttonStack.setContentHuggingPriority(.required, for: .horizontal)

        let bottomBar = NSStackView(views: [hintLabel, NSView(), buttonStack])
        bottomBar.orientation = .horizontal
        bottomBar.spacing = 8
        bottomBar.alignment = .centerY
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topBar)
        root.addSubview(scrollView)
        root.addSubview(emptyLabel)
        root.addSubview(permButton)
        root.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scrollView.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -12),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor, constant: -14),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor, constant: -24),

            permButton.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 12),
            permButton.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        return root
    }

    private func positionOnCurrentScreen(_ panel: NSPanel) {
        let screen = ScreenGeometry.screenAtMouse() ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let size = panel.frame.size
            let origin = NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            )
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
    }

    // MARK: - 数据刷新与过滤

    @objc private func reloadTargets() {
        allWindows = []
        allApps = []
        filteredWindows = []
        filteredApps = []
        tableView.reloadData()
        startButton.isEnabled = false
        permButton.isHidden = true
        emptyLabel.stringValue = "正在获取运行中的应用窗口…"
        emptyLabel.isHidden = false

        AppWindowCatalog.fetchTargets(includeSelf: false) { [weak self] result in
            guard let self, self.isActive else { return }
            switch result {
            case .failure(let error):
                self.allWindows = []
                self.allApps = []
                self.filteredWindows = []
                self.filteredApps = []
                self.tableView.reloadData()
                let nsError = error as NSError
                let isPermissionError = !CGPreflightScreenCaptureAccess()
                    || (nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue)
                self.emptyLabel.stringValue = AppWindowCatalog.friendlyErrorMessage(for: error)
                self.emptyLabel.isHidden = false
                self.permButton.isHidden = !isPermissionError
                self.startButton.isEnabled = false
            case .success(let tuple):
                self.permButton.isHidden = true
                self.allWindows = tuple.windows
                self.allApps = tuple.apps
                self.applyFilterAndReload()
                if self.currentItemCount > 0,
                   let panel = self.panel,
                   !(panel.firstResponder is NSTextView) {
                    panel.makeFirstResponder(self.tableView)
                }
            }
        }
    }

    @objc private func openScreenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func modeChanged() {
        mode = Mode(rawValue: modeControl.selectedSegment) ?? .application
        applyFilterAndReload()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === searchField else { return }
        searchQuery = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        applyFilterAndReload()
    }

    private var currentItemCount: Int {
        mode == .window ? filteredWindows.count : filteredApps.count
    }

    private func applyFilterAndReload() {
        let query = searchQuery
        if query.isEmpty {
            filteredWindows = allWindows
            filteredApps = allApps
        } else {
            filteredWindows = allWindows.filter { $0.matches(query: query) }
            filteredApps = allApps.filter { $0.matches(query: query) }
        }

        tableView.reloadData()
        if currentItemCount > 0 {
            emptyLabel.isHidden = true
            permButton.isHidden = true
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            startButton.isEnabled = true
        } else {
            emptyLabel.stringValue = query.isEmpty
                ? "未找到可录制的应用窗口"
                : "没有匹配「\(searchQuery)」的应用或窗口"
            emptyLabel.isHidden = false
            startButton.isEnabled = false
        }
    }

    // MARK: - 交互

    @objc private func cancelClicked() {
        cancel()
    }

    @objc private func confirmSelection() {
        let row = tableView.selectedRow
        guard row >= 0 else {
            NSSound.beep()
            return
        }
        switch mode {
        case .window:
            guard row < filteredWindows.count else { NSSound.beep(); return }
            finish(with: .window(filteredWindows[row]))
        case .application:
            guard row < filteredApps.count else { NSSound.beep(); return }
            finish(with: .application(filteredApps[row]))
        }
    }

    private func finish(with target: CaptureTarget?) {
        guard isActive, !isFinishing else { return }
        isFinishing = true
        isActive = false
        panel?.orderOut(nil)
        let callback = completion
        completion = nil
        isFinishing = false
        callback?(target)
    }

    func windowWillClose(_ notification: Notification) {
        if isActive {
            finish(with: nil)
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        currentItemCount
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        startButton.isEnabled = tableView.selectedRow >= 0 && tableView.selectedRow < currentItemCount
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell: TargetRowCell
        if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? TargetRowCell {
            cell = reused
        } else {
            cell = TargetRowCell()
            cell.identifier = Self.cellIdentifier
        }

        let fallbackIcon = NSImage(named: NSImage.applicationIconName)
        switch mode {
        case .window:
            guard row < filteredWindows.count else { return cell }
            let item = filteredWindows[row]
            cell.configure(
                icon: item.icon ?? fallbackIcon,
                primary: item.displayAppName,
                secondary: item.displayTitle,
                badge: item.sizeText
            )
        case .application:
            guard row < filteredApps.count else { return cell }
            let item = filteredApps[row]
            cell.configure(
                icon: item.icon ?? fallbackIcon,
                primary: item.displayAppName,
                secondary: item.subtitle,
                badge: item.badgeText
            )
        }
        return cell
    }
}

/// 列表行视图：应用图标 + 主副标题 + 右侧尺寸/数量标记。
private final class TargetRowCell: NSTableCellView {
    private let iconView = NSImageView()
    private let primaryLabel = NSTextField(labelWithString: "")
    private let secondaryLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        primaryLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        primaryLabel.lineBreakMode = .byTruncatingTail

        secondaryLabel.font = .systemFont(ofSize: 11)
        secondaryLabel.textColor = .secondaryLabelColor
        secondaryLabel.lineBreakMode = .byTruncatingMiddle

        badgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        badgeLabel.textColor = .tertiaryLabelColor
        badgeLabel.alignment = .right
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [primaryLabel, secondaryLabel])
        textStack.orientation = .vertical
        textStack.spacing = 2
        textStack.alignment = .leading
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)
        addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -10),

            badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(icon: NSImage?, primary: String, secondary: String, badge: String) {
        iconView.image = icon
        primaryLabel.stringValue = primary
        secondaryLabel.stringValue = secondary
        badgeLabel.stringValue = badge
    }
}
