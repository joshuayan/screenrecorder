import Carbon
import Foundation

/// 全局快捷键：基于 Carbon RegisterEventHotKey。
/// 这是 macOS 上系统级热键的标准做法，无需辅助功能（Accessibility）权限，
/// 即使应用不在前台也能响应。
final class HotKeyCenter: NSObject {
    static let shared = HotKeyCenter()

    private var handlers: [UInt32: () -> Void] = [:]
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var hotKeyIDs: [UInt32: EventHotKeyID] = [:]
    private var eventHandler: EventHandlerRef?

    private let signature: FourCharCode = {
        var code: FourCharCode = 0
        for byte in "SRhk".utf8 { code = (code << 8) | FourCharCode(byte) }
        return code
    }()

    /// 注册全局快捷键。keyCode 为 Carbon 虚拟键码（kVK_ANSI_*），modifiers 为 Carbon 修饰位。
    @discardableResult
    func register(keyCode: Int, modifiers: UInt32, action: @escaping () -> Void) -> Bool {
        installHandlerIfNeeded()
        let id = UInt32(handlers.count + 1)
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr else { return false }
        hotKeyRefs.append(ref)
        hotKeyIDs[id] = hotKeyID
        handlers[id] = action
        return true
    }

    /// 由 Carbon 事件回调调用：按事件携带的热键 ID 找到对应动作并执行。
    /// 抽成独立方法是为了可测——Carbon 的事件管理器 API 在 Swift overlay 中已不可用，
    /// 无法在自检里投递真实的 kEventHotKeyPressed 事件。
    /// 本方法覆盖的是我们自己写的这一段派发逻辑；真实按键→热键的映射
    /// 由 `RegisterEventHotKey` 返回 noErr 保证（注册失败会走 AppCoordinator 的告警分支）。
    func dispatch(hotKeyID: UInt32) {
        handlers[hotKeyID]?()
    }

    /// 最近一次注册使用的 ID（自检派发验证时需要）
    var lastRegisteredID: UInt32? { hotKeyIDs.keys.max() }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData else { return noErr }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event,
                              EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID),
                              nil,
                              MemoryLayout<EventHotKeyID>.size,
                              nil,
                              &hotKeyID)
            center.dispatch(hotKeyID: hotKeyID.id)
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec,
                            Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
    }
}
