import AppKit
import CoreGraphics

/// 屏幕坐标换算工具。
///
/// 本项目涉及三套坐标系：
/// 1. AppKit 全局坐标：原点在主屏左下角，y 向上（NSScreen.frame / NSWindow.convertToScreen 的结果）。
/// 2. CG 全局坐标（CGWindowListCreateImage 使用）：原点在主屏左上角，y 向下，单位 pt。
/// 3. AVCaptureScreenInput.cropRect：显示器局部坐标，原点在该显示器左下角，单位 pt
///    （见 SDK 头文件 AVCaptureInput.h: "The origin (0,0) is the bottom-left corner of the screen."）。
enum ScreenGeometry {

    /// CGDirectDisplayID → NSScreen
    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }
    }

    /// NSScreen → CGDirectDisplayID
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            ?? CGMainDisplayID()
    }

    /// 鼠标当前所在的屏幕
    static func screenAtMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// 包含某个矩形的屏幕（取矩形中点判断）
    static func screenContaining(_ rect: NSRect) -> NSScreen {
        let mid = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { NSMouseInRect(mid, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    /// AppKit 全局矩形 → AVCaptureScreenInput.cropRect（显示器局部，原点左下，pt）
    static func captureCropRect(for region: NSRect, display: CGDirectDisplayID) -> CGRect {
        let frame = screen(for: display)?.frame
            ?? NSScreen.main?.frame
            ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        return CGRect(x: region.minX - frame.minX,
                      y: region.minY - frame.minY,
                      width: region.width,
                      height: region.height)
    }

    /// AppKit 全局矩形 → CG 全局矩形（CGWindowListCreateImage 使用，原点左上，pt）
    static func cgGlobalRect(from nsRect: NSRect) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        var r = NSRectToCGRect(nsRect)
        r.origin.y = primaryHeight - nsRect.maxY
        return r
    }
}
