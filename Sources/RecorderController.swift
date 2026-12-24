import AVFoundation
import Cocoa
import CoreImage
import CoreMedia
import QuartzCore
import ScreenCaptureKit

enum RecorderError: LocalizedError {
    case noFrames
    case noAudio
    case writeFailed
    case noScreenPermission
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noFrames:
            return CGPreflightScreenCaptureAccess()
                ? "未捕获到任何画面：画面区域长时间静止且未收到首帧，请重试"
                : "缺少「屏幕录制」权限：请在控制面板点击「申请屏幕录制权限」，或到 系统设置 → 隐私与安全性 → 屏幕录制 开启后重启应用"
        case .noAudio:
            return "未捕获到任何音频数据：请检查录音设备连接与麦克风权限"
        case .writeFailed: return "录像写入失败"
        case .noScreenPermission:
            return "缺少「屏幕录制」权限：请在控制面板点击「申请屏幕录制权限」"
        case .captureFailed(let message):
            return message
        }
    }
}

struct AudioInputDevice: Equatable {
    let id: String
    let name: String
    let isDefault: Bool
}

/// 录制控制器（引擎 v2 + ScreenCaptureKit 应用/窗口录制）
///
/// - 全屏 / 区域录制：AVCaptureScreenInput（全屏或 cropRect 区域，含鼠标与点击高亮）
/// - 应用 / 窗口录制：ScreenCaptureKit SCStream（独立窗口或指定应用，不受遮挡影响）
/// - 音频：可选麦克风（AAC）
/// - 编码：AVAssetWriter（H.264 + AAC，.mov）
///
/// 之所以不用 AVCaptureMovieFileOutput：屏幕采集只在画面变化时产出帧，
/// 静止画面会导致影片时间轴大幅缩水（实测录 2.4s 只剩 1.1s）。改为自行写 AVAssetWriter 后，
/// 由补帧定时器在画面静止超过 0.5s 时克隆上一帧续时间轴，保证影片时长 = 真实时长。
final class RecorderController: NSObject,
                                AVCaptureVideoDataOutputSampleBufferDelegate,
                                AVCaptureAudioDataOutputSampleBufferDelegate,
                                SCStreamOutput,
                                SCStreamDelegate {
    static let shared = RecorderController()

    let session = AVCaptureSession()

    private let videoQueue = DispatchQueue(label: "screenrecorder.video")
    private let audioQueue = DispatchQueue(label: "screenrecorder.audio")

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var padTimer: DispatchSourceTimer?

    private var lastVideoSample: CMSampleBuffer?
    private var lastVideoPTS = CMTime.invalid
    private var legacySessionStartPTS = CMTime.invalid
    private var audioConfigured = false
    private var micInSession = false
    private var outputURL = URL(fileURLWithPath: "/dev/null")

    // ScreenCaptureKit 专属状态（全部读写序列化于 videoQueue）
    private static let scBackgroundColor = CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
    private var scStream: SCStream?
    /// 全屏/区域录制时的轻量伴随音频流（仅捕获系统声音）
    private var companionAudioStream: SCStream?
    private var audioMixer: AudioMixer?
    private var systemAudioInSession = false
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var lastPixelBuffer: CVPixelBuffer?
    private var scSessionStartPTS = CMTime.invalid
    private var isUsingScreenCaptureKit = false
    private var isAudioOnlySession = false
    private var audioOnlyStartPTS = CMTime.invalid
    private var finishScheduled = false

    private(set) var isStarting = false
    private(set) var isRecording = false
    private(set) var isStopping = false          // 已调用 stop，等待文件落盘
    private(set) var startedAt: Date?
    /// 当前录制目标（全屏 / 区域 / 应用窗口 / 整个应用）
    private(set) var recordingTarget: CaptureTarget?
    /// 当前录制的区域（AppKit 全局坐标）；nil = 整屏或应用/窗口
    private(set) var recordingRegion: NSRect?
    /// 当前录制显示器的完整 frame（AppKit 全局坐标）
    private(set) var recordingDisplayFrame = NSRect.zero
    /// 最近一次录制是否包含麦克风音轨
    private(set) var micActiveInLastSession = false
    /// 最近一次录制是否包含系统声音
    private(set) var systemAudioActiveInLastSession = false
    /// 最近一次录制的附加说明（例如目标窗口关闭导致自动保存）
    private(set) var lastStopNote: String?

    private static let showCursorKey = "ScreenRecorder.showCursor"
    private static let micWantedKey = "ScreenRecorder.micWanted"
    private static let systemAudioWantedKey = "ScreenRecorder.systemAudioWanted"
    private static let micVolumeKey = "ScreenRecorder.micVolume"
    private static let systemAudioVolumeKey = "ScreenRecorder.systemAudioVolume"
    private static let selectedMicDeviceIDKey = "ScreenRecorder.selectedMicDeviceID"

    /// 用户偏好：指定录音设备 uniqueID（空字符串 = 跟随系统默认，持久化）
    var selectedMicDeviceID: String = UserDefaults.standard.string(forKey: selectedMicDeviceIDKey) ?? "" {
        didSet {
            let trimmed = selectedMicDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != selectedMicDeviceID { selectedMicDeviceID = trimmed; return }
            UserDefaults.standard.set(trimmed, forKey: Self.selectedMicDeviceIDKey)
        }
    }

    /// 用户偏好：是否录制语音（持久化，默认开启）
    var micWanted: Bool = {
        if UserDefaults.standard.object(forKey: micWantedKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: micWantedKey)
    }() {
        didSet {
            UserDefaults.standard.set(micWanted, forKey: Self.micWantedKey)
        }
    }
    /// 用户偏好：是否录制系统/应用声音（持久化，默认开启）
    var systemAudioWanted: Bool = {
        if UserDefaults.standard.object(forKey: systemAudioWantedKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: systemAudioWantedKey)
    }() {
        didSet {
            UserDefaults.standard.set(systemAudioWanted, forKey: Self.systemAudioWantedKey)
        }
    }
    /// 混音音量：麦克风（0.0...1.0，录制中可实时调整）
    var micVolume: Float = {
        if UserDefaults.standard.object(forKey: micVolumeKey) == nil { return 1.0 }
        return max(0, min(1, UserDefaults.standard.float(forKey: micVolumeKey)))
    }() {
        didSet {
            let clamped = max(0, min(1, micVolume))
            if clamped != micVolume { micVolume = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.micVolumeKey)
            videoQueue.async { [weak self] in
                self?.audioMixer?.micGain = clamped
            }
        }
    }
    /// 混音音量：系统声音（0.0...1.0，录制中可实时调整）
    var systemAudioVolume: Float = {
        if UserDefaults.standard.object(forKey: systemAudioVolumeKey) == nil { return 0.85 }
        return max(0, min(1, UserDefaults.standard.float(forKey: systemAudioVolumeKey)))
    }() {
        didSet {
            let clamped = max(0, min(1, systemAudioVolume))
            if clamped != systemAudioVolume { systemAudioVolume = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.systemAudioVolumeKey)
            videoQueue.async { [weak self] in
                self?.audioMixer?.systemGain = clamped
            }
        }
    }

    var plannedAudioSummary: String {
        switch (micWillBeUsed, systemAudioWanted) {
        case (true, true): return "混音（麦克风+系统声）"
        case (true, false): return "仅麦克风"
        case (false, true): return "仅系统声"
        case (false, false): return "仅画面"
        }
    }

    var lastSessionAudioSummary: String {
        switch (micActiveInLastSession, systemAudioActiveInLastSession) {
        case (true, true): return "混音（麦克风+系统声）"
        case (true, false): return "仅麦克风"
        case (false, true): return "仅系统声"
        case (false, false): return "仅画面"
        }
    }
    /// 用户偏好：是否录制鼠标指针与点击轨迹（持久化）
    var showCursor: Bool = {
        if UserDefaults.standard.object(forKey: showCursorKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: showCursorKey)
    }() {
        didSet {
            UserDefaults.standard.set(showCursor, forKey: Self.showCursorKey)
        }
    }
    private(set) var micExists = false
    private(set) var micAuthorized = false

    var onStateChange: (() -> Void)?
    var onFinish: ((URL, Error?) -> Void)?
    /// 一次性回调（用于退出前安全落盘）
    var onFinishOnce: ((URL?, Error?) -> Void)?

    // MARK: - 麦克风与录音设备

    /// 枚举当前可用的音频输入设备（系统默认设备排在首位）。
    func availableAudioInputDevices() -> [AudioInputDevice] {
        let deviceTypes: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            deviceTypes = [.microphone, .external]
        } else {
            deviceTypes = [.builtInMicrophone, .externalUnknown]
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .audio,
            position: .unspecified
        )
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        var items = discovery.devices.map { d in
            AudioInputDevice(id: d.uniqueID, name: d.localizedName, isDefault: d.uniqueID == defaultID)
        }
        items.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return items
    }

    /// 解析当前生效的麦克风设备；若指定设备已拔出则自动回退到系统默认设备。
    func resolveSelectedMicDevice() -> AVCaptureDevice? {
        if !selectedMicDeviceID.isEmpty {
            let deviceTypes: [AVCaptureDevice.DeviceType]
            if #available(macOS 14.0, *) {
                deviceTypes = [.microphone, .external]
            } else {
                deviceTypes = [.builtInMicrophone, .externalUnknown]
            }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: deviceTypes,
                mediaType: .audio,
                position: .unspecified
            )
            if let matched = discovery.devices.first(where: { $0.uniqueID == selectedMicDeviceID }) {
                return matched
            }
        }
        return AVCaptureDevice.default(for: .audio)
    }

    var activeMicDeviceName: String {
        resolveSelectedMicDevice()?.localizedName ?? ""
    }

    /// 查询麦克风并（必要时）触发一次系统授权弹窗。仅 App 正常启动时调用；
    /// 自检模式不调用，避免无人值守时卡在弹窗。
    func probeAudio() {
        micExists = !availableAudioInputDevices().isEmpty || (AVCaptureDevice.default(for: .audio) != nil)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micAuthorized = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.micAuthorized = granted
                    self?.onStateChange?()
                }
            }
        default:
            micAuthorized = false
        }
    }

    /// 无弹窗刷新麦克风设备与授权状态（如从系统设置返回时调用）。
    func refreshMicStatus() {
        micExists = !availableAudioInputDevices().isEmpty || (AVCaptureDevice.default(for: .audio) != nil)
        micAuthorized = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    }

    var micWillBeUsed: Bool { micWanted && micExists && micAuthorized }

    // MARK: - 屏幕录制权限

    /// 屏幕录制是否已授权。CGPreflightScreenCaptureAccess 反映的是**当前责任进程**
    /// 的授权：命令行直启时责任进程是终端，拿到的是终端的授权；经 LaunchServices
    /// 启动时责任进程是本应用，才是应用自己的授权。二者可以不一致。
    var screenAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// 主动申请屏幕录制权限。macOS 不会因为 AVCaptureScreenInput 取不到帧就自动弹窗，
    /// 必须显式调用 CGRequestScreenCaptureAccess 才会出现系统对话框。
    /// 未申请过就录制，只会得到一句「未捕获到任何画面」，用户完全无从下手。
    func requestScreenAccess() {
        guard !screenAuthorized else { return }
        if CGRequestScreenCaptureAccess() {
            // 系统已授权（或本进程本就具备），延迟回报让状态先落到界面上
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.onStateChange?()
            }
        } else {
            onStateChange?()
        }
    }

    /// 主动申请麦克风权限。菜单栏应用启动时通常不在前台，macOS 会吞掉
    /// 首次 requestAccess 的弹窗，用户遂永远看不到授权入口；
    /// 由控制面板按钮在用户主动点击时发起，弹窗才能真正显示。
    /// 若用户此前已拒绝，系统不会再弹窗，需引导到系统设置开启。
    func requestMicAccess() {
        guard !micAuthorized else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                self?.micAuthorized = granted
                self?.onStateChange?()
            }
        }
    }

    /// 计算 H.264 编码所需的偶像素宽高（上限 maxDimension，保留宽高比）。
    static func computePixelDimensions(
        logicalSize: CGSize,
        scale: CGFloat,
        maxDimension: Int = 4096
    ) -> (width: Int, height: Int) {
        var w = max(16.0, round(Double(logicalSize.width * scale)))
        var h = max(16.0, round(Double(logicalSize.height * scale)))
        let maxSide = max(w, h)
        if maxSide > Double(maxDimension) {
            let ratio = Double(maxDimension) / maxSide
            w = round(w * ratio)
            h = round(h * ratio)
        }
        let evenW = max(16, Int(w) & ~1)
        let evenH = max(16, Int(h) & ~1)
        return (evenW, evenH)
    }

    // MARK: - 开始 / 停止

    /// 统一录制入口：
    /// - 全屏 / 区域：AVCaptureScreenInput（开启系统声时叠加轻量 SCStream 伴随音频流并实时混音）
    /// - 应用 / 窗口：ScreenCaptureKit SCStream（视频 + 可选系统声 + 可选麦克风实时混音）
    func start(target: CaptureTarget, completion: @escaping (String?) -> Void) {
        switch target {
        case .display(let displayID):
            if systemAudioWanted {
                startDisplayWithSystemAudio(display: displayID, region: nil, completion: completion)
            } else {
                completion(start(display: displayID, region: nil))
            }
        case .region(let displayID, let rect):
            if systemAudioWanted {
                startDisplayWithSystemAudio(display: displayID, region: rect, completion: completion)
            } else {
                completion(start(display: displayID, region: rect))
            }
        case .window, .application:
            startScreenCaptureKit(target: target, completion: completion)
        case .audioOnly:
            startAudioOnly(completion: completion)
        }
    }

    /// 只录音（.m4a，48kHz 立体声 192kbps AAC）：
    /// - 仅麦克风：无需屏幕录制权限，直接使用选中的录音设备
    /// - 含系统声音：叠加轻量 ScreenCaptureKit 伴随音频流并实时混音
    func startAudioOnly(completion: @escaping (String?) -> Void) {
        guard !isRecording && !isStopping && !isStarting else {
            completion("已在录制中或正在保存")
            return
        }
        let wantMic = micWanted
        let wantSys = systemAudioWanted
        guard wantMic || wantSys else {
            completion("请先开启「麦克风」或「系统声音」开关后再开始录音")
            return
        }
        if wantMic && !wantSys {
            refreshMicStatus()
            if !micExists {
                completion("未检测到可用录音设备，请连接麦克风或开启「系统声音」")
                return
            }
            if !micAuthorized {
                completion("缺少「麦克风」权限：请点击「申请麦克风权限」或在系统设置中开启")
                return
            }
            completion(startAudioOnlySession(companionAudio: nil))
            return
        }

        // 含系统声音时创建一个 64×64@1fps 的轻量伴随音频流
        isStarting = true
        onStateChange?()

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.isStarting = false
                    self.onStateChange?()
                    completion(AppWindowCatalog.friendlyErrorMessage(for: error))
                    return
                }
                let scDisplay = content?.displays.first { $0.displayID == CGMainDisplayID() }
                    ?? content?.displays.first
                guard let scDisplay else {
                    self.isStarting = false
                    self.onStateChange?()
                    completion("未找到可用显示器以捕获系统声音")
                    return
                }

                let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = 64
                cfg.height = 64
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = Int(AudioMixer.sampleRate)
                cfg.channelCount = AudioMixer.channelCount

                let audioStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                do {
                    try audioStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.videoQueue)
                } catch {
                    self.isStarting = false
                    self.onStateChange?()
                    completion(AppWindowCatalog.friendlyErrorMessage(for: error))
                    return
                }

                self.isStarting = false
                if let err = self.startAudioOnlySession(companionAudio: audioStream) {
                    completion(err)
                    return
                }
                self.isRecording = false
                self.isStarting = true
                self.onStateChange?()

                audioStream.startCapture { [weak self] startErr in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if let startErr {
                            self.cleanup()
                            self.isStarting = false
                            self.onStateChange?()
                            completion(AppWindowCatalog.friendlyErrorMessage(for: startErr))
                            return
                        }
                        if self.micInSession {
                            self.session.startRunning()
                        }
                        self.startPaddingTimer()
                        self.isStarting = false
                        self.isRecording = true
                        self.isStopping = false
                        self.startedAt = Date()
                        self.onStateChange?()
                        completion(nil)
                    }
                }
            }
        }
    }

    private func startAudioOnlySession(companionAudio: SCStream?) -> String? {
        guard !isRecording && !isStopping && !isStarting else { return "已在录制中" }

        lastStopNote = nil
        isUsingScreenCaptureKit = false
        isAudioOnlySession = true
        audioOnlyStartPTS = .invalid
        finishScheduled = false
        scStream = nil
        companionAudioStream = companionAudio
        systemAudioInSession = (companionAudio != nil)
        pixelBufferAdaptor = nil
        lastPixelBuffer = nil
        scSessionStartPTS = .invalid
        lastVideoSample = nil
        lastVideoPTS = .invalid
        legacySessionStartPTS = .invalid

        outputURL = OutputStore.uniqueURL(prefix: "Audio", ext: "m4a", kind: .audio)
        guard let newWriter = try? AVAssetWriter(outputURL: outputURL, fileType: .m4a) else {
            companionAudioStream = nil
            systemAudioInSession = false
            isAudioOnlySession = false
            return "无法创建录音文件（检查磁盘与写入权限）"
        }
        writer = newWriter
        videoInput = nil
        audioInput = nil
        audioConfigured = false
        audioMixer = nil

        session.beginConfiguration()
        for existing in session.inputs { session.removeInput(existing) }
        for existing in session.outputs { session.removeOutput(existing) }

        micInSession = false
        if micWillBeUsed,
           let mic = resolveSelectedMicDevice(),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            let audioOut = AVCaptureAudioDataOutput()
            audioOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(audioOut) {
                session.addInput(micInput)
                session.addOutput(audioOut)
                micInSession = true
            }
        }
        session.commitConfiguration()

        guard micInSession || systemAudioInSession else {
            companionAudioStream = nil
            systemAudioInSession = false
            isAudioOnlySession = false
            writer = nil
            return "无法打开所选录音设备，请检查设备连接或重试"
        }

        let mixedInput = AudioMixer.makeOutputWriterInput()
        guard newWriter.canAdd(mixedInput) else {
            companionAudioStream = nil
            systemAudioInSession = false
            isAudioOnlySession = false
            writer = nil
            return "无法配置音频编码器"
        }
        newWriter.add(mixedInput)
        audioInput = mixedInput
        audioMixer = AudioMixer(micGain: micVolume, systemGain: systemAudioVolume)
        audioConfigured = true

        let devName = micInSession ? activeMicDeviceName : ""
        recordingTarget = .audioOnly(deviceName: devName)
        recordingRegion = nil
        recordingDisplayFrame = .zero

        if companionAudio == nil {
            session.startRunning()
            startPaddingTimer()
            startedAt = Date()
        }

        isRecording = true
        isStopping = false
        onStateChange?()
        return nil
    }

    private func startDisplayWithSystemAudio(
        display: CGDirectDisplayID,
        region: NSRect?,
        completion: @escaping (String?) -> Void
    ) {
        guard !isRecording && !isStopping && !isStarting else {
            completion("已在录制中或正在保存")
            return
        }
        isStarting = true
        onStateChange?()

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.isStarting = false
                    self.onStateChange?()
                    completion(AppWindowCatalog.friendlyErrorMessage(for: error))
                    return
                }
                let scDisplay = content?.displays.first { $0.displayID == display }
                    ?? content?.displays.first { $0.displayID == CGMainDisplayID() }
                    ?? content?.displays.first
                guard let scDisplay else {
                    self.isStarting = false
                    self.onStateChange?()
                    completion("未找到可用显示器以捕获系统声音")
                    return
                }

                let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = 64
                cfg.height = 64
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
                cfg.sampleRate = Int(AudioMixer.sampleRate)
                cfg.channelCount = AudioMixer.channelCount

                let audioStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                do {
                    try audioStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.videoQueue)
                } catch {
                    self.isStarting = false
                    self.onStateChange?()
                    completion(AppWindowCatalog.friendlyErrorMessage(for: error))
                    return
                }

                // 准备采集会话与混音器（先启动伴随音频流，再开启视频写入）
                self.isStarting = false
                if let err = self.start(display: display, region: region, companionAudio: audioStream) {
                    completion(err)
                    return
                }
                self.isRecording = false
                self.isStarting = true
                self.onStateChange?()

                audioStream.startCapture { [weak self] startErr in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if let startErr {
                            self.cleanup()
                            self.isStarting = false
                            self.onStateChange?()
                            completion(AppWindowCatalog.friendlyErrorMessage(for: startErr))
                            return
                        }
                        self.session.startRunning()
                        self.startPaddingTimer()
                        self.isStarting = false
                        self.isRecording = true
                        self.isStopping = false
                        self.startedAt = Date()
                        self.onStateChange?()
                        completion(nil)
                    }
                }
            }
        }
    }

    /// 开始录制。成功返回 nil，失败返回用户可读的错误信息。
    /// - Parameters:
    ///   - display: 目标显示器
    ///   - region: 录制区域（AppKit 全局坐标，须落在该显示器上）；nil = 整屏
    func start(display: CGDirectDisplayID, region: NSRect?) -> String? {
        start(display: display, region: region, companionAudio: nil)
    }

    private func start(display: CGDirectDisplayID, region: NSRect?, companionAudio: SCStream?) -> String? {
        guard !isRecording && !isStopping && !isStarting else { return "已在录制中" }
        guard let input = AVCaptureScreenInput(displayID: display) else {
            return "无法创建屏幕输入（可能缺少「屏幕录制」权限，或该显示器不可用）"
        }

        lastStopNote = nil
        isUsingScreenCaptureKit = false
        finishScheduled = false
        scStream = nil
        companionAudioStream = companionAudio
        systemAudioInSession = (companionAudio != nil)
        pixelBufferAdaptor = nil
        lastPixelBuffer = nil
        scSessionStartPTS = .invalid

        outputURL = OutputStore.uniqueURL(prefix: "Screen", ext: "mov", kind: .video)
        guard let newWriter = try? AVAssetWriter(outputURL: outputURL, fileType: .mov) else {
            companionAudioStream = nil
            systemAudioInSession = false
            return "无法创建录像文件（检查磁盘与写入权限）"
        }
        writer = newWriter
        videoInput = nil
        audioInput = nil
        audioConfigured = false
        audioMixer = nil
        lastVideoSample = nil
        lastVideoPTS = .invalid
        legacySessionStartPTS = .invalid

        session.beginConfiguration()
        for existing in session.inputs { session.removeInput(existing) }
        for existing in session.outputs { session.removeOutput(existing) }
        session.sessionPreset = .high

        input.capturesCursor = showCursor        // 是否录制鼠标指针
        input.capturesMouseClicks = showCursor   // 是否高亮鼠标点击轨迹
        input.minFrameDuration = CMTime(value: 1, timescale: 30)  // 最高 30 fps
        if let region {
            input.cropRect = ScreenGeometry.captureCropRect(for: region, display: display)
        }

        micInSession = false
        if micWillBeUsed,
           let mic = resolveSelectedMicDevice(),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
            micInSession = true
        }

        guard session.canAddInput(input) else {
            session.commitConfiguration()
            companionAudioStream = nil
            systemAudioInSession = false
            return "无法添加屏幕输入到录制会话"
        }
        session.addInput(input)

        let videoOut = AVCaptureVideoDataOutput()
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOut.alwaysDiscardsLateVideoFrames = false
        videoOut.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(videoOut) else {
            session.commitConfiguration()
            companionAudioStream = nil
            systemAudioInSession = false
            return "无法添加视频输出"
        }
        session.addOutput(videoOut)

        if micInSession {
            let audioOut = AVCaptureAudioDataOutput()
            audioOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(audioOut) {
                session.addOutput(audioOut)
            } else {
                micInSession = false
            }
        }

        if micInSession || systemAudioInSession {
            let mixedInput = AudioMixer.makeOutputWriterInput()
            if newWriter.canAdd(mixedInput) {
                newWriter.add(mixedInput)
                audioInput = mixedInput
                audioMixer = AudioMixer(micGain: micVolume, systemGain: systemAudioVolume)
                audioConfigured = true
            }
        }

        session.commitConfiguration()
        if companionAudio == nil {
            session.startRunning()
            startPaddingTimer()
            startedAt = Date()
        }

        isRecording = true
        isStopping = false
        recordingRegion = region
        recordingDisplayFrame = ScreenGeometry.screen(for: display)?.frame ?? .zero
        recordingTarget = region.map { .region(display: display, rect: $0) } ?? .display(display)
        onStateChange?()
        return nil
    }

    private func startScreenCaptureKit(target: CaptureTarget, completion: @escaping (String?) -> Void) {
        guard !isRecording && !isStopping && !isStarting else {
            completion("已在录制中或正在保存")
            return
        }

        isStarting = true
        lastStopNote = nil
        finishScheduled = false
        onStateChange?()

        let filter: SCContentFilter
        let pixelW: Int
        let pixelH: Int

        switch target {
        case .window(let w):
            filter = SCContentFilter(desktopIndependentWindow: w.scWindow)
            let scale = ScreenGeometry.screen(for: w.displayID)?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2.0
            (pixelW, pixelH) = Self.computePixelDimensions(logicalSize: w.frame.size, scale: scale)
        case .application(let a):
            if let pw = a.primaryWindow {
                // 优先以独立窗口模式捕获主窗口：切到其他应用或台前调度时仍保持后台录制不黑屏
                filter = SCContentFilter(desktopIndependentWindow: pw.scWindow)
                let scale = ScreenGeometry.screen(for: pw.displayID)?.backingScaleFactor
                    ?? NSScreen.main?.backingScaleFactor
                    ?? 2.0
                (pixelW, pixelH) = Self.computePixelDimensions(logicalSize: pw.frame.size, scale: scale)
            } else {
                filter = SCContentFilter(display: a.scDisplay,
                                         including: [a.scApplication],
                                         exceptingWindows: [])
                let scale = ScreenGeometry.screen(for: a.displayID)?.backingScaleFactor
                    ?? NSScreen.main?.backingScaleFactor
                    ?? 2.0
                (pixelW, pixelH) = Self.computePixelDimensions(
                    logicalSize: CGSize(width: a.scDisplay.width, height: a.scDisplay.height),
                    scale: scale
                )
            }
        case .display, .region, .audioOnly:
            isStarting = false
            onStateChange?()
            completion("不支持的目标类型")
            return
        }

        let config = SCStreamConfiguration()
        config.width = pixelW
        config.height = pixelH
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = showCursor
        config.capturesAudio = systemAudioWanted
        config.sampleRate = Int(AudioMixer.sampleRate)
        config.channelCount = AudioMixer.channelCount
        config.excludesCurrentProcessAudio = true
        config.queueDepth = 6
        config.scalesToFit = true
        config.backgroundColor = Self.scBackgroundColor
        if #available(macOS 14.0, *) {
            config.preservesAspectRatio = true
            config.shouldBeOpaque = true
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
        }
        if #available(macOS 15.0, *) {
            config.showMouseClicks = showCursor
        }

        let targetURL = OutputStore.uniqueURL(prefix: target.filePrefix, ext: "mov", kind: .video)
        guard let newWriter = try? AVAssetWriter(outputURL: targetURL, fileType: .mov) else {
            isStarting = false
            onStateChange?()
            completion("无法创建录像文件（检查磁盘与写入权限）")
            return
        }

        let bitrate = min(24_000_000, max(2_000_000, pixelW * pixelH * 8))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pixelW,
            AVVideoHeightKey: pixelH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]
        let newVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        newVideoInput.expectsMediaDataInRealTime = true
        guard newWriter.canAdd(newVideoInput) else {
            isStarting = false
            onStateChange?()
            completion("无法配置视频编码器")
            return
        }
        newWriter.add(newVideoInput)

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pixelW,
            kCVPixelBufferHeightKey as String: pixelH
        ]
        let newAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: newVideoInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )

        // 配置可选麦克风与系统声音混音（所有 AVAssetWriter 写入统一序列化到 videoQueue）
        session.beginConfiguration()
        for existing in session.inputs { session.removeInput(existing) }
        for existing in session.outputs { session.removeOutput(existing) }
        var newMicInSession = false
        if micWillBeUsed,
           let mic = resolveSelectedMicDevice(),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            let audioOut = AVCaptureAudioDataOutput()
            audioOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(audioOut) {
                session.addInput(micInput)
                session.addOutput(audioOut)
                newMicInSession = true
            }
        }
        session.commitConfiguration()

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        var newSystemAudioInSession = false
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if systemAudioWanted {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: videoQueue)
                newSystemAudioInSession = true
            }
        } catch {
            try? FileManager.default.removeItem(at: targetURL)
            isStarting = false
            onStateChange?()
            completion(AppWindowCatalog.friendlyErrorMessage(for: error))
            return
        }

        var newAudioInput: AVAssetWriterInput?
        var newMixer: AudioMixer?
        if newMicInSession || newSystemAudioInSession {
            let mixedInput = AudioMixer.makeOutputWriterInput()
            if newWriter.canAdd(mixedInput) {
                newWriter.add(mixedInput)
                newAudioInput = mixedInput
                newMixer = AudioMixer(micGain: micVolume, systemGain: systemAudioVolume)
            }
        }

        outputURL = targetURL
        writer = newWriter
        videoInput = newVideoInput
        audioInput = newAudioInput
        audioMixer = newMixer
        audioConfigured = (newAudioInput != nil)
        micInSession = newMicInSession
        systemAudioInSession = newSystemAudioInSession
        companionAudioStream = nil
        pixelBufferAdaptor = newAdaptor
        scStream = stream
        isUsingScreenCaptureKit = true
        lastVideoSample = nil
        lastPixelBuffer = nil
        lastVideoPTS = .invalid
        scSessionStartPTS = .invalid

        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    try? FileManager.default.removeItem(at: targetURL)
                    self.cleanup()
                    self.isStarting = false
                    self.onStateChange?()
                    completion(AppWindowCatalog.friendlyErrorMessage(for: error))
                    return
                }
                if self.micInSession {
                    self.session.startRunning()
                }
                self.isStarting = false
                self.isRecording = true
                self.isStopping = false
                self.startedAt = Date()
                self.recordingRegion = nil
                self.recordingDisplayFrame = .zero
                self.recordingTarget = target
                self.startPaddingTimer()
                self.onStateChange?()
                completion(nil)
            }
        }
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        isStopping = true
        startedAt = nil
        onStateChange?()
        padTimer?.cancel()
        padTimer = nil

        if isUsingScreenCaptureKit || companionAudioStream != nil {
            if micInSession || isAudioOnlySession {
                session.stopRunning()
            }
            let triggerFinishOnce: () -> Void = { [weak self] in
                guard let self, !self.finishScheduled else { return }
                self.finishScheduled = true
                self.finishWriting()
            }
            if let streamToStop = isUsingScreenCaptureKit ? scStream : companionAudioStream {
                streamToStop.stopCapture { [weak self] _ in
                    self?.videoQueue.async {
                        triggerFinishOnce()
                    }
                }
            } else {
                videoQueue.async { triggerFinishOnce() }
            }
            // 兜底：若目标窗口已失效导致 stopCapture 回调未触发，2 秒后强行收尾
            videoQueue.asyncAfter(deadline: .now() + 2.0) {
                triggerFinishOnce()
            }
        } else {
            if isAudioOnlySession || micInSession {
                session.stopRunning()
            }
            videoQueue.async { [weak self] in
                self?.finishWriting()
            }
        }
    }

    /// 截取当前 ScreenCaptureKit 录制的最新一帧（仅供应用/窗口录制中截图）。
    func snapshotCurrentFrame() -> CGImage? {
        guard isUsingScreenCaptureKit, isRecording else { return nil }
        let buffer: CVPixelBuffer? = videoQueue.sync { lastPixelBuffer }
        guard let buffer else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        return CIContext().createCGImage(image, from: image.extent)
    }

    // MARK: - 采集回调（videoQueue / audioQueue）

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        switch CMFormatDescriptionGetMediaType(format) {
        case kCMMediaType_Video:
            handleVideo(sampleBuffer)
        case kCMMediaType_Audio:
            handleAudio(sampleBuffer)
        default:
            break
        }
    }

    private func handleVideo(_ sample: CMSampleBuffer) {
        guard isRecording, let writer, let format = CMSampleBufferGetFormatDescription(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)

        if writer.status == .unknown {
            // 首帧：确定分辨率并启动写入会话
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            let bitrate = min(24_000_000, Int(dims.width) * Int(dims.height) * 8)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(dims.width),
                AVVideoHeightKey: Int(dims.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: 30
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                videoInput = input
            }
            writer.startWriting()
            writer.startSession(atSourceTime: pts)
            legacySessionStartPTS = pts
            audioMixer?.start(at: pts)
        }

        lastVideoSample = sample
        lastVideoPTS = pts
        if let videoInput, videoInput.isReadyForMoreMediaData {
            videoInput.append(sample)
        }
    }

    private func appendMixedAudio(_ chunks: [CMSampleBuffer]) {
        guard let audioInput else { return }
        for chunk in chunks where audioInput.isReadyForMoreMediaData {
            audioInput.append(chunk)
        }
    }

    private func audioOnlyTargetClock() -> CMClock {
        if micInSession, let clock = session.synchronizationClock {
            return clock
        }
        return companionAudioStream?.synchronizationClock ?? CMClockGetHostTimeClock()
    }

    private func ensureAudioOnlyWriterStarted(at pts: CMTime, sourceClock: CMClock?) {
        guard isAudioOnlySession,
              let writer,
              writer.status == .unknown,
              pts.isValid, !pts.isIndefinite else { return }
        let targetClock = audioOnlyTargetClock()
        let startPTS: CMTime
        if let sourceClock, sourceClock !== targetClock {
            startPTS = CMSyncConvertTime(pts, from: sourceClock, to: targetClock)
        } else {
            startPTS = pts
        }
        guard startPTS.isValid, !startPTS.isIndefinite else { return }
        guard writer.startWriting(), writer.status == .writing else { return }
        writer.startSession(atSourceTime: startPTS)
        audioOnlyStartPTS = startPTS
        audioMixer?.start(at: startPTS)
    }

    private func handleAudio(_ sample: CMSampleBuffer) {
        guard isRecording, let writer, let mixer = audioMixer else { return }
        if isAudioOnlySession {
            ensureAudioOnlyWriterStarted(
                at: CMSampleBufferGetPresentationTimeStamp(sample),
                sourceClock: session.synchronizationClock
            )
            guard writer.status == .writing, mixer.isStarted else { return }
            appendMixedAudio(mixer.append(sample, source: .mic))
            return
        }
        guard writer.status == .writing else { return }
        if isUsingScreenCaptureKit {
            guard scSessionStartPTS.isValid else { return }
            let targetClock = scStream?.synchronizationClock ?? CMClockGetHostTimeClock()
            let chunks = mixer.append(
                sample,
                source: .mic,
                sourceClock: session.synchronizationClock,
                targetClock: targetClock
            )
            appendMixedAudio(chunks)
            return
        }

        guard legacySessionStartPTS.isValid else { return }
        appendMixedAudio(mixer.append(sample, source: .mic))
    }

    private func retimeAudioSample(_ sample: CMSampleBuffer,
                                   from sourceClock: CMClock,
                                   to targetClock: CMClock) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample,
                                                     entryCount: 0,
                                                     arrayToFill: nil,
                                                     entriesNeededOut: &count) == noErr,
              count > 0 else {
            return nil
        }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sample,
                                                     entryCount: count,
                                                     arrayToFill: &timings,
                                                     entriesNeededOut: &count) == noErr else {
            return nil
        }
        for i in 0..<count {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMSyncConvertTime(
                    timings[i].presentationTimeStamp,
                    from: sourceClock,
                    to: targetClock
                )
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMSyncConvertTime(
                    timings[i].decodeTimeStamp,
                    from: sourceClock,
                    to: targetClock
                )
            }
        }
        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                    sampleBuffer: sample,
                                                    sampleTimingEntryCount: count,
                                                    sampleTimingArray: &timings,
                                                    sampleBufferOut: &retimed) == noErr else {
            return nil
        }
        return retimed
    }

    // MARK: - ScreenCaptureKit 回调（videoQueue）

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio {
            guard isRecording,
                  let writer,
                  let mixer = audioMixer else { return }
            if isAudioOnlySession {
                let sourceClock = companionAudioStream?.synchronizationClock ?? CMClockGetHostTimeClock()
                let targetClock = audioOnlyTargetClock()
                ensureAudioOnlyWriterStarted(
                    at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                    sourceClock: sourceClock
                )
                guard writer.status == .writing, mixer.isStarted else { return }
                appendMixedAudio(mixer.append(sampleBuffer,
                                              source: .system,
                                              sourceClock: sourceClock,
                                              targetClock: targetClock))
                return
            }
            guard writer.status == .writing, mixer.isStarted else { return }
            if isUsingScreenCaptureKit {
                appendMixedAudio(mixer.append(sampleBuffer, source: .system))
            } else {
                let sourceClock = companionAudioStream?.synchronizationClock ?? CMClockGetHostTimeClock()
                let targetClock = session.synchronizationClock ?? CMClockGetHostTimeClock()
                appendMixedAudio(mixer.append(sampleBuffer,
                                              source: .system,
                                              sourceClock: sourceClock,
                                              targetClock: targetClock))
            }
            return
        }

        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete || status == .started else {
            return
        }
        if let rectDict = attachments.first?[.contentRect] as? NSDictionary,
           let contentRect = CGRect(dictionaryRepresentation: rectDict as CFDictionary),
           (contentRect.width < 1 || contentRect.height < 1) {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handleSCVideo(sampleBuffer, pixelBuffer: pixelBuffer)
    }

    private func handleSCVideo(_ sample: CMSampleBuffer, pixelBuffer: CVPixelBuffer) {
        guard isRecording,
              let writer,
              let videoInput,
              let adaptor = pixelBufferAdaptor else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid && !pts.isIndefinite else { return }

        if writer.status == .unknown {
            guard writer.startWriting(), writer.status == .writing else { return }
            writer.startSession(atSourceTime: pts)
            scSessionStartPTS = pts
            audioMixer?.start(at: pts)
        }
        guard writer.status == .writing else { return }
        if lastVideoPTS.isValid && pts <= lastVideoPTS { return }

        if videoInput.isReadyForMoreMediaData {
            if adaptor.append(pixelBuffer, withPresentationTime: pts) {
                lastPixelBuffer = pixelBuffer
                lastVideoPTS = pts
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRecording else { return }
            self.lastStopNote = "目标窗口已关闭，已自动保存"
            self.stop()
        }
    }

    /// AAC 编码输入配置。录制与自检共用同一份代码，
    /// 保证自检里验证过的编码参数与真实录制完全一致。
    static func makeAudioWriterInput(format: CMFormatDescription) -> AVAssetWriterInput {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
            settings[AVSampleRateKey] = asbd.pointee.mSampleRate
            settings[AVNumberOfChannelsKey] = Int(asbd.pointee.mChannelsPerFrame)
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        return input
    }

    // MARK: - 静止画面补帧

    private func startPaddingTimer() {
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            self?.padFrameIfNeeded()
        }
        timer.resume()
        padTimer = timer
    }

    /// 屏幕静止时克隆上一帧续写时间轴，保证影片时长与真实时长一致
    private func padFrameIfNeeded() {
        if isAudioOnlySession {
            guard isRecording,
                  let writer, writer.status == .writing,
                  let mixer = audioMixer, mixer.isStarted else { return }
            let now = CMClockGetTime(audioOnlyTargetClock())
            appendMixedAudio(mixer.drain(upTo: now))
            return
        }

        if isUsingScreenCaptureKit {
            guard isRecording,
                  let writer, writer.status == .writing,
                  let pixelBuffer = lastPixelBuffer,
                  let videoInput, videoInput.isReadyForMoreMediaData,
                  let adaptor = pixelBufferAdaptor,
                  lastVideoPTS.isValid else { return }
            let targetClock = scStream?.synchronizationClock ?? CMClockGetHostTimeClock()
            let now = CMClockGetTime(targetClock)
            if let mixer = audioMixer, mixer.isStarted {
                appendMixedAudio(mixer.drain(upTo: now))
            }
            guard now.isValid, now.seconds - lastVideoPTS.seconds > 0.5 else { return }
            if adaptor.append(pixelBuffer, withPresentationTime: now) {
                lastVideoPTS = now
            }
            return
        }

        guard isRecording,
              let writer, writer.status == .writing,
              let sample = lastVideoSample,
              let videoInput, videoInput.isReadyForMoreMediaData else { return }
        let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        if let mixer = audioMixer, mixer.isStarted {
            let clockNow = session.synchronizationClock.map { CMClockGetTime($0) } ?? now
            appendMixedAudio(mixer.drain(upTo: clockNow))
        }
        guard now.seconds - lastVideoPTS.seconds > 0.5 else { return }

        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var cloned: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                              sampleBuffer: sample,
                                              sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing,
                                              sampleBufferOut: &cloned)
        if let cloned {
            lastVideoSample = cloned
            lastVideoPTS = now
            videoInput.append(cloned)
        }
    }

    // MARK: - 收尾

    private func finishWriting() {
        guard let writer else { return }
        micActiveInLastSession = micInSession && audioConfigured
        systemAudioActiveInLastSession = systemAudioInSession && audioConfigured

        if writer.status == .unknown {
            let err: RecorderError = isAudioOnlySession ? .noAudio : .noFrames
            DispatchQueue.main.async {
                self.cleanup()
                self.isStopping = false
                self.onStateChange?()
                self.onFinish?(self.outputURL, err)
                self.onFinishOnce?(self.outputURL, err)
                self.onFinishOnce = nil
            }
            return
        }

        if isUsingScreenCaptureKit,
           writer.status == .writing,
           let pixelBuffer = lastPixelBuffer,
           let adaptor = pixelBufferAdaptor,
           let videoInput,
           videoInput.isReadyForMoreMediaData,
           lastVideoPTS.isValid {
            let now = CMClockGetTime(scStream?.synchronizationClock ?? CMClockGetHostTimeClock())
            if now.isValid && now > lastVideoPTS {
                if adaptor.append(pixelBuffer, withPresentationTime: now) {
                    lastVideoPTS = now
                }
            }
        }

        if let mixer = audioMixer, mixer.isStarted, writer.status == .writing {
            appendMixedAudio(mixer.flushRemaining())
        }

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting {
            DispatchQueue.main.async {
                let error: Error? = (writer.status == .completed) ? nil : (writer.error ?? RecorderError.writeFailed)
                self.cleanup()
                self.isStopping = false
                self.onStateChange?()
                self.onFinish?(self.outputURL, error)
                self.onFinishOnce?(self.outputURL, error)
                self.onFinishOnce = nil
            }
        }
    }

    private func cleanup() {
        session.stopRunning()
        scStream = nil
        companionAudioStream = nil
        audioMixer = nil
        systemAudioInSession = false
        pixelBufferAdaptor = nil
        lastPixelBuffer = nil
        scSessionStartPTS = .invalid
        isUsingScreenCaptureKit = false
        isAudioOnlySession = false
        audioOnlyStartPTS = .invalid
        recordingTarget = nil
        finishScheduled = false
        writer = nil
        videoInput = nil
        audioInput = nil
        padTimer = nil
        lastVideoSample = nil
        legacySessionStartPTS = .invalid
    }
}
