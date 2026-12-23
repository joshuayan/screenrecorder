import Foundation

/// 录像 / 截图的输出位置与命名。
enum OutputStore {

    /// 默认保存目录：~/Movies/ScreenRecorder/
    static let folder: URL = {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let dir = movies.appendingPathComponent("ScreenRecorder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    /// 生成不冲突的输出文件 URL，如 Screen_2026-09-27_15-04-05.mov
    static func uniqueURL(prefix: String, ext: String) -> URL {
        let base = "\(prefix)_\(timestamp())"
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base)-\(index).\(ext)")
            index += 1
        }
        return url
    }
}

/// 秒表文本，如 "05:32" / "1:02:03"
func elapsedText(since date: Date) -> String {
    let total = max(0, Int(Date().timeIntervalSince(date)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}
