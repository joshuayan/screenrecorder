import AVFoundation
import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") {
            SelfTest.run() // 完成后自行 exit
        } else if CommandLine.arguments.contains("--miccheck") {
            Self.micCheck() // 完成后自行 exit
        } else if CommandLine.arguments.contains("--voicetest") {
            Self.voiceTest() // 完成后自行 exit
        } else {
            AppCoordinator.shared.start()
        }
    }

    /// 权限自查。⚠️ 必须通过 LaunchServices 启动才有意义：
    /// `open ScreenRecorder.app --args --miccheck`
    /// 直接执行二进制时，责任进程是终端，读到的是**终端**的授权而非本应用的。
    private static func micCheck() {
        freopen("/tmp/sr_miccheck.log", "w", stdout)  // open 启动的应用没有可捕获的 stdout
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let names = ["未决定", "已拒绝", "受限", "已允许"]
        print("麦克风权限: \(status.rawValue) · \(names[min(Int(status.rawValue), 3)])")
        print("麦克风设备: \(AVCaptureDevice.default(for: .audio)?.localizedName ?? "未检测到")")
        let screen = CGPreflightScreenCaptureAccess()
        print("屏幕录制权限: \(screen ? "已授权" : "未授权")\(screen ? "" : " ← 不授权则录制拿不到任何画面")")
        if !screen {
            print("提示: 运行本命令后再执行 `open build/ScreenRecorder.app --args --miccheck`")
            print("      以获取应用自身的授权状态（终端与应用的 TCC 归属不同）")
        }
        if status == .notDetermined {
            print("提示: 正常启动一次本应用即可触发系统授权弹窗")
        }
        exit(0)
    }

    static let voiceLogPath = "/tmp/sr_voicetest.log"

    /// CLI 版语音自检：`open ScreenRecorder.app --args --voicetest`
    /// （必须走 LaunchServices，直接执行二进制时 TCC 会归到终端这个"责任进程"上）
    private static func voiceTest() {
        setbuf(stdout, nil)
        freopen(Self.voiceLogPath, "w", stdout)   // open 启动的应用没有可捕获的 stdout
        let result = VoiceCheck.run { print($0) }
        print(result.ok ? "✅ \(result.summary)" : "❌ \(result.summary)")
        exit(result.ok ? 0 : 1)
    }

    // 控制面板关闭后应用继续驻留（菜单栏 / 快捷键仍可用）
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // 录制中退出：先停止并等文件落盘，避免损坏录像
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppCoordinator.shared.handleTerminate(sender)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // 菜单栏工具形态：无 Dock 图标
app.run()
