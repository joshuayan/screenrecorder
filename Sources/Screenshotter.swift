import AppKit

/// 截图：CGWindowListCreateImage 抓取屏幕合成内容（含 Retina @2x），存为 PNG。
enum Screenshotter {

    /// 最近一次截图的 CGImage（仅供自检分析像素用）
    private(set) static var lastImage: CGImage?

    /// - Parameter region: AppKit 全局坐标矩形；nil = 鼠标所在屏幕整屏
    /// - Returns: 保存后的 PNG 文件 URL
    @discardableResult
    static func capture(region: NSRect?) -> URL? {
        let nsRect: NSRect
        if let region {
            nsRect = region
        } else if let screen = ScreenGeometry.screenAtMouse() {
            nsRect = screen.frame
        } else {
            return nil
        }
        let cgRect = ScreenGeometry.cgGlobalRect(from: nsRect)
        guard let image = CGWindowListCreateImage(cgRect,
                                                  [.optionOnScreenOnly],
                                                  kCGNullWindowID,
                                                  [.bestResolution]) else { return nil }
        return save(cgImage: image)
    }

    /// 截取指定窗口（不依赖屏幕遮挡关系），存为 PNG。
    @discardableResult
    static func captureWindow(windowID: CGWindowID) -> URL? {
        guard let image = CGWindowListCreateImage(.null,
                                                  [.optionIncludingWindow],
                                                  windowID,
                                                  [.boundsIgnoreFraming, .bestResolution]) else { return nil }
        return save(cgImage: image)
    }

    /// 将已捕获的 CGImage 保存为 Retina PNG，并更新 lastImage。
    @discardableResult
    static func save(cgImage image: CGImage) -> URL? {
        lastImage = image

        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let url = OutputStore.uniqueURL(prefix: "Shot", ext: "png", kind: .screenshot)
        do {
            try data.write(to: url)
            return url
        } catch {
            NSLog("截图写入失败: \(error.localizedDescription)")
            return nil
        }
    }
}
