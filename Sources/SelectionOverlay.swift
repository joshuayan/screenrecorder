import Cocoa

/// 全屏选区覆盖层控制器。
///
/// 交互模型：
/// - 拖拽框选（位移 >3pt 才重选，避免手抖清掉已有选区）
/// - 选区内单击：保留选区（等待第二击双击确认）
/// - 选区外单击：清除选区重新框选
/// - **双击选区内**：确认
/// - Enter：确认；Esc / 右键：取消；Backspace：清除选区
///
/// 选区期间独占输入：覆盖层位于 screenSaver 层级盖住整屏（含菜单栏/程序坞），
/// 应用被激活且覆盖层为 key window，键盘事件不再流向其他应用；
/// 焦点若被抢走会周期性夺回。完成回调在覆盖层收起约 0.25 秒后触发
/// （等遮罩真正消失，避免被截/录进画面）。
final class SelectionOverlayController: NSObject {

    private(set) var isActive = false
    private var window: OverlayWindow?
    private var completion: ((NSRect?) -> Void)?
    private var keyReassertTimer: Timer?

    /// 供自检直调视图方法（模拟鼠标/键盘事件）
    var currentView: SelectionView? { window?.contentView as? SelectionView }
    var currentWindow: OverlayWindow? { window }

    /// 在指定屏幕（nil = 鼠标所在屏幕）弹出选区。回调参数为 AppKit 全局坐标矩形，取消时为 nil。
    func begin(on screen: NSScreen?, completion: @escaping (NSRect?) -> Void) {
        guard !isActive else { return }
        guard let target = screen ?? ScreenGeometry.screenAtMouse() ?? NSScreen.main else {
            completion(nil)
            return
        }
        self.completion = completion
        isActive = true
        let overlay = OverlayWindow(screen: target)
        (overlay.contentView as? SelectionView)?.controller = self
        window = overlay
        // 激活应用并抢占键盘焦点：选区期间所有键盘输入（Esc/Enter 等）只发给选区层
        NSApp.activate(ignoringOtherApps: true)
        overlay.makeKeyAndOrderFront(nil)
        NSCursor.crosshair.push()
        // 自愈：焦点被系统或其他应用抢走时周期性夺回，保证选区全程输入被屏蔽
        keyReassertTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self, let current = self.window else { return }
            if !current.isKeyWindow {
                NSApp.activate(ignoringOtherApps: true)
                current.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// 主动取消选区（例如退出应用前收起覆盖层、停掉焦点自愈定时器）
    func cancel() {
        finish(with: nil)
    }

    fileprivate func finish(with rect: NSRect?) {
        guard isActive else { return }
        isActive = false
        keyReassertTimer?.invalidate()
        keyReassertTimer = nil
        NSCursor.pop()
        window?.orderOut(nil)
        window = nil
        let callback = completion
        completion = nil
        if let callback {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { callback(rect) }
        }
    }
}

/// 覆盖在全屏之上的透明窗口
final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless],
                   backing: .buffered,
                   defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        level = .screenSaver
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.autoresizingMask = [.width, .height]
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 选区视图：处理拖拽、双击与键盘
final class SelectionView: NSView {
    fileprivate weak var controller: SelectionOverlayController?
    private var dragStart: CGPoint?
    private var dragMoved = false
    private(set) var selectionRect = NSRect.zero

    /// 双击/单击命中的容差区（选区外扩 10pt，双击确认更宽容）
    private var hitRect: NSRect {
        selectionRect.width >= 1 ? selectionRect.insetBy(dx: -10, dy: -10) : selectionRect
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }
    // 防止按下拖动把整个覆盖层窗口拖走
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // 半透明遮罩
        NSColor.black.withAlphaComponent(0.30).setFill()
        bounds.fill()

        if selectionRect.width > 1 && selectionRect.height > 1 {
            // 挖空选区
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.fill(selectionRect)
                ctx.restoreGState()
            }
            // 红色边框
            NSColor.systemRed.setStroke()
            let border = NSBezierPath(rect: selectionRect)
            border.lineWidth = 2
            border.stroke()

            // 尺寸标注
            let text = "\(Int(selectionRect.width)) × \(Int(selectionRect.height)) pt"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let size = text.size(withAttributes: attrs)
            var origin = CGPoint(x: selectionRect.minX, y: selectionRect.maxY + 6)
            if origin.y + size.height > bounds.maxY {
                origin.y = selectionRect.minY - size.height - 6
            }
            NSColor.black.withAlphaComponent(0.65).setFill()
            NSBezierPath(rect: NSRect(origin: origin, size: size).insetBy(dx: -4, dy: -2)).fill()
            text.draw(at: origin, withAttributes: attrs)
        }
        drawHint()
    }

    private func drawHint() {
        let hint = "拖拽框选区域 · 双击或 Enter 确认 · Esc 或右键取消"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = hint.size(withAttributes: attrs)
        let x = bounds.midX - size.width / 2
        let y = bounds.maxY - 60
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(rect: NSRect(origin: CGPoint(x: x - 12, y: y - 6),
                                  size: NSSize(width: size.width + 24, height: size.height + 12))).fill()
        hint.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 双击确认（击点需落在选区容差范围内）
        if event.clickCount >= 2 {
            if selectionRect.width >= 8, selectionRect.height >= 8, hitRect.contains(point) {
                confirmSelection()
            } else {
                NSSound.beep()
            }
            return
        }
        dragStart = point
        dragMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let current = convert(event.locationInWindow, from: nil)
        // 位移超过 3pt 才视为重新框选，避免单击手抖清掉已有选区
        if !dragMoved && abs(current.x - start.x) < 3 && abs(current.y - start.y) < 3 { return }
        dragMoved = true
        selectionRect = NSRect(x: min(start.x, current.x),
                               y: min(start.y, current.y),
                               width: abs(current.x - start.x),
                               height: abs(current.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard !dragMoved, let start = dragStart else { return }
        // 无拖拽的单击：选区内（含容差）= 保留，等待双击/Enter；选区外 = 清除重选
        if !hitRect.contains(start) {
            selectionRect = NSRect.zero
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.finish(with: nil)
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            controller?.finish(with: nil)
        case 36, 76: // Enter / 小键盘 Enter
            confirmSelection()
        case 51: // Backspace 清除当前选区
            selectionRect = NSRect.zero
            needsDisplay = true
        default:
            super.keyDown(with: event)
        }
    }

    private func confirmSelection() {
        guard selectionRect.width >= 8, selectionRect.height >= 8, let win = window else {
            NSSound.beep()
            return
        }
        let inWindow = convert(selectionRect, to: nil)
        let global = win.convertToScreen(inWindow)
        controller?.finish(with: global)
    }
}
