import AVFoundation
import AppKit

/// 端到端语音自检：在**应用自身进程内**录一段短视频，检查成片是否真的带非静音音轨。
///
/// 为什么必须跑在 App 进程里：macOS 的 TCC 按「责任进程」判定权限，
/// 从终端直接执行二进制时责任进程是终端，读到的授权状态与应用实例不一致
/// （实测同一构建：CLI 报「未决定」，GUI 实例已授权）。只有经 LaunchServices
/// 启动的实例才与用户实际使用时的状态一致。
///
/// 与真实录制共用 `RecorderController` 的全部链路：
/// 屏幕 + 麦克风 → AVCaptureVideoDataOutput / AVCaptureAudioDataOutput → AVAssetWriter(H.264/AAC)。
enum VoiceCheck {

    struct Result {
        let ok: Bool
        let summary: String
    }

    /// - Parameter log: 过程输出（CLI 模式写 stdout，UI 模式写状态栏）
    static func run(log: @escaping (String) -> Void) -> Result {
        let r = RecorderController.shared
        r.probeAudio()
        log("麦克风授权: \(r.micAuthorized ? "已允许" : "未允许") · 设备存在: \(r.micExists)")

        guard r.micExists else {
            return Result(ok: false, summary: "未检测到麦克风输入设备")
        }
        guard r.micAuthorized else {
            return Result(ok: false,
                          summary: "麦克风未授权，请点「🎙 申请麦克风权限」或到系统设置手动开启")
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return Result(ok: false, summary: "未找到可用显示器")
        }

        let previousMicWanted = r.micWanted
        r.micWanted = true
        var done = false, url: URL?, err: Error?
        r.onFinish = { u, e in url = u; err = e; done = true }
        r.onStateChange = nil

        if let e = r.start(display: ScreenGeometry.displayID(of: screen), region: nil) {
            r.micWanted = previousMicWanted
            r.onFinish = nil
            return Result(ok: false, summary: "启动录制失败：\(e)")
        }
        log("录制中（3.5 秒，请对着麦克风说话）…")

        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        r.stop()
        let wait = Date().addingTimeInterval(20)
        while !done && Date() < wait {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        r.micWanted = previousMicWanted

        guard let url, err == nil else {
            return Result(ok: false, summary: "录制失败：\(err?.localizedDescription ?? "-")")
        }
        log("输出：\(url.lastPathComponent)")

        // 音轨存在性
        let asset = AVURLAsset(url: url)
        var trackCount = 0
        let sem = DispatchSemaphore(value: 0)
        Task {
            trackCount = (try? await asset.loadTracks(withMediaType: .audio).count) ?? 0
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)

        guard trackCount >= 1 else {
            return Result(ok: false, summary: "成片没有音轨")
        }
        log("✅ 含音频轨（\(trackCount) 条）")

        // 能量：区分「有声音」与「一条静音轨」
        do {
            let f = try AVAudioFile(forReading: url)
            let fmt = f.processingFormat
            let total = AVAudioFrameCount(f.length)
            guard total > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total) else {
                return Result(ok: false, summary: "音轨解码为空")
            }
            try f.read(into: pcm)
            var peak: Float = 0
            var sum: Double = 0
            var n = 0
            if let chs = pcm.floatChannelData {
                for c in 0..<Int(fmt.channelCount) {
                    for i in 0..<Int(pcm.frameLength) {
                        let v = abs(chs[c][i])
                        peak = max(peak, v)
                        sum += Double(v) * Double(v)
                        n += 1
                    }
                }
            }
            let rms = n > 0 ? (sum / Double(n)).squareRoot() : 0
            let seconds = Double(total) / fmt.sampleRate
            log(String(format: "时长 %.2fs · 采样率 %.0fHz · 峰值 %.4f · RMS %.5f",
                        seconds, fmt.sampleRate, peak, rms))
            guard peak >= 0.0005 else {
                return Result(ok: false,
                              summary: "音轨全静音（峰值 \(String(format: "%.5f", peak))）——请确认录制时对着麦克风说话")
            }
            return Result(ok: true,
                          summary: String(format: "语音自检通过：%.2fs，峰值 %.4f，RMS %.5f",
                                          seconds, peak, rms))
        } catch {
            return Result(ok: false, summary: "音轨解码失败：\(error.localizedDescription)")
        }
    }
}
