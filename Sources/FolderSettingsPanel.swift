import Cocoa

/// 保存文件夹设置窗口：分别配置「截图」「视频」「音频」的输出目录。
final class FolderSettingsController: NSObject, NSWindowDelegate {

    private let window: NSWindow
    var onChange: (() -> Void)?

    var isVisible: Bool { window.isVisible }

    private struct RowControls {
        let kind: OutputStore.MediaKind
        let pathField: NSTextField
        let resetButton: NSButton
    }

    private var rows: [RowControls] = []
    private let defaultHintLabel = NSTextField(labelWithString: "")

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 278),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()

        window.delegate = self
        window.title = "保存文件夹设置"
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        buildUI()
        refresh()
    }

    func show() {
        refresh()
        window.center()
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    func hide() {
        window.orderOut(nil)
    }

    func refresh() {
        for row in rows {
            let custom = OutputStore.customPath(for: row.kind)
            let resolved = OutputStore.folder(for: row.kind).path
            if custom.isEmpty {
                row.pathField.stringValue = "\(resolved)（默认）"
                row.pathField.textColor = .secondaryLabelColor
                row.resetButton.isEnabled = false
            } else {
                row.pathField.stringValue = resolved
                row.pathField.textColor = .labelColor
                row.resetButton.isEnabled = true
            }
            row.pathField.toolTip = resolved
        }
        defaultHintLabel.stringValue = "默认目录：\(OutputStore.defaultFolder.path)"
    }

    // MARK: - UI

    private func buildUI() {
        guard let contentView = window.contentView else { return }

        let intro = NSTextField(wrappingLabelWithString: "可分别为截图、视频和音频指定保存文件夹；未设置或目录不可用时自动使用默认目录。")
        intro.font = .systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor

        let grid = NSStackView()
        grid.orientation = .vertical
        grid.spacing = 12
        grid.alignment = .leading

        let specs: [(OutputStore.MediaKind, String, Int)] = [
            (.screenshot, "📷 截图文件夹", 0),
            (.video, "🎬 视频文件夹", 1),
            (.audio, "🎙 音频文件夹", 2)
        ]

        for (kind, title, tag) in specs {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12.5, weight: .semibold)

            let field = NSTextField(labelWithString: "")
            field.font = .systemFont(ofSize: 11.5)
            field.lineBreakMode = .byTruncatingMiddle
            field.bezelStyle = .roundedBezel
            field.isBordered = true
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 326).isActive = true

            let chooseBtn = NSButton(title: "选择…", target: self, action: #selector(chooseFolder(_:)))
            chooseBtn.tag = tag
            chooseBtn.bezelStyle = .rounded
            chooseBtn.controlSize = .small

            let openBtn = NSButton(title: "打开", target: self, action: #selector(openFolder(_:)))
            openBtn.tag = tag
            openBtn.bezelStyle = .rounded
            openBtn.controlSize = .small

            let resetBtn = NSButton(title: "重置", target: self, action: #selector(resetFolder(_:)))
            resetBtn.tag = tag
            resetBtn.bezelStyle = .rounded
            resetBtn.controlSize = .small

            let line = NSStackView(views: [field, chooseBtn, openBtn, resetBtn])
            line.orientation = .horizontal
            line.spacing = 6
            line.alignment = .centerY

            let section = NSStackView(views: [label, line])
            section.orientation = .vertical
            section.spacing = 4
            section.alignment = .leading

            grid.addArrangedSubview(section)
            rows.append(RowControls(kind: kind, pathField: field, resetButton: resetBtn))
        }

        defaultHintLabel.font = .systemFont(ofSize: 11)
        defaultHintLabel.textColor = .secondaryLabelColor
        defaultHintLabel.lineBreakMode = .byTruncatingMiddle

        let resetAllBtn = NSButton(title: "全部恢复默认", target: self, action: #selector(resetAllClicked))
        resetAllBtn.bezelStyle = .rounded
        resetAllBtn.controlSize = .regular

        let doneBtn = NSButton(title: "完成", target: self, action: #selector(doneClicked))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"
        doneBtn.controlSize = .regular

        let footerButtons = NSStackView(views: [resetAllBtn, doneBtn])
        footerButtons.orientation = .horizontal
        footerButtons.spacing = 8
        footerButtons.alignment = .centerY

        let footer = NSStackView(views: [defaultHintLabel, NSView(), footerButtons])
        footer.orientation = .horizontal
        footer.spacing = 10
        footer.alignment = .centerY

        let root = NSStackView(views: [intro, grid, footer])
        root.orientation = .vertical
        root.spacing = 14
        root.alignment = .leading
        root.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            root.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -16),
            footer.widthAnchor.constraint(equalTo: root.widthAnchor),
            intro.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
    }

    private func kind(for tag: Int) -> OutputStore.MediaKind {
        switch tag {
        case 0: return .screenshot
        case 1: return .video
        default: return .audio
        }
    }

    // MARK: - Actions

    @objc private func chooseFolder(_ sender: NSButton) {
        let targetKind = kind(for: sender.tag)
        let panel = NSOpenPanel()
        panel.title = "选择\(targetKind.displayName)保存文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = OutputStore.folder(for: targetKind)
        if panel.runModal() == .OK, let url = panel.url {
            OutputStore.setCustomPath(url.path, for: targetKind)
            refresh()
            onChange?()
        }
    }

    @objc private func openFolder(_ sender: NSButton) {
        let targetKind = kind(for: sender.tag)
        NSWorkspace.shared.open(OutputStore.folder(for: targetKind))
    }

    @objc private func resetFolder(_ sender: NSButton) {
        let targetKind = kind(for: sender.tag)
        OutputStore.setCustomPath("", for: targetKind)
        refresh()
        onChange?()
    }

    @objc private func resetAllClicked() {
        OutputStore.resetAllFolders()
        refresh()
        onChange?()
    }

    @objc private func doneClicked() {
        hide()
    }
}
