import AppKit
import CoreGraphics
import ScreenCaptureKit

/// 单个可录制的应用窗口目标。
struct WindowTarget {
    let windowID: CGWindowID
    let title: String
    let appName: String
    let localizedAppName: String
    let bundleIdentifier: String
    let pid: pid_t
    /// CG 全局坐标（原点左上，单位 pt），来自 SCWindow.frame
    let frame: CGRect
    let displayID: CGDirectDisplayID
    let isOnScreen: Bool
    let scWindow: SCWindow

    var displayAppName: String {
        localizedAppName.isEmpty ? appName : localizedAppName
    }

    var isStageManagerThumbnail: Bool {
        AppWindowCatalog.isStageManagerThumbnail(frame: frame)
    }

    var displayTitle: String {
        title.isEmpty ? "\(displayAppName)（主窗口）" : title
    }

    var fullLabel: String {
        title.isEmpty ? displayAppName : "\(displayAppName) — \(title)"
    }

    var sizeText: String {
        if isStageManagerThumbnail {
            return "台前调度"
        }
        return "\(Int(round(frame.width))) × \(Int(round(frame.height)))"
    }

    var icon: NSImage? {
        NSRunningApplication(processIdentifier: pid)?.icon
    }

    func matches(query: String) -> Bool {
        let q = query.lowercased()
        return displayAppName.lowercased().contains(q)
            || appName.lowercased().contains(q)
            || title.lowercased().contains(q)
            || bundleIdentifier.lowercased().contains(q)
    }
}

/// 整个应用（含其在目标显示器上的全部窗口）的录制目标。
struct ApplicationTarget {
    let pid: pid_t
    let appName: String
    let localizedAppName: String
    let bundleIdentifier: String
    let windowCount: Int
    let displayID: CGDirectDisplayID
    let scApplication: SCRunningApplication
    let scDisplay: SCDisplay
    /// 该应用的主窗口（用于独立窗口捕获：切到其他应用/台前调度时仍可后台录制不黑屏）
    let primaryWindow: WindowTarget?

    var displayAppName: String {
        localizedAppName.isEmpty ? appName : localizedAppName
    }

    var subtitle: String {
        if let pw = primaryWindow {
            return windowCount > 1
                ? "主窗口 · 共 \(windowCount) 个窗口（支持后台录制）"
                : "支持后台录制 · \(pw.sizeText)"
        }
        return "运行中 · \(scDisplay.width) × \(scDisplay.height)"
    }

    var badgeText: String {
        windowCount > 0 ? "\(windowCount) 个窗口" : "运行中"
    }

    var icon: NSImage? {
        NSRunningApplication(processIdentifier: pid)?.icon
    }

    func matches(query: String) -> Bool {
        let q = query.lowercased()
        return displayAppName.lowercased().contains(q)
            || appName.lowercased().contains(q)
            || bundleIdentifier.lowercased().contains(q)
    }
}

/// 统一描述一次录制会话的目标来源。
enum CaptureTarget {
    case display(CGDirectDisplayID)
    case region(display: CGDirectDisplayID, rect: NSRect)
    case window(WindowTarget)
    case application(ApplicationTarget)
    case audioOnly(deviceName: String)

    var displayLabel: String {
        switch self {
        case .display:
            return "全屏"
        case .region:
            return "区域"
        case .window(let w):
            return w.fullLabel
        case .application(let a):
            return "\(a.displayAppName)（全部窗口）"
        case .audioOnly(let deviceName):
            return deviceName.isEmpty ? "仅录音（系统声音）" : "仅录音（\(deviceName)）"
        }
    }

    var shortStatusLabel: String {
        switch self {
        case .display:
            return "全屏"
        case .region:
            return "区域"
        case .window(let w):
            return "窗口 · \(w.displayAppName)"
        case .application(let a):
            return "应用 · \(a.displayAppName)"
        case .audioOnly:
            return "录音"
        }
    }

    var filePrefix: String {
        switch self {
        case .display, .region:
            return "Screen"
        case .window(let w):
            return AppWindowCatalog.sanitizedFilePrefix(for: w.displayAppName)
        case .application(let a):
            return AppWindowCatalog.sanitizedFilePrefix(for: a.displayAppName)
        case .audioOnly:
            return "Audio"
        }
    }

    var targetPID: pid_t? {
        switch self {
        case .display, .region, .audioOnly:
            return nil
        case .window(let w):
            return w.pid
        case .application(let a):
            return a.pid
        }
    }
}

/// 基于 ScreenCaptureKit 枚举可录制的应用与窗口（兼容台前调度与多桌面）。
enum AppWindowCatalog {

    /// 系统外壳/合成器进程，不应出现在应用录制列表中
    static let excludedBundleIDs: Set<String> = [
        "com.apple.WindowServer",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.SystemUIServer",
        "com.apple.loginwindow",
        "com.apple.Spotlight",
        "com.apple.WindowManager"
    ]

    /// 判断窗口尺寸/位置是否属于台前调度侧栏缩略图或屏外收起态。
    static func isStageManagerThumbnail(frame: CGRect) -> Bool {
        (frame.width < 220 && frame.height < 200) || frame.minX < 0
    }

    /// 获取可录制窗口与全部运行中的常规 GUI 应用列表（回调在主线程）。
    static func fetchTargets(
        includeSelf: Bool = false,
        completion: @escaping (Result<(windows: [WindowTarget], apps: [ApplicationTarget]), Error>) -> Void
    ) {
        // 传入 onScreenWindowsOnly: false 以包含台前调度及其他桌面（Space）中的窗口
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            if let error {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
                return
            }
            guard let content else {
                DispatchQueue.main.async {
                    completion(.success((windows: [], apps: [])))
                }
                return
            }
            let result = extractTargets(from: content, includeSelf: includeSelf)
            DispatchQueue.main.async {
                completion(.success(result))
            }
        }
    }

    /// 激活台前调度/后台窗口后重新获取其最新的 SCWindow 与展开后的 frame。
    static func refreshWindowTarget(
        _ target: WindowTarget,
        completion: @escaping (WindowTarget) -> Void
    ) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            guard error == nil, let content else {
                DispatchQueue.main.async { completion(target) }
                return
            }
            let refreshed = extractWindows(
                from: content,
                requireLayerZero: false,
                onlyPID: target.pid
            ).first { $0.windowID == target.windowID }
            DispatchQueue.main.async {
                completion(refreshed ?? target)
            }
        }
    }

    /// 激活后台应用后重新获取其最新的 ApplicationTarget（含展开后的主窗口）。
    static func refreshApplicationTarget(
        _ target: ApplicationTarget,
        completion: @escaping (ApplicationTarget) -> Void
    ) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            guard error == nil, let content else {
                DispatchQueue.main.async { completion(target) }
                return
            }
            let extracted = extractTargets(from: content, includeSelf: true)
            let refreshed = extracted.apps.first { $0.pid == target.pid }
            DispatchQueue.main.async {
                completion(refreshed ?? target)
            }
        }
    }

    /// 供自检使用：枚举本进程自身的窗口（macOS 14.4+ 无需屏幕录制 TCC 授权）。
    /// 注意：自检卡片使用 `.floating` 层级，因此此处不过滤 `windowLayer == 0`。
    static func fetchCurrentProcessWindows(
        completion: @escaping (Result<[WindowTarget], Error>) -> Void
    ) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if #available(macOS 14.4, *) {
            SCShareableContent.getCurrentProcessShareableContent { content, error in
                if let error {
                    DispatchQueue.main.async {
                        completion(.failure(error))
                    }
                    return
                }
                guard let content else {
                    DispatchQueue.main.async {
                        completion(.success([]))
                    }
                    return
                }
                let windows = extractWindows(
                    from: content,
                    requireLayerZero: false,
                    onlyPID: selfPID
                )
                DispatchQueue.main.async {
                    completion(.success(windows))
                }
            }
        } else {
            fetchTargets(includeSelf: true) { result in
                switch result {
                case .success(let tuple):
                    completion(.success(tuple.windows.filter { $0.pid == selfPID }))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// 清理应用名生成安全的文件名前缀（如 `"Google Chrome"` → `"App_GoogleChrome"`）。
    static func sanitizedFilePrefix(for appName: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?*<>\"|")
            .union(.controlCharacters)
            .union(.whitespacesAndNewlines)
        let scalars = appName.unicodeScalars.filter { !forbidden.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars)).prefix(24)
        return cleaned.isEmpty ? "App" : "App_\(cleaned)"
    }

    /// 将 ScreenCaptureKit 错误转化为可读的中文提示。
    static func friendlyErrorMessage(for error: Error) -> String {
        let nsError = error as NSError
        if !CGPreflightScreenCaptureAccess()
            || (nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue) {
            return "缺少「屏幕录制」权限：请到 系统设置 → 隐私与安全性 → 屏幕录制 开启本应用（若更新过应用请先点「-」移除旧条目），然后完全退出并重启应用。"
        }
        return error.localizedDescription
    }

    // MARK: - 内部提取

    private static func extractTargets(
        from content: SCShareableContent,
        includeSelf: Bool
    ) -> (windows: [WindowTarget], apps: [ApplicationTarget]) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let windows = extractWindows(
            from: content,
            requireLayerZero: true,
            includeSelf: includeSelf,
            selfPID: selfPID
        )

        var displayByID: [CGDirectDisplayID: SCDisplay] = [:]
        for d in content.displays {
            displayByID[d.displayID] = d
        }
        let fallbackDisplay = displayByID[CGMainDisplayID()] ?? content.displays.first

        // 按窗口首次出现顺序分组，保留前后层叠顺序
        var appOrder: [pid_t] = []
        var grouped: [pid_t: [WindowTarget]] = [:]
        for w in windows {
            if grouped[w.pid] == nil {
                appOrder.append(w.pid)
                grouped[w.pid] = []
            }
            grouped[w.pid]?.append(w)
        }

        var apps: [ApplicationTarget] = []
        var seenPIDs = Set<pid_t>()

        // 1) 优先列出有可用窗口的应用
        for pid in appOrder {
            guard let appWindows = grouped[pid],
                  let first = appWindows.first,
                  let scApp = first.scWindow.owningApplication else { continue }
            // 主窗口优先选当前在屏且非台前调度缩略图的最大窗口，否则选面积最大的窗口
            let onScreenNormal = appWindows.filter { $0.isOnScreen && !$0.isStageManagerThumbnail }
            let primaryCandidates = onScreenNormal.isEmpty ? appWindows : onScreenNormal
            let primary = primaryCandidates.max {
                ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height)
            } ?? first
            guard let scDisplay = displayByID[primary.displayID] ?? fallbackDisplay else { continue }
            seenPIDs.insert(pid)
            apps.append(ApplicationTarget(
                pid: pid,
                appName: first.appName,
                localizedAppName: first.localizedAppName,
                bundleIdentifier: first.bundleIdentifier,
                windowCount: appWindows.count,
                displayID: scDisplay.displayID,
                scApplication: scApp,
                scDisplay: scDisplay,
                primaryWindow: primary
            ))
        }

        // 2) 补齐其余运行中的常规 GUI 应用（如处于台前调度其他组、其他 Space 或暂时无可见窗口的应用）
        if let fallbackDisplay {
            let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            let regularPIDs = Set(regularApps.map { $0.processIdentifier })
            var extraApps: [ApplicationTarget] = []
            for scApp in content.applications {
                let pid = scApp.processID
                guard !seenPIDs.contains(pid),
                      regularPIDs.contains(pid) else { continue }
                if !includeSelf && pid == selfPID { continue }
                if excludedBundleIDs.contains(scApp.bundleIdentifier) { continue }
                let localizedName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? scApp.applicationName
                let resolvedAppName = scApp.applicationName.isEmpty ? localizedName : scApp.applicationName
                guard !resolvedAppName.isEmpty else { continue }
                seenPIDs.insert(pid)
                extraApps.append(ApplicationTarget(
                    pid: pid,
                    appName: resolvedAppName,
                    localizedAppName: localizedName,
                    bundleIdentifier: scApp.bundleIdentifier,
                    windowCount: 0,
                    displayID: fallbackDisplay.displayID,
                    scApplication: scApp,
                    scDisplay: fallbackDisplay,
                    primaryWindow: nil
                ))
            }
            extraApps.sort {
                $0.displayAppName.localizedCaseInsensitiveCompare($1.displayAppName) == .orderedAscending
            }
            apps.append(contentsOf: extraApps)
        }

        return (windows, apps)
    }

    private struct OffscreenRectKey: Hashable {
        let pid: pid_t
        let x: Int
        let y: Int
        let w: Int
        let h: Int
    }

    private static func extractWindows(
        from content: SCShareableContent,
        requireLayerZero: Bool,
        includeSelf: Bool = true,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        onlyPID: pid_t? = nil
    ) -> [WindowTarget] {
        let primaryDisplay = content.displays.first { $0.displayID == CGMainDisplayID() }
            ?? content.displays.first

        var seenUntitledOffscreen = Set<OffscreenRectKey>()
        var result: [WindowTarget] = []

        for scWindow in content.windows {
            guard scWindow.frame.width >= 80, scWindow.frame.height >= 60 else { continue }
            if requireLayerZero {
                guard scWindow.windowLayer == 0 else { continue }
                if #available(macOS 13.1, *) {
                    guard scWindow.isOnScreen || scWindow.isActive else { continue }
                }
                if !scWindow.isOnScreen && scWindow.frame.height < 120 { continue }
            }
            guard let app = scWindow.owningApplication else { continue }
            if let onlyPID {
                guard app.processID == onlyPID else { continue }
            } else {
                guard !app.applicationName.isEmpty else { continue }
                if !includeSelf && app.processID == selfPID { continue }
                if excludedBundleIDs.contains(app.bundleIdentifier) { continue }
            }

            let trimmedTitle = (scWindow.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            // 对离屏且无标题、尺寸位置完全重复的辅助/幽灵窗口去重（如部分应用存在数十个相同离屏面）
            if requireLayerZero && !scWindow.isOnScreen && trimmedTitle.isEmpty {
                let key = OffscreenRectKey(
                    pid: app.processID,
                    x: Int(round(scWindow.frame.origin.x)),
                    y: Int(round(scWindow.frame.origin.y)),
                    w: Int(round(scWindow.frame.size.width)),
                    h: Int(round(scWindow.frame.size.height))
                )
                guard seenUntitledOffscreen.insert(key).inserted else { continue }
            }

            let center = CGPoint(x: scWindow.frame.midX, y: scWindow.frame.midY)
            let matchedDisplay = content.displays.first { $0.frame.contains(center) } ?? primaryDisplay
            let displayID = matchedDisplay?.displayID ?? CGMainDisplayID()
            let localizedName = NSRunningApplication(processIdentifier: app.processID)?.localizedName
                ?? app.applicationName

            result.append(WindowTarget(
                windowID: scWindow.windowID,
                title: trimmedTitle,
                appName: app.applicationName.isEmpty ? "当前应用" : app.applicationName,
                localizedAppName: localizedName,
                bundleIdentifier: app.bundleIdentifier,
                pid: app.processID,
                frame: scWindow.frame,
                displayID: displayID,
                isOnScreen: scWindow.isOnScreen,
                scWindow: scWindow
            ))
        }

        // 稳定排序：当前屏幕上非台前调度缩略图窗口排在最前，其余保持原顺序
        if requireLayerZero {
            var front: [WindowTarget] = []
            var others: [WindowTarget] = []
            for w in result {
                if w.isOnScreen && !w.isStageManagerThumbnail {
                    front.append(w)
                } else {
                    others.append(w)
                }
            }
            return front + others
        }
        return result
    }
}
