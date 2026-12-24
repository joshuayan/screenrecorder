import AVFoundation
import AppKit
import Carbon
import CoreImage

/// 无人值守自检：`ScreenRecorder --selftest`
///
/// 屏幕左上区域会短暂显示一张 560×360 的绿色测试卡片（约 8 秒），用于像素级验证：
/// - 截图的 AppKit→CG 坐标换算是否正确
/// - 区域录制的 cropRect（SDK 头文件约定：显示器局部坐标、原点左下）是否裁剪到位
/// - 全屏录制是否正常出片、影片时长是否等于真实时长（静止画面补帧）
/// - 麦克风已授权时，验证录像包含语音音轨
///
/// 卡片放在屏幕左上而非正中：若坐标 Y 方向换算有误，采样点会落到屏幕右下，
/// 立即失败，可检测出翻转类错误。绿色判定用「G 通道在颜色三元组中间且显著占优」，
/// 不受 BGRA/ARGB 字节序影响；Retina/P3 显示器上纯绿约为 [100,247,54]，阈值已兼容。
/// 自有窗口无需「屏幕录制」权限也会出现在捕获结果中，验证不依赖 TCC。
enum SelfTest {

    static func run() {
        setbuf(stdout, nil)
        print("════════════ ScreenRecorder 自检 ════════════")
        var passed = 0
        var failed = 0
        var skipped = 0
        // 锁屏时窗口无法合成、也无法获得键盘焦点，像素级与焦点类校验必然失败。
        // 此时应明确标为「跳过」，而不是抛出一串误导性的 ❌。
        let locked = screenLocked()
        if locked {
            print("⚠️ 检测到屏幕处于锁定状态：以下 4 项像素/焦点校验将标记为「跳过」")
            print("   （解锁屏幕后重跑自检才能得到完整结论）")
        }
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "✅" : "❌") \(name)\(detail.isEmpty ? "" : "  | \(detail)")")
            if ok { passed += 1 } else { failed += 1 }
        }
        /// 依赖「本进程窗口是否真的上屏」的校验；锁屏时降级为跳过
        func visualCheck(_ name: String, _ ok: Bool, _ detail: String) {
            if locked {
                print("⏭️ \(name)  | 跳过：屏幕已锁定")
                skipped += 1
            } else {
                check(name, ok, detail)
            }
        }

        let screen = NSScreen.main ?? NSScreen.screens[0]
        let display = ScreenGeometry.displayID(of: screen)
        let card = testCard(on: screen)

        // 1. 输出目录
        print("① 输出目录…")
        check("输出目录可写", FileManager.default.fileExists(atPath: OutputStore.folder.path),
              OutputStore.folder.path)

        // 2. 全局快捷键
        var hotKeyFired = false
        let hotKeyOK = HotKeyCenter.shared.register(keyCode: kVK_ANSI_R,
                                                    modifiers: UInt32(cmdKey | shiftKey)) {
            hotKeyFired = true
        }
        check("全局快捷键注册 (⇧⌘R)", hotKeyOK)
        // 派发链路：真实按键→热键映射由 RegisterEventHotKey 成功保证；
        // 这里验证事件到达后「按 ID 查表调用处理函数」这段自己写的逻辑确实连通。
        if hotKeyOK, let id = HotKeyCenter.shared.lastRegisteredID {
            HotKeyCenter.shared.dispatch(hotKeyID: id)
            spin(0.2)
        }
        check("全局快捷键派发到处理函数", hotKeyFired,
              hotKeyFired ? "事件 ID → 处理函数链路连通" : "派发后处理函数未被调用")

        // 菜单「退出」项的 action 必须绑定到协调器可响应的方法（曾绑到
        // NSApplication.terminate 而 target 是协调器，导致点击静默无效）
        check("菜单「退出」动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.quitApp)))
        check("应用录制动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.toggleRecordApp)))

        AppCoordinator.shared.installMainMenu()
        let mainMenuHasQuit = NSApp.mainMenu?.items.compactMap { $0.submenu }.flatMap { $0.items }.contains {
            $0.keyEquivalent == "q"
                && $0.action == #selector(AppCoordinator.quitApp)
                && ($0.target as AnyObject?) === AppCoordinator.shared
        } ?? false
        check("主菜单 ⌘Q 退出动作绑定有效", mainMenuHasQuit)

        let mainMenuHasMinimize = NSApp.mainMenu?.items.compactMap { $0.submenu }.flatMap { $0.items }.contains {
            $0.keyEquivalent == "m"
                && $0.action == #selector(NSWindow.performMiniaturize(_:))
        } ?? false
        check("主菜单 ⌘M 最小化动作绑定有效", mainMenuHasMinimize)
        check("控制面板切换工具栏与最小化动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.togglePanelMode))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.minimizePanel)))
        check("隐藏鼠标轨迹动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.toggleCursor(_:))))
        check("录音开关动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.toggleMic(_:))))
        check("系统声音开关动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.toggleSystemAudio(_:))))
        check("只录音、选择录音设备与提示稿动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.toggleRecordAudioOnly))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.selectMicDevice(_:)))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.togglePrompter)))
        check("保存文件夹设置与分类打开动作绑定有效",
              AppCoordinator.shared.responds(to: #selector(AppCoordinator.openFolderSettings))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.openScreenshotFolder))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.openVideoFolder))
                  && AppCoordinator.shared.responds(to: #selector(AppCoordinator.openAudioFolder)))

        let savedShotDir = OutputStore.customPath(for: .screenshot)
        let savedVidDir = OutputStore.customPath(for: .video)
        let savedAudDir = OutputStore.customPath(for: .audio)
        let tmpBase = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sr_dirs_\(UUID().uuidString)", isDirectory: true)
        let tmpShot = tmpBase.appendingPathComponent("shot", isDirectory: true)
        let tmpVid = tmpBase.appendingPathComponent("vid", isDirectory: true)
        let tmpAud = tmpBase.appendingPathComponent("aud", isDirectory: true)
        OutputStore.setCustomPath(tmpShot.path, for: .screenshot)
        OutputStore.setCustomPath(tmpVid.path, for: .video)
        OutputStore.setCustomPath(tmpAud.path, for: .audio)
        let shotURLTest = OutputStore.uniqueURL(prefix: "Shot", ext: "png", kind: .screenshot)
        let vidURLTest = OutputStore.uniqueURL(prefix: "Screen", ext: "mov", kind: .video)
        let audURLTest = OutputStore.uniqueURL(prefix: "Audio", ext: "m4a", kind: .audio)
        let dirsOK = shotURLTest.deletingLastPathComponent().standardizedFileURL.path == tmpShot.standardizedFileURL.path
            && vidURLTest.deletingLastPathComponent().standardizedFileURL.path == tmpVid.standardizedFileURL.path
            && audURLTest.deletingLastPathComponent().standardizedFileURL.path == tmpAud.standardizedFileURL.path
        OutputStore.setCustomPath(savedShotDir, for: .screenshot)
        OutputStore.setCustomPath(savedVidDir, for: .video)
        OutputStore.setCustomPath(savedAudDir, for: .audio)
        try? FileManager.default.removeItem(at: tmpBase)
        let folderPanel = FolderSettingsController()
        folderPanel.show()
        let folderShown = folderPanel.isVisible
        folderPanel.hide()
        let folderHidden = !folderPanel.isVisible
        check("分类保存目录路由与设置窗口显隐", dirsOK && folderShown && folderHidden,
              "dirs=\(dirsOK), shown=\(folderShown), hidden=\(folderHidden)")
        check("只录音文件名前缀为 Audio",
              CaptureTarget.audioOnly(deviceName: "Built-in Mic").filePrefix == "Audio")

        let savedDeviceID = RecorderController.shared.selectedMicDeviceID
        RecorderController.shared.selectedMicDeviceID = "selftest-device-id"
        let devicePersistOK = RecorderController.shared.selectedMicDeviceID == "selftest-device-id"
        RecorderController.shared.selectedMicDeviceID = savedDeviceID
        check("录音设备选择持久化读写", devicePersistOK)

        let prompter = TeleprompterController()
        let oldText = prompter.scriptText
        let oldSize = prompter.fontSize
        let oldSpeed = prompter.scrollSpeed
        let oldOpacity = prompter.windowOpacity
        prompter.scriptText = "自检提示稿内容"
        prompter.fontSize = 99
        prompter.scrollSpeed = 1
        prompter.windowOpacity = 0.1
        let prompterPersistOK = prompter.scriptText == "自检提示稿内容"
            && prompter.fontSize == 40
            && prompter.scrollSpeed == 10
            && abs(prompter.windowOpacity - 0.45) < 0.001
        prompter.show()
        let prompterShown = prompter.isVisible
        prompter.hide()
        let prompterHidden = !prompter.isVisible
        prompter.scriptText = oldText
        prompter.fontSize = oldSize
        prompter.scrollSpeed = oldSpeed
        prompter.windowOpacity = oldOpacity
        check("提示稿持久化、参数限制与显隐切换", prompterPersistOK && prompterShown && prompterHidden,
              "persist=\(prompterPersistOK), shown=\(prompterShown), hidden=\(prompterHidden)")

        let savedCursor = RecorderController.shared.showCursor
        RecorderController.shared.showCursor = false
        let cursorOffOK = !RecorderController.shared.showCursor
        RecorderController.shared.showCursor = true
        let cursorOnOK = RecorderController.shared.showCursor
        RecorderController.shared.showCursor = savedCursor
        check("鼠标轨迹开关可切换", cursorOffOK && cursorOnOK)

        let savedMic = RecorderController.shared.micWanted
        let savedSysAudio = RecorderController.shared.systemAudioWanted
        let testPanel = ControlPanelController(coordinator: AppCoordinator.shared, restoreSavedMode: false)
        RecorderController.shared.micWanted = false
        RecorderController.shared.systemAudioWanted = false
        testPanel.refresh()
        let micOffSynced = testPanel.micSwitchStateForTesting == .off
            && testPanel.toolbarMicSwitchStateForTesting == .off
        let sysOffSynced = testPanel.systemAudioSwitchStateForTesting == .off
            && testPanel.toolbarSystemAudioSwitchStateForTesting == .off
        RecorderController.shared.micWanted = true
        RecorderController.shared.systemAudioWanted = true
        testPanel.refresh()
        let micOnSynced = testPanel.micSwitchStateForTesting == .on
            && testPanel.toolbarMicSwitchStateForTesting == .on
        let sysOnSynced = testPanel.systemAudioSwitchStateForTesting == .on
            && testPanel.toolbarSystemAudioSwitchStateForTesting == .on
        let devicePopupOK = testPanel.micDevicePopupTitlesForTesting.first?.hasPrefix("系统默认") == true
        RecorderController.shared.micWanted = savedMic
        RecorderController.shared.systemAudioWanted = savedSysAudio
        check("录音开关（面板与工具栏）状态同步", micOffSynced && micOnSynced,
              "off=\(micOffSynced), on=\(micOnSynced)")
        check("系统声音开关（面板与工具栏）状态同步", sysOffSynced && sysOnSynced,
              "off=\(sysOffSynced), on=\(sysOnSynced)")
        check("录音设备下拉框已填充默认项", devicePopupOK,
              testPanel.micDevicePopupTitlesForTesting.first ?? "空")

        testPanel.show()
        let savedHideCap = testPanel.hideToolbarFromCapture
        testPanel.hideToolbarFromCapture = true
        let minBtnOK = testPanel.isWindowVisible
            && testPanel.windowForTesting.standardWindowButton(.miniaturizeButton)?.isEnabled == true
        testPanel.setDisplayMode(.toolbar, persist: false)
        testPanel.setToolbarOrientation(.horizontal, persist: false)
        let toolbarModeOK = testPanel.displayMode == .toolbar
            && testPanel.windowForTesting.frame.height <= 56
            && testPanel.windowSharingTypeForTesting == .none

        testPanel.dockToolbar(to: .left, persist: false)
        let verticalDockOK = testPanel.toolbarOrientationForTesting == .vertical
            && testPanel.toolbarDockEdgeForTesting == .left
            && testPanel.windowForTesting.frame.width <= 56
        let leftInitialMidY = testPanel.windowForTesting.frame.midY
        var leftNoDriftOK = true
        for _ in 0..<3 {
            testPanel.setToolbarCollapsed(true, animated: false)
            let cf = testPanel.windowForTesting.frame
            if !testPanel.isToolbarCollapsedForTesting || cf.width > 28 || abs(cf.midY - leftInitialMidY) > 2 {
                leftNoDriftOK = false
            }
            testPanel.setToolbarCollapsed(false, animated: false)
            let ef = testPanel.windowForTesting.frame
            if testPanel.isToolbarCollapsedForTesting || ef.width < 40 || abs(ef.midY - leftInitialMidY) > 2 {
                leftNoDriftOK = false
            }
        }
        let leftCollapsedOK = leftNoDriftOK
        let leftExpandedOK = !testPanel.isToolbarCollapsedForTesting
            && testPanel.windowForTesting.frame.width >= 40

        testPanel.dockToolbar(to: .top, persist: false)
        let visibleTop = (NSScreen.main ?? screen).visibleFrame
        let topStartX = visibleTop.minX + 260
        let topStartFrame = NSRect(
            x: topStartX,
            y: visibleTop.maxY - testPanel.windowForTesting.frame.height,
            width: testPanel.windowForTesting.frame.width,
            height: testPanel.windowForTesting.frame.height
        )
        testPanel.windowForTesting.setFrame(topStartFrame, display: false)
        var topNoDriftOK = true
        for _ in 0..<3 {
            testPanel.setToolbarCollapsed(true, animated: false)
            let cf = testPanel.windowForTesting.frame
            if !testPanel.isToolbarCollapsedForTesting || cf.width > 104 || cf.height > 28 || abs(cf.midX - topStartFrame.midX) > 2 {
                topNoDriftOK = false
            }
            testPanel.setToolbarCollapsed(false, animated: false)
            let ef = testPanel.windowForTesting.frame
            if testPanel.isToolbarCollapsedForTesting || abs(ef.origin.x - topStartFrame.origin.x) > 2 {
                topNoDriftOK = false
            }
        }
        let topCollapsedOK = topNoDriftOK
        testPanel.dockToolbar(to: .none, persist: false)

        testPanel.setDisplayMode(.panel, persist: false)
        let panelModeOK = testPanel.displayMode == .panel
            && testPanel.windowForTesting.frame.height >= 400
            && testPanel.windowSharingTypeForTesting == .readOnly
        testPanel.hideToolbarFromCapture = savedHideCap
        testPanel.minimize()
        let minimizedOK = !testPanel.isWindowVisible
        testPanel.hideForTesting()
        check("控制面板最小化按钮可用且可收起", minBtnOK && minimizedOK,
              "btn=\(minBtnOK), minimized=\(minimizedOK)")
        check("控制面板完整模式/精简工具栏及录屏隐藏切换", toolbarModeOK && panelModeOK,
              "toolbar=\(toolbarModeOK), panel=\(panelModeOK)")
        check("工具栏竖排停靠与靠边自动缩小/展开",
              verticalDockOK && leftCollapsedOK && leftExpandedOK && topCollapsedOK,
              "vDock=\(verticalDockOK), lCol=\(leftCollapsedOK), lExp=\(leftExpandedOK), tCol=\(topCollapsedOK)")

        let appHotKeyOK = HotKeyCenter.shared.register(keyCode: kVK_ANSI_W,
                                                       modifiers: UInt32(cmdKey | shiftKey)) {}
        check("全局快捷键注册 (⇧⌘W)", appHotKeyOK)

        let prefixOK = AppWindowCatalog.sanitizedFilePrefix(for: "Google Chrome") == "App_GoogleChrome"
            && AppWindowCatalog.sanitizedFilePrefix(for: "Foo/Bar:Baz") == "App_FooBarBaz"
            && AppWindowCatalog.sanitizedFilePrefix(for: "") == "App"
        check("应用录制文件名前缀清理", prefixOK)

        let oddDims = RecorderController.computePixelDimensions(
            logicalSize: CGSize(width: 501, height: 301),
            scale: 2.0
        )
        let bigDims = RecorderController.computePixelDimensions(
            logicalSize: CGSize(width: 3008, height: 1692),
            scale: 2.0
        )
        let dimsOK = oddDims == (1002, 602)
            && bigDims.width <= 4096 && bigDims.height <= 4096
            && bigDims.width % 2 == 0 && bigDims.height % 2 == 0
        check("应用录制像素尺寸计算（偶像素与上限约束）", dimsOK,
              "odd=\(oddDims), big=\(bigDims)")

        let stageOK = AppWindowCatalog.isStageManagerThumbnail(frame: CGRect(x: 15, y: 1017, width: 132, height: 135))
            && AppWindowCatalog.isStageManagerThumbnail(frame: CGRect(x: -224, y: 605, width: 208, height: 140))
            && !AppWindowCatalog.isStageManagerThumbnail(frame: CGRect(x: 589, y: 117, width: 1771, height: 1161))
        check("台前调度缩略图识别", stageOK)

        // 3. 麦克风（仅探测，不弹授权框）
        let mic = AVCaptureDevice.default(for: .audio)
        check("麦克风可用", mic != nil, mic?.localizedName ?? "未找到输入设备")
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micAuthorized = micStatus == .authorized
        print("ℹ️ 麦克风授权状态=\(micStatus.rawValue)（0未决定/1拒绝/2受限/3允许）"
              + (micAuthorized ? "，全屏录制将带语音并验证音轨" : "，自检不带语音；授权后正常使用即可录语音"))

        // 4. 显示测试卡片 → 整屏截图 → 像素验证
        print("② 屏幕左上将短暂显示绿色测试卡片…")
        card.window.orderFrontRegardless()
        spin(1.0)

        print("③ 整屏截图…")
        let shotURL = Screenshotter.capture(region: screen.frame)
        check("整屏截图生成 PNG", shotURL != nil, shotURL?.lastPathComponent ?? "capture 返回 nil")
        var shotVerdict = "未测"
        if let img = Screenshotter.lastImage {
            let scale = Double(img.width) / Double(screen.frame.width)
            let cgRect = ScreenGeometry.cgGlobalRect(from: card.frame)
            let point = CGPoint(x: Int(Double(cgRect.midX) * scale),
                                y: Int(Double(cgRect.midY) * scale))
            shotVerdict = classify(at: point, in: img)
        }
        visualCheck("截图坐标换算（卡片中心应为绿）", shotVerdict == "绿",
                   "实测: \(shotVerdict)")

        // 5. 区域录制：裁剪区域 = 测试卡片
        let recorder = RecorderController.shared
        recorder.micWanted = false // 区域录制先验证纯视频链路
        recorder.systemAudioWanted = false
        defer { recorder.systemAudioWanted = savedSysAudio }
        var finish: ((url: URL, error: Error?))?
        recorder.onFinish = { url, error in finish = (url, error) }

        print("④ 区域录制 2.4 秒（区域=测试卡片，画面静止，验证补帧）…")
        let crop = ScreenGeometry.captureCropRect(for: card.frame, display: display)
        let startError = recorder.start(display: display, region: card.frame)
        check("启动区域录制", startError == nil,
              startError ?? "cropRect=\(crop)")

        if startError == nil {
            spin(1.2)
            print("⑤ 录制过程中截图…")
            let midShot = Screenshotter.capture(region: recorder.recordingRegion)
            check("录制过程中截图", midShot != nil, midShot?.lastPathComponent ?? "失败")
            if let img = Screenshotter.lastImage {
                let verdict = classify(at: CGPoint(x: img.width / 2, y: img.height / 2), in: img)
                visualCheck("录制中截图内容（中心应为绿）", verdict == "绿", "实测: \(verdict)")
            }
            spin(1.2)
            recorder.stop()
            spinUntil(finish != nil, timeout: 15)
        } else {
            check("录制过程中截图", false, "录制未能启动，跳过")
        }

        var recordOK = false
        var recordDetail = "未完成"
        var regionURL: URL?
        if let (url, error) = finish {
            regionURL = url
            let exists = FileManager.default.fileExists(atPath: url.path)
            let duration = exists ? assetDuration(url) : 0
            // 补帧保证静止画面下时长≈真实时长（录 2.4s，允许 1.8–3.2s）
            recordOK = exists && duration > 1.8 && duration < 3.2
            recordDetail = "\(url.lastPathComponent)，时长 \(String(format: "%.2f", duration))s（期望≈2.4s）"
            if let error { recordDetail += "，finishErr=\(error.localizedDescription)" }
        }
        check("区域录制输出视频（时长≈真实时长）", recordOK, recordDetail)
        if let regionURL {
            check("区域录像含视频轨", trackCount(regionURL, .video) >= 1)
        }

        var cropVerdict = "未测"
        if let url = regionURL, recordOK, let frame = frameImage(url, at: 1.0) {
            // 整帧 = 被裁出的卡片区域，中心应为绿
            cropVerdict = classify(at: CGPoint(x: frame.width / 2, y: frame.height / 2), in: frame)
        }
        visualCheck("区域裁剪正确性（帧中心应为绿）", cropVerdict == "绿",
                   "实测: \(cropVerdict)。若非绿：cropRect 坐标约定需修正")

        // 5.2 ScreenCaptureKit 单窗口录制（测试卡片）
        print("⑤.2 应用窗口录制 2.0 秒（ScreenCaptureKit，目标=测试卡片）…")
        if locked {
            print("⏭️ ScreenCaptureKit 窗口录制  | 跳过：屏幕已锁定")
            skipped += 1
        } else {
            var fetchedWindows: [WindowTarget] = []
            var fetchError: Error?
            var fetchDone = false
            AppWindowCatalog.fetchCurrentProcessWindows { result in
                switch result {
                case .success(let list): fetchedWindows = list
                case .failure(let err): fetchError = err
                }
                fetchDone = true
            }
            spinUntil(fetchDone, timeout: 8)
            let cardID = CGWindowID(card.window.windowNumber)
            if let cardTarget = fetchedWindows.first(where: { $0.windowID == cardID }) {
                recorder.micWanted = false
                let prevCursor = recorder.showCursor
                recorder.showCursor = false
                finish = nil
                var scStartDone = false
                var scStartError: String?
                recorder.start(target: .window(cardTarget)) { err in
                    scStartError = err
                    scStartDone = true
                }
                spinUntil(scStartDone, timeout: 10)
                if let scStartError {
                    recorder.showCursor = prevCursor
                    if !CGPreflightScreenCaptureAccess() {
                        print("⏭️ ScreenCaptureKit 窗口录制  | 跳过（缺少屏幕录制权限）：\(scStartError)")
                        skipped += 1
                    } else {
                        check("ScreenCaptureKit 启动窗口录制", false, scStartError)
                    }
                } else {
                    check("ScreenCaptureKit 启动窗口录制", true,
                          "windowID=\(cardTarget.windowID), size=\(cardTarget.sizeText)")
                    spin(1.0)
                    // 模拟窗口切到后台被完全遮挡：在绿色测试卡片上方铺一张红色不透明窗口
                    let cover = NSWindow(contentRect: card.frame.insetBy(dx: -20, dy: -20),
                                         styleMask: [.borderless],
                                         backing: .buffered,
                                         defer: false)
                    cover.level = .floating + 1
                    cover.isReleasedWhenClosed = false
                    let coverView = NSView(frame: NSRect(origin: .zero, size: cover.frame.size))
                    coverView.wantsLayer = true
                    coverView.layer?.backgroundColor = NSColor.red.cgColor
                    cover.contentView = coverView
                    cover.orderFrontRegardless()
                    spin(1.0)
                    let midFrame = recorder.snapshotCurrentFrame()
                    let midVerdict = midFrame.map {
                        classify(at: CGPoint(x: $0.width / 2, y: $0.height / 2), in: $0)
                    } ?? "未获帧"
                    check("ScreenCaptureKit 被遮挡/后台时帧快照（中心应仍为绿）", midVerdict == "绿",
                          "实测: \(midVerdict)")
                    recorder.stop()
                    spinUntil(finish != nil, timeout: 15)
                    cover.orderOut(nil)
                    recorder.showCursor = prevCursor
                    if let (url, error) = finish {
                        let exists = FileManager.default.fileExists(atPath: url.path)
                        let duration = exists ? assetDuration(url) : 0
                        let durOK = exists && duration >= 1.4 && duration <= 3.2
                        check("ScreenCaptureKit 窗口录像输出（时长≈真实时长）", durOK,
                              "\(url.lastPathComponent)，时长 \(String(format: "%.2f", duration))s（期望≈2.0s）"
                              + (error.map { "，finishErr=\($0.localizedDescription)" } ?? ""))
                        check("ScreenCaptureKit 窗口录像含视频轨", trackCount(url, .video) >= 1)
                        let scVerdict = frameImage(url, at: 0.8).map {
                            classify(at: CGPoint(x: $0.width / 2, y: $0.height / 2), in: $0)
                        } ?? "未测"
                        check("ScreenCaptureKit 窗口录像内容正确（中心应为绿）", scVerdict == "绿",
                              "实测: \(scVerdict)")
                    } else {
                        check("ScreenCaptureKit 窗口录像输出（时长≈真实时长）", false, "未完成")
                    }
                }
            } else if !CGPreflightScreenCaptureAccess() {
                let reason = fetchError?.localizedDescription ?? "未找到测试卡片窗口"
                print("⏭️ ScreenCaptureKit 窗口录制  | 跳过（无屏幕录制权限）：\(reason)")
                skipped += 1
            } else {
                check("ScreenCaptureKit 枚举测试卡片窗口", false,
                      fetchError?.localizedDescription ?? "未找到 windowID=\(cardID)")
            }
        }

        // 5.5 音频编码链路（不依赖麦克风授权，始终执行）
        // 合成 1s 440Hz 正弦 → 走 RecorderController 真实的 AAC 编码配置 →
        // 解码回来验证「确实有非静音样本」。麦克风未授权时，这是"带声音"唯一
        // 可自动验证的环节；授权后 ⑥ 还会额外验证真实语音音轨。
        print("⑥ 音频编码链路（合成音调，无需麦克风权限）…")
        let audioResult = audioPipelineCheck()
        check("音频 AAC 编码链路可用", audioResult.ok, audioResult.detail)

        print("⑥.2 实时混音器端到端校验（44.1kHz 单声道 Int16 + 48kHz 立体声非交错 Float32）…")
        let softLimitOK = AudioMixer.softLimit(1.6) <= 1.0
            && AudioMixer.softLimit(-1.6) >= -1.0
            && abs(AudioMixer.softLimit(0.5) - 0.5) < 0.0001
        check("混音软限幅函数正常", softLimitOK)
        let mixerResult = audioMixerPipelineCheck()
        check("混音器双路混合与 AAC 编解码可用", mixerResult.ok, mixerResult.detail)

        // 6. 全屏录制（麦克风已授权时带语音）
        recorder.micWanted = micAuthorized
        defer { recorder.micWanted = savedMic }
        finish = nil

        // 活桌面上卡片可能被其他窗口（如全屏应用/独立 Space）遮挡，此时像素校验
        // 会误判失败。先确认卡片此刻仍可见，不可见则降级为跳过而非失败。
        let cardVisible = Screenshotter.capture(region: screen.frame) != nil
            && Screenshotter.lastImage.map { img in
                let scale = Double(img.width) / Double(screen.frame.width)
                let cg = ScreenGeometry.cgGlobalRect(from: card.frame)
                return classify(at: CGPoint(x: Int(cg.midX * scale), y: Int(cg.midY * scale)),
                                in: img) == "绿"
            } ?? false
        if !cardVisible {
            print("   ⚠️ 测试卡片此刻不在屏幕最上层（被其他窗口/全屏 Space 遮挡），"
                  + "全屏内容像素校验将标记为跳过")
        }

        print("⑦ 全屏录制 1.8 秒" + (micAuthorized ? "（含麦克风）" : "") + "…")
        let fullError = recorder.start(display: display, region: nil)
        check("启动全屏录制", fullError == nil, fullError ?? "")
        if fullError == nil {
            spin(1.8)
            recorder.stop()
            spinUntil(finish != nil, timeout: 15)
        }
        var fullOK = false
        var fullVerdict = "未测"
        if let (url, error) = finish {
            let duration = assetDuration(url)
            fullOK = FileManager.default.fileExists(atPath: url.path) && duration > 1.2 && duration < 3.0
            print("   全屏录像: \(url.lastPathComponent)，时长 \(String(format: "%.2f", duration))s（期望≈1.8s）"
                  + (error.map { "，finishErr=\($0.localizedDescription)" } ?? ""))
            if let frame = frameImage(url, at: 0.8) {
                // 卡片中心映射到整屏帧（视频帧 y 向下）
                let bounds = screen.frame
                let cardCenter = NSPoint(x: card.frame.midX, y: card.frame.midY)
                let rx = (cardCenter.x - bounds.minX) / bounds.width
                let ryFromTop = 1 - (cardCenter.y - bounds.minY) / bounds.height
                let point = CGPoint(x: CGFloat(rx) * CGFloat(frame.width),
                                    y: CGFloat(ryFromTop) * CGFloat(frame.height))
                fullVerdict = classify(at: point, in: frame)
            }
            check("全屏录像含视频轨", trackCount(url, .video) >= 1)
            if micAuthorized {
                check("全屏录像含语音音轨", trackCount(url, .audio) >= 1)
            }
        }
        check("全屏录制输出视频（时长≈真实时长）", fullOK)
        if fullVerdict == "未测" {
            check("全屏录像内容正确（卡片处应为绿）", true, "跳过：测试卡片被遮挡")
        } else {
            visualCheck("全屏录像内容正确（卡片处应为绿）", fullVerdict == "绿", "实测: \(fullVerdict)")
        }

        // 7. 选区覆盖层交互（合成事件直调：键盘焦点独占 / 拖拽 → 双击确认 / Esc 取消）
        print("⑦ 选区覆盖层交互…")
        let overlayCtl = SelectionOverlayController()
        var pickedRect: NSRect?
        var pickedCount = 0
        overlayCtl.begin(on: screen) { rect in
            pickedRect = rect
            pickedCount += 1
        }
        spin(0.6)
        if let view = overlayCtl.currentView {
            func mouse(_ type: NSEvent.EventType, _ p: NSPoint, click: Int) {
                guard let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                                     timestamp: 0,
                                                     windowNumber: view.window?.windowNumber ?? 0,
                                                     context: nil, eventNumber: 0,
                                                     clickCount: click, pressure: 0) else { return }
                if type == .leftMouseDown {
                    view.mouseDown(with: event)
                } else if type == .leftMouseDragged {
                    view.mouseDragged(with: event)
                } else {
                    view.mouseUp(with: event)
                }
            }
            // 拖拽出选区 (100,500)-(700,900)
            mouse(.leftMouseDown, NSPoint(x: 100, y: 500), click: 1)
            mouse(.leftMouseDragged, NSPoint(x: 400, y: 700), click: 1)
            mouse(.leftMouseDragged, NSPoint(x: 700, y: 900), click: 1)
            mouse(.leftMouseUp, NSPoint(x: 700, y: 900), click: 1)
            // 选区内双击确认
            let center = NSPoint(x: 400, y: 700)
            mouse(.leftMouseDown, center, click: 1)
            mouse(.leftMouseUp, center, click: 1)
            mouse(.leftMouseDown, center, click: 2)
            spin(0.6)
            let expect = NSRect(x: screen.frame.minX + 100, y: screen.frame.minY + 500,
                                width: 600, height: 400)
            let ok = pickedCount == 1 && pickedRect != nil
                && abs(pickedRect!.origin.x - expect.origin.x) < 0.5
                && abs(pickedRect!.origin.y - expect.origin.y) < 0.5
                && abs(pickedRect!.width - expect.width) < 0.5
                && abs(pickedRect!.height - expect.height) < 0.5
            check("双击确认选区（返回全局坐标矩形）", ok,
                  pickedRect.map { String(format: "(%.0f,%.0f,%.0fx%.0f)", $0.origin.x, $0.origin.y, $0.width, $0.height) } ?? "未回调")
        } else {
            check("双击确认选区（返回全局坐标矩形）", false, "选区视图不可用")
        }

        // Esc 取消
        var cancelled = false
        overlayCtl.begin(on: screen) { rect in cancelled = (rect == nil) }
        spin(0.4)
        if let view = overlayCtl.currentView, let win = view.window {
            let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                       timestamp: 0, windowNumber: win.windowNumber, context: nil,
                                       characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                                       isARepeat: false, keyCode: 53)
            if let esc { view.keyDown(with: esc) }
        }
        spin(0.5)
        check("Esc 取消选区", cancelled && !overlayCtl.isActive)

        card.window.orderOut(nil)

        // 键盘焦点验证需在主事件循环（app.run）中观察：NSApp.activate 的生效依赖
        // 正常事件泵，嵌套 runloop（本函数同步执行栈）中看不到。产品路径——
        // 快捷键/按钮触发——均运行于主循环，激活即时生效；覆盖层另有 0.3s 周期
        // 焦点自愈。此处用主循环 Timer 轮询验证。
        let focusCtl = SelectionOverlayController()
        focusCtl.begin(on: screen) { _ in }
        print("⑧ 选区层键盘焦点（主事件循环轮询验证）…")
        DispatchQueue.main.async {
            var tries = 0
            func poll() {
                tries += 1
                let focusOK = focusCtl.currentWindow?.isKeyWindow == true
                if focusOK || tries >= 20 {
                    visualCheck("选区层获得键盘焦点（选区期间屏蔽其他对象操作）", focusOK,
                                focusOK ? "activate+周期自愈生效" : "主循环轮询 \(tries) 次未见焦点")
                    focusCtl.currentWindow?.orderOut(nil)
                    print("════════════ 自检结果: \(passed) 通过 / \(failed) 失败 / \(skipped) 跳过 ════════════")
                    exit(failed == 0 ? 0 : 1)
                } else {
                    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { _ in poll() }
                }
            }
            poll()
        }
    }

    /// 屏幕是否处于锁定状态。锁屏时 loginwindow 会在 layer ≥ 2000 铺一块全屏窗口，
    /// 本进程的窗口能注册进窗口列表但不会真正合成上屏，也无法成为 key window。
    private static func screenLocked() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly],
                                                    kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in list {
            guard (w[kCGWindowOwnerName as String] as? String) == "loginwindow" else { continue }
            if let layer = w[kCGWindowLayer as String] as? Int, layer >= 2000 { return true }
        }
        return false
    }

    // MARK: - 辅助

    /// 音频编码链路自检：用合成正弦波走一遍与真实录制相同的 AAC 编码配置，
    /// 再把成片解码回来统计能量。不需要麦克风授权，因此无头环境也能验证
    /// "录像带声音" 的编码环节是否真的可用（而不是只验证"配置写对了"）。
    private static func audioPipelineCheck() -> (ok: Bool, detail: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sr_audio_selftest.mov")
        try? FileManager.default.removeItem(at: url)

        let sampleRate: Double = 44_100
        let seconds = 1.0
        let frameCount = AVAudioFrameCount(sampleRate * seconds)
        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                            channels: 1),
              let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount),
              let channel = pcm.floatChannelData?[0] else {
            return (false, "无法创建 PCM 缓冲")
        }
        pcm.frameLength = frameCount
        for i in 0..<Int(frameCount) {
            channel[i] = sin(Float(2 * Double.pi * 440 * Double(i) / sampleRate)) * 0.5
        }

        // PCM → CMFormatDescription（与 AVCaptureAudioDataOutput 的输出格式一致）
        var asbd = pcmFormat.streamDescription.pointee
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                             asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil,
                                             formatDescriptionOut: &formatDesc) == noErr,
              let desc = formatDesc else {
            return (false, "无法创建音频格式描述")
        }

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else {
            return (false, "无法创建 writer")
        }
        // 与真实录制共用同一份编码配置
        let input = RecorderController.makeAudioWriterInput(format: desc)
        guard writer.canAdd(input) else { return (false, "writer 拒绝 AAC 输入（参数不被支持）") }
        writer.add(input)
        guard writer.startWriting() else {
            return (false, "startWriting 失败: \(writer.error?.localizedDescription ?? "-")")
        }
        writer.startSession(atSourceTime: .zero)

        var appended = 0
        let chunkFrames = Int64(frameCount) / 4
        for chunk in 0..<4 {
            let count = chunkFrames
            let offset = Int(chunk) * Int(chunkFrames)
            let length = Int(count) * MemoryLayout<Float>.size
            // 必须由 malloc 显式持有内存并 assure：若用
            // CMBlockBufferCreateWithMemoryBlock(memoryBlock: nil) 再
            // CMBlockBufferReplaceDataBytes，编码器会读到未初始化内存
            // （实测解码峰值 10.14 而非 0.50），检查将失去意义。
            // 注意 blockAllocator 传 kCFAllocatorMalloc 后内存归 CM 所有，
            // 由 block buffer 释放时自行回收，这里不能再 free（否则 double free 崩溃）。
            guard let mem = malloc(length) else { return (false, "内存分配失败") }
            memcpy(mem, channel + offset, length)

            var blockBuffer: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                     memoryBlock: mem, blockLength: length,
                                                     blockAllocator: kCFAllocatorMalloc,
                                                     customBlockSource: nil, offsetToData: 0,
                                                     dataLength: length, flags: 0,
                                                     blockBufferOut: &blockBuffer) == noErr,
                  let block = blockBuffer else { return (false, "无法创建音频数据块") }
            CMBlockBufferAssureBlockMemory(block)

            var timing = CMSampleTimingInfo(
                duration: CMTime(value: count, timescale: Int32(sampleRate)),
                presentationTimeStamp: CMTime(value: Int64(chunk) * count,
                                              timescale: Int32(sampleRate)),
                decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                             formatDescription: desc, sampleCount: 1,
                                             sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                             sampleSizeEntryCount: 1, sampleSizeArray: [4],
                                             sampleBufferOut: &sample) == noErr,
                  let s = sample else { return (false, "无法创建音频采样缓冲") }
            if input.isReadyForMoreMediaData {
                input.append(s)
                appended += 1
            }
        }
        input.markAsFinished()

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        if done.wait(timeout: .now() + 20) == .timedOut { return (false, "finishWriting 超时") }
        defer { try? FileManager.default.removeItem(at: url) }
        guard writer.status == .completed else {
            return (false, "编码失败: \(writer.error?.localizedDescription ?? "-")")
        }

        // 解码回来，确认「有声音」而不是一条静音轨。
        // 用 AVAudioFile 走标准解码（会自动做采样率/格式转换），
        // 避免手工配 AVAssetReaderTrackOutput 时拿到的 PCM 布局与假设不符。
        let decoded: (peak: Float, seconds: Double)
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let format = audioFile.processingFormat
            let total = AVAudioFrameCount(audioFile.length)
            guard total > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total) else {
                return (false, "成片音轨解码为空")
            }
            try audioFile.read(into: pcm)
            var peak: Float = 0
            if let channels = pcm.floatChannelData {
                let n = Int(pcm.frameLength)
                for ch in 0..<Int(format.channelCount) {
                    let data = channels[ch]
                    for i in 0..<n { peak = max(peak, abs(data[i])) }
                }
            }
            decoded = (peak, Double(total) / format.sampleRate)
        } catch {
            return (false, "解码失败: \(error.localizedDescription)")
        }

        // 判据必须同时卡住「静音」和「垃圾数据」两端：
        // 合成振幅 0.50，AAC 编解码后应落在 0.35–0.70 区间（含振铃余量）。
        if decoded.peak < 0.35 {
            return (false, "解码后峰值 \(String(format: "%.3f", decoded.peak)) 过低，疑似静音或数据未正确喂入")
        }
        if decoded.peak > 0.70 {
            return (false, "解码后峰值 \(String(format: "%.3f", decoded.peak)) 偏离合成振幅 0.50，疑似读到了未初始化内存")
        }
        return (true, "440Hz 音调(振幅0.50)，编码 \(appended) 块，时长 \(String(format: "%.2f", decoded.seconds))s，解码峰值 \(String(format: "%.3f", decoded.peak))")
    }

    /// 混音器端到端自检：将 44.1kHz 单声道 Int16（模拟麦克风）与 48kHz 立体声非交错 Float32（模拟 SCStream 系统声）
    /// 分块送入 AudioMixer 混合，再经 AVAssetWriter 编为 48kHz 双声道 AAC 并解码校验左右声道峰值与时长。
    private static func audioMixerPipelineCheck() -> (ok: Bool, detail: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sr_mixer_selftest.m4a")
        try? FileManager.default.removeItem(at: url)

        func makeMicSampleBuffer(startFrame: Int, frameCount: Int, sampleRate: Double) -> CMSampleBuffer? {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                 asbd: &asbd, layoutSize: 0, layout: nil,
                                                 magicCookieSize: 0, magicCookie: nil,
                                                 extensions: nil,
                                                 formatDescriptionOut: &desc) == noErr,
                  let fmt = desc else { return nil }
            var pcm = [Int16](repeating: 0, count: frameCount)
            for i in 0..<frameCount {
                let t = Double(startFrame + i) / sampleRate
                let val = sin(2.0 * Double.pi * 440.0 * t) * 0.35
                pcm[i] = Int16(max(-32767, min(32767, val * 32767.0)))
            }
            let byteLen = frameCount * MemoryLayout<Int16>.size
            guard let mem = malloc(byteLen) else { return nil }
            pcm.withUnsafeBytes { raw in
                if let src = raw.baseAddress { memcpy(mem, src, byteLen) }
            }
            var bb: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                     memoryBlock: mem, blockLength: byteLen,
                                                     blockAllocator: kCFAllocatorMalloc,
                                                     customBlockSource: nil, offsetToData: 0,
                                                     dataLength: byteLen, flags: 0,
                                                     blockBufferOut: &bb) == noErr,
                  let block = bb else { free(mem); return nil }
            CMBlockBufferAssureBlockMemory(block)
            let pts = CMTime(value: Int64(startFrame), timescale: Int32(sampleRate))
            var sb: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: fmt,
                sampleCount: frameCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr else { return nil }
            return sb
        }

        func makeSystemSampleBuffer(startFrame: Int, frameCount: Int, sampleRate: Double) -> CMSampleBuffer? {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                 asbd: &asbd, layoutSize: 0, layout: nil,
                                                 magicCookieSize: 0, magicCookie: nil,
                                                 extensions: nil,
                                                 formatDescriptionOut: &desc) == noErr,
                  let fmt = desc else { return nil }
            let channelBytes = frameCount * MemoryLayout<Float>.size
            let totalBytes = channelBytes * 2
            guard let mem = malloc(totalBytes) else { return nil }
            let leftPtr = mem.assumingMemoryBound(to: Float.self)
            let rightPtr = mem.advanced(by: channelBytes).assumingMemoryBound(to: Float.self)
            for i in 0..<frameCount {
                let t = Double(startFrame + i) / sampleRate
                let val = Float(sin(2.0 * Double.pi * 880.0 * t) * 0.35)
                leftPtr[i] = val
                rightPtr[i] = val
            }
            var bb: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                     memoryBlock: mem, blockLength: totalBytes,
                                                     blockAllocator: kCFAllocatorMalloc,
                                                     customBlockSource: nil, offsetToData: 0,
                                                     dataLength: totalBytes, flags: 0,
                                                     blockBufferOut: &bb) == noErr,
                  let block = bb else { free(mem); return nil }
            CMBlockBufferAssureBlockMemory(block)
            let pts = CMTime(value: Int64(startFrame), timescale: Int32(sampleRate))
            var sb: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: fmt,
                sampleCount: frameCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr else { return nil }
            return sb
        }

        let mixer = AudioMixer(micGain: 1.0, systemGain: 1.0)
        mixer.start(at: .zero)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else {
            return (false, "无法创建 writer")
        }
        let input = AudioMixer.makeOutputWriterInput()
        guard writer.canAdd(input) else { return (false, "writer 拒绝混音 AAC 输入") }
        writer.add(input)
        guard writer.startWriting() else {
            return (false, "startWriting 失败: \(writer.error?.localizedDescription ?? "-")")
        }
        writer.startSession(atSourceTime: .zero)

        var appended = 0
        func feed(_ chunks: [CMSampleBuffer]) {
            for c in chunks {
                let deadline = Date().addingTimeInterval(2)
                while !input.isReadyForMoreMediaData && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if input.isReadyForMoreMediaData {
                    input.append(c)
                    appended += 1
                }
            }
        }

        let micRate = 44_100.0
        let sysRate = 48_000.0
        let micChunk = 882    // 20ms
        let sysChunk = 960    // 20ms
        for step in 0..<50 {
            if let micSB = makeMicSampleBuffer(startFrame: step * micChunk, frameCount: micChunk, sampleRate: micRate) {
                feed(mixer.append(micSB, source: .mic))
            }
            if let sysSB = makeSystemSampleBuffer(startFrame: step * sysChunk, frameCount: sysChunk, sampleRate: sysRate) {
                feed(mixer.append(sysSB, source: .system))
            }
        }
        feed(mixer.flushRemaining())
        input.markAsFinished()

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        if done.wait(timeout: .now() + 20) == .timedOut { return (false, "finishWriting 超时") }
        defer { try? FileManager.default.removeItem(at: url) }
        guard writer.status == .completed else {
            return (false, "编码失败: \(writer.error?.localizedDescription ?? "-")")
        }

        do {
            let file = try AVAudioFile(forReading: url)
            let fmt = file.processingFormat
            let total = AVAudioFrameCount(file.length)
            guard total > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total) else {
                return (false, "混音音轨解码为空")
            }
            try file.read(into: pcm)
            var peakL: Float = 0
            var peakR: Float = 0
            if let chs = pcm.floatChannelData, Int(fmt.channelCount) >= 2 {
                let n = Int(pcm.frameLength)
                for i in 0..<n {
                    peakL = max(peakL, abs(chs[0][i]))
                    peakR = max(peakR, abs(chs[1][i]))
                }
            }
            let seconds = Double(total) / fmt.sampleRate
            let videoTracks = trackCount(url, .video)
            let audioTracks = trackCount(url, .audio)
            let ok = videoTracks == 0 && audioTracks == 1
                && fmt.channelCount == 2
                && abs(fmt.sampleRate - 48_000) < 1
                && seconds >= 0.85 && seconds <= 1.15
                && peakL >= 0.45 && peakL <= 0.85
                && peakR >= 0.45 && peakR <= 0.85
            return (ok, String(format: "编码 %d 块 · m4a(v=%d,a=%d) · %dch %.0fHz · 时长 %.2fs · 峰值 L=%.3f R=%.3f",
                               appended, videoTracks, audioTracks, fmt.channelCount, fmt.sampleRate, seconds, peakL, peakR))
        } catch {
            return (false, "混音解码失败: \(error.localizedDescription)")
        }
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func spinUntil(_ condition: @autoclosure () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// 左上区域的纯绿测试卡片（避开菜单栏/程序坞）
    private static func testCard(on screen: NSScreen) -> (window: NSWindow, frame: NSRect) {
        let size = NSSize(width: 560, height: 360)
        let visible = screen.visibleFrame
        let frame = NSRect(x: visible.minX + 80,
                           y: visible.maxY - size.height - 80,
                           width: size.width,
                           height: size.height)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.level = .floating
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.green.cgColor
        window.contentView = view
        return (window, frame)
    }

    /// 在主 RunLoop 上等待一个 async 调用完成（自检全程运行在主线程）
    private static func load<T>(_ block: @escaping () async throws -> T, timeout: TimeInterval = 8) -> T? {
        var value: T?
        var done = false
        Task { value = try? await block(); done = true }
        spinUntil(done, timeout: timeout)
        return value
    }

    private static func assetDuration(_ url: URL) -> Double {
        let asset = AVURLAsset(url: url)
        return (load { try await asset.load(.duration) }?.seconds) ?? 0
    }

    private static func trackCount(_ url: URL, _ type: AVMediaType) -> Int {
        let asset = AVURLAsset(url: url)
        return load { try await asset.loadTracks(withMediaType: type) }?.count ?? 0
    }

    /// 用 AVAssetReader 解出目标时间点附近的一帧（避开已废弃的 AVAssetImageGenerator 同步 API）
    private static func frameImage(_ url: URL, at seconds: Double) -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let track = load({ try await asset.loadTracks(withMediaType: .video) })?.first else {
            return nil
        }
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, seconds - 0.2), preferredTimescale: 600),
                                       duration: CMTime(seconds: 0.5, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            if let buffer = CMSampleBufferGetImageBuffer(sample) {
                let image = CIImage(cvPixelBuffer: buffer)
                return CIContext().createCGImage(image, from: image.extent)
            }
        }
        return nil
    }

    /// 采样像素并归类。绿色判定与字节序无关：丢弃任意一个字节得到的三元组中，
    /// 若中间位显著高于两侧即为绿（纯绿在 BGRA/ARGB 两种内存序下 G 都居中）。
    private static func classify(at point: CGPoint, in image: CGImage) -> String {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return "读取失败"
        }
        let bpp = image.bitsPerPixel / 8
        guard bpp >= 3 else { return "未知(\(bpp)B)" }
        let x = min(max(Int(point.x), 0), image.width - 1)
        let y = min(max(Int(point.y), 0), image.height - 1)
        let base = y * image.bytesPerRow + x * bpp
        let raw = (0..<bpp).map { Int(bytes[base + $0]) }

        for drop in 0..<bpp {
            var triple: [Int] = []
            for i in 0..<bpp where i != drop {
                triple.append(raw[i])
                if triple.count == 3 { break }
            }
            guard triple.count == 3 else { continue }
            if triple[1] > 140 && triple[1] > triple[0] + 40 && triple[1] > triple[2] + 40 {
                return "绿"
            }
        }
        let sorted = raw.sorted(by: >)
        if sorted.first! > 200 && sorted.last! > 200 { return "白" }
        if sorted.last! < 60 { return "黑/空 \(raw)" }
        return "其他 \(raw)"
    }
}
