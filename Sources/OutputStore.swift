import Foundation

/// 录像 / 截图 / 音频的输出位置与命名。
enum OutputStore {

    enum MediaKind: String, CaseIterable {
        case screenshot
        case video
        case audio

        var defaultsKey: String {
            switch self {
            case .screenshot: return "ScreenRecorder.screenshotFolder"
            case .video: return "ScreenRecorder.videoFolder"
            case .audio: return "ScreenRecorder.audioFolder"
            }
        }

        var displayName: String {
            switch self {
            case .screenshot: return "截图"
            case .video: return "视频"
            case .audio: return "音频"
            }
        }
    }

    /// 默认保存目录：~/Movies/ScreenRecorder/
    static let defaultFolder: URL = {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        let dir = movies.appendingPathComponent("ScreenRecorder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 兼容属性：默认返回当前视频保存目录。
    static var folder: URL {
        folder(for: .video)
    }

    static func customPath(for kind: MediaKind) -> String {
        (UserDefaults.standard.string(forKey: kind.defaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setCustomPath(_ path: String, for kind: MediaKind) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: kind.defaultsKey)
            return
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        let defaultNorm = defaultFolder.standardizedFileURL.path
        if normalized == defaultNorm {
            UserDefaults.standard.removeObject(forKey: kind.defaultsKey)
        } else {
            UserDefaults.standard.set(expanded, forKey: kind.defaultsKey)
        }
    }

    static func resetAllFolders() {
        for kind in MediaKind.allCases {
            UserDefaults.standard.removeObject(forKey: kind.defaultsKey)
        }
    }

    /// 获取指定类别实际生效的保存目录（自定义目录不可创建/不可写时自动回退默认目录）。
    static func folder(for kind: MediaKind) -> URL {
        let raw = customPath(for: kind)
        if !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
                if fm.fileExists(atPath: url.path, isDirectory: &isDir),
                   isDir.boolValue,
                   fm.isWritableFile(atPath: url.path) {
                    return url
                }
            } catch {
                NSLog("自定义\(kind.displayName)目录不可用，回退默认目录: \(error.localizedDescription)")
            }
        }
        try? FileManager.default.createDirectory(at: defaultFolder, withIntermediateDirectories: true)
        return defaultFolder
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    /// 生成不冲突的输出文件 URL，如 Screen_2026-09-27_15-04-05.mov
    static func uniqueURL(prefix: String, ext: String, kind: MediaKind = .video) -> URL {
        let targetDir = folder(for: kind)
        let base = "\(prefix)_\(timestamp())"
        var url = targetDir.appendingPathComponent("\(base).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = targetDir.appendingPathComponent("\(base)-\(index).\(ext)")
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
