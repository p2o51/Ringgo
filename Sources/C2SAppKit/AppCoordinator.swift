import AppKit
import Combine
import ScreenCaptureKit
import C2SCore

/// 全局状态机与模块接线(features §6 架构):
/// idle → (蓄力,可取消) → capturing → overlayActive,同一入口去重。
@MainActor
public final class AppCoordinator: ObservableObject {

    public enum Phase: Equatable { case idle, capturing, overlayActive }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var multitouchStatus: MultitouchTriggerStatus = .disabled
    /// F25 录制会话状态(菜单栏据此切换「录制屏幕…」/「开始录制」/「停止录制」)。
    public enum RecordingStatus: Equatable { case idle, ready, recording, busy }
    @Published public private(set) var recordingStatus: RecordingStatus = .idle

    public let settings: SettingsStore
    public let capture = CaptureService()
    private let hotkeys = HotkeyManager()
    private let multitouch = MultitouchTrigger()
    private let pointerShake = PointerShakeTrigger()
    private let ocr = OCRService()
    private let barcode = BarcodeService()
    private let search = SearchService()
    private let overlay = OverlayWindowController()
    /// F21 托盘 + F20 产物管线(lazy:依赖 init 注入的 settings)。
    private lazy var tray = QuickAccessTray(settings: settings)
    private lazy var shotPipeline = ShotPipeline(settings: settings, tray: tray)
    /// F23 钉图(托盘 📌 / 编辑器 📌 进入)。
    private lazy var pinManager = PinManager(settings: settings)
    /// F22 标注编辑器(托盘点击/✏️ 进入)。
    private lazy var editorManager = AnnotationEditorManager(settings: settings, tray: tray,
                                                             pinManager: pinManager)
    /// F25 录制(GIF / 视频 / 实况照片)与托盘里录制产物的预览窗。
    private lazy var recording = RecordingController(settings: settings)
    private lazy var recordingPreview = RecordingPreviewManager()

    /// 当前覆盖层会话模式(触发点定死;spec §1 热键定意图)。
    private var overlayMode: OverlayMode = .search
    /// F20 会话级 SCWindow 快照(整窗实抓用;与抓屏并行现拉,spec S1)。
    private var shotSCWindowsTask: Task<[UInt32: SCWindow], Never>?

    private var previousApp: NSRunningApplication?
    /// 晃动唤起的晃动中心(AppKit 全局坐标):覆盖层出来后在这一点落一次轻点。
    private var pendingFocusPoint: CGPoint?
    private var ocrTask: Task<Void, Never>?
    private var windowSnapshotTask: Task<Void, Never>?
    private var barcodeTask: Task<Void, Never>?
    private var lensPreparationTask: Task<Void, Never>?
    private var oneShotTask: Task<Void, Never>?
    private var oneShotGeneration = 0
    /// 正在用的 AI 模式翻译(握着一个看不见的 WebView)。
    private var oneShotAIMode: AIModeTranslationEngine?
    private var speculativeCapture: Task<CaptureResult, Error>?
    private var overlaySessionID = 0
    private var settingsSink: AnyCancellable?
    /// 划词设置(独立 store)变更 → 重新注册 ⌥S 热键。
    private var selectionSettingsSink: AnyCancellable?
    private var workspaceSinks: Set<AnyCancellable> = []
    private var currentCapture: CaptureResult?
    private var lastTextQuery: String?
    private var lastImageSearchRect: CGRect?
    /// 等 Lens 会话 URL(vsrid)就绪后要以 multisearch 挂上的查询
    /// (F11 整屏提问 / F15 图片可视化与编辑共用)。
    private struct PendingLensPrompt {
        /// 真实查询(可能是 prompt 包装)。
        let query: String
        /// 药丸显示文本(nil = 只显示缩略图)。
        let pillText: String?
        let chip: QueryModeChip?
        let aiMode: Bool
        var model: AIModeModel = .default
    }
    private var pendingLensPrompt: PendingLensPrompt?
    /// 当前 prompt 模式(翻译/可视化/编辑;nil = 普通搜索)。决定搜索框
    /// 提交时的重新包装路由;任何新普通搜索都退出模式。
    private var promptMode: QueryPromptMode?
    /// 当前圈图的 Lens 会话结果页 URL(带 vsrid;新搜索时清空)。
    /// 图片可视化/编辑在它之上 multisearch,绝不能用上一张图的旧会话。
    private var lensSessionURL: URL?
    /// 当前圈图的初始纯 Lens 识图结果页 URL（未叠 prompt 前的基线，供图片工具开关退出时还原）。
    private var baseLensURL: URL?
    /// 划词翻译 / 问 AI 入口钩子（供划词模块注册；nil 时平滑回退到圈选屏幕）。
    public var onLookupSelection: (() -> Void)?
    /// 药丸缩略图:圈出的图的查询上下文(与文字 query 对等),错误卡/重试期间保留。
    private var lastLensThumbnail: CGImage?
    private var lensAttempt = 0
    /// 语音提问是否从选区右下角发起（true = 识别提交后自动附带当前圈选图片或文字）。
    private var voiceStartedForSelection = false

    public init(settings: SettingsStore) {
        self.settings = settings
    }

    public func start() {
        capture.prewarm()
        // 空闲期预热 1 个轻量 WKWebView + Google/Lens DNS/TLS 握手，消除首次搜图/搜字的 WebContent 冷启。
        DispatchQueue.main.async {
            WarmWebViewPool.shared.warmUp()
        }
        tray.onOpenItem = { [weak self] item in
            guard let self else { return }
            // spec S3:覆盖层还在(圈选 📸 后点托盘)→ 先退覆盖层再开编辑器,
            // 否则编辑器窗口开在 .screenSaver 覆盖层下面不可见(非会话期 no-op)
            self.dismissOverlay(immediate: true)
            if item.recording != nil {
                self.recordingPreview.open(item) // 录制产物:播放 / 剪辑,不进标注编辑器
            } else {
                self.editorManager.open(item)
            }
        }
        tray.onItemRemoved = { [weak self] item in self?.recordingPreview.close(itemID: item.id) }
        recordingPreview.onItemChanged = { [weak self] in self?.tray.refreshLayout() }
        recording.onDeliver = { [weak self] item, screenFrame in
            self?.tray.add(item, on: screenFrame)
        }
        recording.onPhaseChange = { [weak self] phase in
            switch phase {
            case .idle: self?.recordingStatus = .idle
            case .ready: self?.recordingStatus = .ready
            case .recording: self?.recordingStatus = .recording
            case .starting, .finishing: self?.recordingStatus = .busy
            }
        }
        tray.onPinItem = { [weak self] item in self?.pinManager.pin(item: item) }
        pinManager.onAnnotate = { [weak self] item in
            guard let self else { return }
            self.dismissOverlay(immediate: true)
            self.editorManager.open(item)
        }
        hotkeys.onEvent = { [weak self] event in self?.handle(event) }
        hotkeys.onError = { [weak self] message in self?.showHotkeyError(message) }
        if onLookupSelection == nil {
            onLookupSelection = { [weak self] in self?.lookUpSelection() }
        }
        multitouch.onFirstTap = { [weak self] in self?.prewarmCapture() }
        multitouch.onDoubleTap = { [weak self] in self?.handle(.threeFingerDoubleTap) }
        pointerShake.onPrimed = { [weak self] in
            guard let self, self.phase == .idle else { return }
            self.prewarmCapture() // 第一个来回:预热抓屏,晃完即冻结
        }
        pointerShake.onShake = { [weak self] point in self?.handle(.pointerShake(point)) }
        applyTriggerSettings()
        hotkeys.start()
        installMultitouchLifecycleObservers()
        // 设置变更 → 重新应用触发配置(objectWillChange 在变更前发出,故异步一拍后读取)
        settingsSink = settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.applyTriggerSettings() }
            }
        selectionSettingsSink = SelectionTranslateSettings.shared.hotkeyChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // @Published 在 willSet 发出:异步一拍再读,拿到的才是新值
                DispatchQueue.main.async { self?.applyTriggerSettings() }
            }
    }

    /// 菜单栏「圈选屏幕」。
    public func captureNow() { handle(.menuBar) }

    /// 菜单栏「划词翻译 / 问 AI」：有划词模块回调时调用之，否则平滑退回圈选屏幕。
    public func lookupSelectionNow() {
        if let onLookupSelection {
            onLookupSelection()
        } else {
            captureNow()
        }
    }

    /// F20 菜单栏「截图」/ `c2s://shot`。
    public func shotNow() { handle(.shotMenu) }

    /// F25 菜单栏「录制屏幕 / 停止录制」/ `c2s://record`(与录制热键同一语义)。
    public func recordNow() { handle(.recordMenu) }

    /// F20 直拍当前屏全屏(菜单栏「截取全屏」/ `c2s://shot?mode=full`,不进覆盖层)。
    /// afterMenuFade:菜单触发延迟 ~180ms 等菜单淡出,避免拍到残影(spec S1)。
    public func shotFullScreenNow(afterMenuFade: Bool = false) {
        guard phase == .idle else { return }
        phase = .capturing
        Task { @MainActor [weak self] in
            guard let self else { return }
            if afterMenuFade {
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            self.tray.hideForCapture() // 托盘不入镜(spec §10)
            do {
                let result = try await self.capture.captureScreenUnderMouse()
                self.tray.restoreAfterCapture()
                self.phase = .idle
                self.shotPipeline.deliver(.init(image: result.image,
                                                pointSize: result.context.pointSize,
                                                forcePNG: false,
                                                originGlobal: result.context.screenFrame),
                                          on: result.context.screenFrame)
            } catch {
                self.tray.restoreAfterCapture()
                self.phase = .idle
                self.showCaptureError(error)
            }
        }
    }

    /// 菜单 hover / 打开时预热抓屏管线(features F1)。
    public func prewarmCapture() { capture.prewarm() }

    /// 设置页开始录制新快捷键：暂停 Carbon 热键与蓄力监听，避免自触发覆盖层。
    public func beginHotkeyRecording() {
        hotkeys.suspend()
    }

    /// 录制结束：先同步最新配置，再恢复全局触发。
    public func endHotkeyRecording() {
        hotkeys.apply(config: effectiveTriggerConfig)
        hotkeys.resume()
    }

    public func retryMultitouch() {
        multitouch.stop()
        applyMultitouchSetting()
    }

    private func applyTriggerSettings() {
        hotkeys.apply(config: effectiveTriggerConfig)
        applyMultitouchSetting()
        if settings.pointerShakeEnabled {
            pointerShake.start()
        } else {
            pointerShake.stop()
        }
    }

    private func applyMultitouchSetting() {
        guard settings.multitouchEnabled else {
            multitouch.stop()
            multitouchStatus = .disabled
            return
        }
        multitouchStatus = multitouch.start()
    }

    private func installMultitouchLifecycleObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.settings.multitouchEnabled else { return }
                self.multitouch.stop()
                self.multitouchStatus = .sleeping
            }
            .store(in: &workspaceSinks)

        center.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.settings.multitouchEnabled else { return }
                self.retryMultitouch()
            }
            .store(in: &workspaceSinks)
    }

    // MARK: - 触发

    private func handle(_ event: TriggerEvent) {
        switch event {
        case .hotkey, .menuBar, .doubleShift, .threeFingerDoubleTap:
            // 开关语义(v3.1):覆盖层已开 → 再按 = 关闭。
            // 轻点已不再退出(点空白=新框,对齐原版),鼠标党靠热键/Esc 离场。
            // 跨模式互斥(spec S1):截图会话中按圈选热键 = 先结束再进圈选。
            // immediate:淡出中的旧覆盖层会被拍进新冻结帧(抓屏不排除自家窗口)。
            if phase == .overlayActive {
                let wasShot = overlayMode == .shot
                dismissOverlay(immediate: wasShot)
                if !wasShot { return } // 同模式再按 = 关
            }
            beginCapture(mode: .search)
        case .pointerShake(let point):
            // 不做开关语义:覆盖层/录制会话里晃指针是在操作,不是唤起。
            // 录制中尤其不能弹覆盖层(录 GIF 演示时晃指针很常见)。
            guard phase == .idle, recordingStatus == .idle else { return }
            beginCapture(mode: .search, focusPoint: point)
        case .shotHotkey, .shotMenu:
            if phase == .overlayActive {
                let wasSearch = overlayMode == .search
                dismissOverlay(immediate: wasSearch)
                if !wasSearch { return } // 同模式再按 = 关
            }
            beginCapture(mode: .shot)
        case .shotFullScreen:
            shotFullScreenNow()
        case .selectionHotkey:
            lookUpSelection()
        case .recordHotkey, .recordMenu:
            // 录制会话里:就绪 = 开始,录制中 = 停止;启动/收尾中忽略
            switch recording.phase {
            case .ready, .recording:
                recording.primaryAction()
                return
            case .starting, .finishing:
                return
            case .idle:
                break
            }
            if phase == .overlayActive {
                let wasRecord = overlayMode == .record
                dismissOverlay(immediate: !wasRecord)
                if wasRecord { return } // 同模式再按 = 关
            }
            beginCapture(mode: .record)
        case .chargeBegan:
            // 蓄力的 ~250ms 里并行预抓屏 → 松手即冻结、零空窗(features F1)。
            // 无屏幕录制权限时绝不投机:captureScreenUnderMouse 会触发 TCC 授权弹窗,
            // 而任何 ⌘⇧ 前缀快捷键(⌘⇧Z/⌘⇧4…)按下过程都会路过「恰好 ⌘⇧」状态。
            guard phase == .idle, speculativeCapture == nil,
                  capture.hasScreenRecordingPermission else { return }
            let capture = self.capture
            let tray = self.tray
            speculativeCapture = Task {
                // 缓一拍再拍:⌘⇧ 前缀快捷键大多在此窗口内结束并取消蓄力,
                // 避免每按一次 ⌘⇧Z 就白拍一张全屏。托盘也在这一拍之后才避让
                // (spec §10)——放在 sleep 前会让每次 ⌘⇧Z 都看到托盘闪没闪回。
                try await Task.sleep(nanoseconds: 120_000_000)
                try Task.checkCancellation()
                tray.hideForCapture()
                return try await capture.captureScreenUnderMouse()
            }
        case .chargeFired:
            Haptics.fire() // 蓄力跨过阈值(触控板)
            beginCapture(mode: .search)
        case .chargeCancelled:
            speculativeCapture?.cancel()
            speculativeCapture = nil
            // 只在空闲态恢复:截图会话期间(托盘刻意压住到会话结束)路过的
            // ⌘⇧ 松开不能把托盘放回来挡住点击目标
            if phase == .idle { tray.restoreAfterCapture() }
        }
    }

    private func beginCapture(mode: OverlayMode = .search, focusPoint: CGPoint? = nil) {
        guard phase == .idle else { return } // capturing/overlay 时再触发一律忽略
        phase = .capturing
        overlayMode = mode
        pendingFocusPoint = focusPoint
        overlay.rightClickDismisses = settings.rightClickExitsOverlay
        previousApp = NSWorkspace.shared.frontmostApplication
        tray.hideForCapture() // 冻结帧不含托盘(spec §10:连拍第二张不入镜)
        if mode == .shot {
            // 会话级 SCWindow 快照与抓屏并行现拉(整窗实抓用;不读长寿命缓存,spec S1)
            shotSCWindowsTask?.cancel()
            shotSCWindowsTask = Task { await WindowSnapshotBuilder.freshSCWindows() }
        }
        let pending = speculativeCapture
        speculativeCapture = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: CaptureResult
                if let pending, let speculated = try? await pending.value {
                    result = speculated
                } else {
                    result = try await self.capture.captureScreenUnderMouse()
                }
                // 帧已定格:圈选模式托盘立即回来(📸 投递可见,spec §10);
                // 截图模式保持隐藏到会话结束——托盘层级高于覆盖层,留着会挡住
                // 左下角的窗口点击目标,dismissOverlay 统一恢复。
                if mode == .search { self.tray.restoreAfterCapture() }
                self.presentOverlay(with: result)
            } catch {
                self.tray.restoreAfterCapture()
                self.phase = .idle
                self.showCaptureError(error)
            }
        }
    }

    // MARK: - 覆盖层

    private func presentOverlay(with result: CaptureResult) {
        if overlayMode == .shot {
            presentShotOverlay(with: result)
            return
        }
        if overlayMode == .record {
            presentRecordOverlay(with: result)
            return
        }
        phase = .overlayActive
        overlaySessionID &+= 1
        let sessionID = overlaySessionID
        currentCapture = result
        lastTextQuery = nil
        voiceStartedForSelection = false

        var cb = OverlayWindowController.Callbacks()
        cb.onTextSearch = { [weak self] text in self?.performTextSearch(text) }
        cb.onImageSearch = { [weak self] rect in self?.performImageSearch(overlayRect: rect) }
        cb.onQuerySubmit = { [weak self] text, pageURL in
            self?.handleQuerySubmit(text, currentPageURL: pageURL)
        }
        cb.onAskAboutScreen = { [weak self] question in self?.askAboutScreen(question) }
        cb.onAskAboutSelection = { [weak self] question in self?.askAboutSelection(question) }
        cb.onVoiceInputScreen = { [weak self] in
            self?.voiceStartedForSelection = false
            self?.overlay.toggleVoiceInput()
        }
        cb.onVoiceInputSelection = { [weak self] in
            self?.voiceStartedForSelection = true
            self?.overlay.toggleVoiceInput()
        }
        cb.onVoiceStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .submitted(let spoken):
                let forSelection = self.voiceStartedForSelection
                self.voiceStartedForSelection = false
                if forSelection {
                    self.askAboutSelection(spoken)
                } else {
                    self.askAboutScreen(spoken)
                }
            case .idle, .failed:
                self.voiceStartedForSelection = false
            case .preparing, .listening:
                break
            }
        }
        cb.onCopyImage = { [weak self] rect in self?.copyImageSelection(overlayRect: rect) }
        cb.onLensPageURL = { [weak self] url in self?.handleLensPageURL(url) }
        cb.onToggleTranslateSelection = { [weak self] in self?.toggleSelectionTranslation() }
        cb.onToggleVisualizeSelection = { [weak self] in self?.toggleSelectionVisualization() }
        cb.onTranslateImage = { [weak self] in self?.toggleImageTranslation() }
        cb.onVisualizeImage = { [weak self] in self?.toggleImageVisualization() }
        cb.onSubmitImageEdit = { [weak self] text in self?.performImageEdit(instruction: text) }
        cb.onTranslateScreen = { [weak self] in self?.translateFullScreenViaAI() }
        cb.onVisualizeScreen = { [weak self] in self?.visualizeFullScreen() }
        cb.onSubmitScreenEdit = { [weak self] text in self?.editFullScreen(instruction: text) }
        cb.onCustomScreenTool = { [weak self] tool in self?.runFullScreenCustomTool(tool) }
        cb.onCustomTool = { [weak self] tool in self?.toggleCustomTool(tool) }
        cb.onClearPromptMode = { [weak self] in self?.clearPromptMode() }
        cb.onShootSelection = { [weak self] rect in self?.shootSelection(overlayRect: rect) }
        cb.onFocusedOCR = { [weak self] rect in
            await self?.focusedOCR(overlayRect: rect) ?? []
        }
        cb.onQuickPendingOCR = { [weak self] rect in
            await self?.quickPendingOCR(overlayRect: rect) ?? []
        }
        cb.onLensBlocked = { [weak self] reason in self?.handleLensBlocked(reason) }
        cb.onLensFailure = { [weak self] reason in self?.handleLensFailure(reason) }
        cb.onDismiss = { [weak self] in self?.dismissOverlay() }
        overlay.present(capture: result,
                        callbacks: cb,
                        tools: settings.tools,
                        reduceEffects: settings.reduceEffects,
                        translationTargetCode: settings.translationTargetCode.isEmpty
                            ? SelectionTranslateSettings.shared.targetLanguage
                            : settings.translationTargetCode,
                        onSetDefaultTranslationTarget: { [weak self] code in
                            self?.settings.translationTargetCode = code
                            SelectionTranslateSettings.shared.defaultTargetLanguage = code
                        })

        // F24 窗口手柄(spec S7):CGWindowListCopyWindowInfo 实测 ~50ms IPC，
        // 移出 MainActor 后台拉取，保证覆盖层打开首帧不卡主线程。
        let context = result.context
        let mainHeight = WindowSnapshotBuilder.mainDisplayHeightPoints()
        windowSnapshotTask?.cancel()
        windowSnapshotTask = Task.detached(priority: .userInitiated) { [weak self] in
            let windows = WindowSnapshotBuilder.pickables(for: context,
                                                          mainDisplayHeight: mainHeight)
            guard !Task.isCancelled else { return }
            await self?.applySearchWindows(windows, sessionID: sessionID)
        }

        // 晃动唤起:就地在晃动中心落一次轻点(词 → 选词;其余 → 默认框图搜;
        // OCR 未完成时走 pending,词框到达再定夺——与手动轻点同一条路)
        if let point = pendingFocusPoint {
            pendingFocusPoint = nil
            overlay.focus(atGlobal: point)
        }

        // 全量词框在 detached Task 里算(不占主线程,features F3):
        // 光标所在分块最先跑完并渐进回填，鼠标下方的词 ~0.5s 即可悬停/点击，无需苦等整屏。
        let priorityPoint = context.overlayPoint(fromGlobal: NSEvent.mouseLocation)
        ocrTask?.cancel()
        let image = result.image
        let ocr = self.ocr
        let deliverPartial: @Sendable ([OCRWord]) -> Void = { [weak self] partialWords in
            guard let coordinator = self else { return }
            Task { @MainActor in
                coordinator.applyOCRWords(partialWords, isFinal: false, sessionID: sessionID)
            }
        }
        ocrTask = Task.detached(priority: .userInitiated) { [weak self] in
            let words = await ocr.words(in: image,
                                        context: context,
                                        priorityPoint: priorityPoint,
                                        onPartial: deliverPartial)
            guard !Task.isCancelled else { return }
            await self?.applyOCRWords(words, isFinal: true, sessionID: sessionID)
        }
    }

    private func applySearchWindows(_ windows: [PickableWindow], sessionID: Int) {
        guard overlaySessionID == sessionID, phase == .overlayActive else { return }
        overlay.updateSearchWindows(windows)
    }

    private func applyShotWindows(_ windows: [PickableWindow], sessionID: Int) {
        guard overlaySessionID == sessionID, phase == .overlayActive else { return }
        overlay.updateShotWindows(windows)
    }

    private func applyOCRWords(_ words: [OCRWord], isFinal: Bool, sessionID: Int) {
        guard overlaySessionID == sessionID, phase == .overlayActive else { return }
        overlay.updateWords(words, isFinal: isFinal)
    }

    /// 「改选文字」补刀:裁剪当前截图的选区重跑 OCR(F17,小框小字整屏识别漏)。
    private func focusedOCR(overlayRect: CGRect) async -> [OCRWord] {
        guard let cap = currentCapture else { return [] }
        return await ocr.words(in: cap.image, context: cap.context, focusOn: overlayRect)
    }

    /// 整屏 OCR 尚未完成时的极速落点局部识别（不放大 3×，主进程 GPU 通道独立执行 ~71ms）。
    private func quickPendingOCR(overlayRect: CGRect) async -> [OCRWord] {
        guard let cap = currentCapture else { return [] }
        return await ocr.quickWords(in: cap.image, context: cap.context, around: overlayRect)
    }

    // MARK: - F20 截图模式(spec §2:松手/点击即快门,覆盖层立刻退,不跑 OCR/条码)

    private func presentShotOverlay(with result: CaptureResult) {
        phase = .overlayActive
        overlaySessionID &+= 1
        let sessionID = overlaySessionID
        currentCapture = result

        var cb = OverlayWindowController.ShotCallbacks()
        cb.onRegion = { [weak self] rect in self?.shootRegion(rect) }
        cb.onWindow = { [weak self] win in self?.shootWindow(win) }
        cb.onFullScreen = { [weak self] in self?.shootFrozenFullScreen() }
        cb.onDismiss = { [weak self] in self?.dismissOverlay() }
        overlay.presentShot(capture: result, callbacks: cb, reduceEffects: settings.reduceEffects)

        let context = result.context
        let mainHeight = WindowSnapshotBuilder.mainDisplayHeightPoints()
        windowSnapshotTask?.cancel()
        windowSnapshotTask = Task.detached(priority: .userInitiated) { [weak self] in
            let windows = WindowSnapshotBuilder.pickables(for: context,
                                                          mainDisplayHeight: mainHeight)
            guard !Task.isCancelled else { return }
            await self?.applyShotWindows(windows, sessionID: sessionID)
        }
    }

    // MARK: - F25 录制框选(复用截图覆盖层:拖拽 = 区域、点击 = 窗口、⏎ = 全屏)

    private func presentRecordOverlay(with result: CaptureResult) {
        phase = .overlayActive
        overlaySessionID &+= 1
        let sessionID = overlaySessionID
        currentCapture = result
        let full = CGRect(origin: .zero, size: result.context.pointSize)

        var cb = OverlayWindowController.ShotCallbacks()
        cb.onRegion = { [weak self] rect in self?.prepareRecording(region: rect) }
        cb.onWindow = { [weak self] win in self?.prepareRecording(region: win.frame) }
        cb.onFullScreen = { [weak self] in self?.prepareRecording(region: full) }
        cb.onDismiss = { [weak self] in self?.dismissOverlay() }
        overlay.presentShot(capture: result, callbacks: cb, reduceEffects: settings.reduceEffects,
                            hint: L10n.t("record.hint",
                                         "拖拽选择录制区域 · 点击录制窗口 · ⏎ 全屏 · Esc 取消"),
                            flash: false)
        let context = result.context
        let mainHeight = WindowSnapshotBuilder.mainDisplayHeightPoints()
        windowSnapshotTask?.cancel()
        windowSnapshotTask = Task.detached(priority: .userInitiated) { [weak self] in
            let windows = WindowSnapshotBuilder.pickables(for: context,
                                                          mainDisplayHeight: mainHeight)
            guard !Task.isCancelled else { return }
            await self?.applyShotWindows(windows, sessionID: sessionID)
        }
    }

    /// 选好区域:冻结覆盖层退场,转入录制就绪(外框 + 控制条)。焦点先留在 Ringgo
    /// (控制条要接 ⏎ / Esc),开始录制或取消时才还给原来的应用。
    private func prepareRecording(region: CGRect) {
        guard let cap = currentCapture else { return }
        let returnFocusTo = previousApp
        dismissOverlay(immediate: true, restoreFocus: false)
        recording.prepare(region: region, context: cap.context, returnFocusTo: returnFocusTo)
    }

    /// 快门后的覆盖层退场:留 ~150ms 给闪白动画(减弱动态 = 立即)。
    /// 产物在快门当刻已交付——闪白期间按 Esc/热键只会让这里的延迟退场空转,不丢图。
    private func dismissOverlayAfterShutterFlash() {
        let reduce = settings.reduceEffects
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduce {
            dismissOverlay()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            MainActor.assumeIsolated { self?.dismissOverlay() }
        }
    }

    /// 区域截图:从冻结帧裁剪(所见即所得,spec S2)。
    private func shootRegion(_ rect: CGRect) {
        guard let cap = currentCapture else { return }
        let px = cap.context.pixelRect(fromOverlay: rect)
        guard !px.isNull, px.width >= 2, px.height >= 2,
              let cropped = cap.image.cropping(to: px) else {
            dismissOverlay()
            return
        }
        shotPipeline.deliver(.init(image: cropped, pointSize: rect.size, forcePNG: false,
                                   originGlobal: cap.context.globalRect(fromOverlay: rect)),
                             on: cap.context.screenFrame)
        dismissOverlayAfterShutterFlash()
    }

    /// ⏎ 全屏:整张冻结帧。
    private func shootFrozenFullScreen() {
        guard let cap = currentCapture else { return }
        shotPipeline.deliver(.init(image: cap.image,
                                   pointSize: cap.context.pointSize,
                                   forcePNG: false,
                                   originGlobal: cap.context.screenFrame),
                             on: cap.context.screenFrame)
        dismissOverlayAfterShutterFlash()
    }

    /// 整窗截图:快门时刻单窗实抓(透明圆角+合成阴影;内容以快门时刻为准,
    /// 接受与冻结预览的时差,spec S2)。窗口已消失/实抓失败 → 回退按窗框裁冻结帧。
    private func shootWindow(_ win: PickableWindow) {
        guard let cap = currentCapture else { return }
        let context = cap.context
        let frozen = cap.image
        let overlayFrame = win.frame
        let includeShadow = settings.shotWindowShadow
        let scTask = shotSCWindowsTask
        Task { @MainActor [weak self] in
            guard let self else { return }
            let originGlobal = context.globalRect(fromOverlay: overlayFrame)
            if let scWindow = (await scTask?.value)?[win.windowID],
               let output = try? await WindowCaptureService.capture(window: scWindow,
                                                                    includeShadow: includeShadow) {
                // 产物含阴影外扩边距 → origin 反向外扩,钉图才能「窗口框对齐原位、
                // 阴影向外溢出」(spec S6;不扩会整体偏 ~36pt,审查)
                let insets = output.shadowInsets
                let pinOrigin = CGRect(x: originGlobal.minX - insets.left,
                                       y: originGlobal.minY - insets.bottom,
                                       width: originGlobal.width + insets.left + insets.right,
                                       height: originGlobal.height + insets.top + insets.bottom)
                self.shotPipeline.deliver(.init(image: output.image,
                                                pointSize: output.pointSize,
                                                forcePNG: true, // 透明 alpha,强制 PNG(spec §6)
                                                originGlobal: pinOrigin),
                                          on: context.screenFrame)
                return
            }
            // 回退:无透明、无阴影(spec S2 静默降级)
            let px = context.pixelRect(fromOverlay: overlayFrame)
            guard !px.isNull, let cropped = frozen.cropping(to: px) else { return }
            self.shotPipeline.deliver(.init(image: cropped,
                                            pointSize: overlayFrame.size,
                                            forcePNG: false,
                                            originGlobal: originGlobal),
                                      on: context.screenFrame)
        }
        dismissOverlayAfterShutterFlash()
    }

    private func dismissOverlay(immediate: Bool = false, restoreFocus: Bool = true) {
        guard phase == .overlayActive else { return }
        overlaySessionID &+= 1
        ocrTask?.cancel()
        ocrTask = nil
        windowSnapshotTask?.cancel()
        windowSnapshotTask = nil
        if let image = currentCapture?.image {
            let ocr = self.ocr
            Task { await ocr.clearCache(for: image) }
        }
        barcodeTask?.cancel()
        barcodeTask = nil
        lensPreparationTask?.cancel()
        lensPreparationTask = nil
        cancelOneShot()
        // 只放引用不 cancel:shootWindow 已捕获本地引用,取消会把实抓打断成回退路径
        shotSCWindowsTask = nil
        currentCapture = nil
        lastImageSearchRect = nil
        lastLensThumbnail = nil
        pendingLensPrompt = nil
        promptMode = nil
        lensSessionURL = nil
        baseLensURL = nil
        overlay.dismiss(immediate: immediate)
        phase = .idle
        tray.restoreAfterCapture() // 幂等;shot 会话期间被压住的托盘在此恢复
        if restoreFocus { previousApp?.activate() }
        previousApp = nil
    }

    // MARK: - 搜索路由

    private func performTextSearch(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        lastTextQuery = q
        lensPreparationTask?.cancel()
        lensPreparationTask = nil
        cancelOneShot()
        lastImageSearchRect = nil
        lastLensThumbnail = nil
        pendingLensPrompt = nil
        lensSessionURL = nil
        baseLensURL = nil
        promptMode = nil // 普通搜索 = 退出 prompt 模式
        guard let url = search.textSearchURL(query: q, viewport: overlay.viewportSize) else { return }
        overlay.showResult(.web(url), query: q)
    }

    /// 选区右下角贴身提问框提交：相当于在 AI Mode 输入框里直接发问。
    /// 图片选区 → 带当前图片向 AI Mode 提问；文字选区 → 带当前选中文字向 AI Mode 提问。
    private func askAboutSelection(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        cancelOneShot()
        promptMode = nil

        if lastImageSearchRect != nil || lastLensThumbnail != nil || lensPreparationTask != nil {
            fireLensPrompt(q, pillText: q, chip: nil, aiMode: true)
            return
        }
        if let selected = lastTextQuery, !selected.isEmpty {
            let combined = "\(q)\n\n\(selected)"
            guard let url = SearchURLBuilder.googleSearch(query: combined,
                                                          viewport: overlay.viewportSize,
                                                          aiMode: true) else { return }
            overlay.showResult(.web(url), query: q, chip: nil)
            return
        }
        askAboutScreen(q)
    }

    /// 迷你工具条「翻译」开关：
    /// 使用与划词一致的原生/API 翻译引擎，直接输出干净的一次性结果框（无 AI Mode 网页杂音）；再点退回普通搜索。
    private func toggleSelectionTranslation() {
        guard let text = lastTextQuery, !text.isEmpty else { return }
        if promptMode == .translate {
            performTextSearch(text)
            return
        }
        performSelectionTranslation(of: text)
    }

    /// - Parameters:
    ///   - engineOverride: 只这一次换个引擎(「用本机翻译」),不改设置。
    ///   - resuming: 用户正在上面处理 Google 验证页的那次翻译:显示页面,处理完接着出译文。
    private func performSelectionTranslation(of text: String, downloadModel: Bool = false,
                                             engineOverride: TranslationEngineKind? = nil,
                                             resuming blocked: AIModeTranslationEngine? = nil) {
        let lookupSettings = SelectionTranslateSettings.shared
        let targetCode = currentTranslationTargetCode()
        let targetName = TranslationLanguageOption.option(for: targetCode).displayName
        let source = LanguageGate.detect(text).language
        let req = TranslationRequest(text: String(text.prefix(SelectionLookupController.maxTranslateLength)),
                                     source: source,
                                     target: targetCode)
        let chip = QueryModeChip(mode: .translate, icon: "translate",
                                 label: L10n.f("chip.translate", "翻译 · %@", targetName))
        let pairLabel: String = {
            let srcName = source.map(LanguageCodes.localizedName) ?? L10n.t("lookup.auto_detect", "自动检测")
            return "\(srcName) → \(targetName)"
        }()

        let engineKind: TranslationEngineKind = {
            let kind = engineOverride ?? lookupSettings.engine
            if kind == .apple, #unavailable(macOS 15.0) { return .google }
            return kind
        }()
        let engine: TranslationEngine? = {
            if let blocked { return blocked }
            if engineKind == .googleAIMode {
                let model = settings.tools.tool(id: ToolDefinition.builtInTextTranslateID)?.model ?? .default
                return AIModeTranslationEngine(model: model) { [weak self] in self?.overlay.hiddenPageHost }
            }
            if #available(macOS 15.0, *), let bridge = overlay.oneShotAppleBridge {
                return lookupSettings.makeTextEngine(kind: engineKind, appleBridge: bridge)
            }
            return lookupSettings.makeNetworkEngine(kind: engineKind == .apple ? .google : engineKind)
        }()
        guard let engine else { return }

        promptMode = .translate
        lastTextQuery = text
        if blocked == nil { cancelOneShot() } else { oneShotTask?.cancel(); oneShotGeneration &+= 1 }
        let gen = oneShotGeneration

        let show: @MainActor (OneShotResultContent.Body) -> Void = { [weak self] body in
            guard let self, self.phase == .overlayActive, self.oneShotGeneration == gen else { return }
            self.overlay.showResult(
                .oneShot(OneShotResultContent(title: pairLabel, icon: "translate",
                                              subtitle: engine.kind.displayName, body: body)),
                query: text, chip: chip)
        }
        let retry = OneShotResultContent.Action(title: L10n.t("common.retry", "重试")) { [weak self] in
            self?.performSelectionTranslation(of: text, engineOverride: engineOverride)
        }
        var onDevice: [OneShotResultContent.Action] = []
        if engine.kind == .googleAIMode, #available(macOS 15.0, *) {
            onDevice = [.init(title: L10n.t("lookup.use_on_device", "用本机翻译")) { [weak self] in
                self?.performSelectionTranslation(of: text, engineOverride: .apple)
            }]
        }
        let translating = OneShotResultContent.Body.loading(L10n.t("lookup.translating_plain", "正在翻译…"))

        let pending: Task<TranslationOutput, Error>
        if let blocked, let page = blocked.blockedPage {
            show(.page(page, actions: [retry] + onDevice))
            pending = Task { @MainActor in
                try await blocked.continueAfterBlock(onPassed: { show(translating) }, onPartial: { show(.partial($0)) })
            }
        } else if downloadModel, #available(macOS 15.0, *), let apple = engine as? AppleTranslationEngine {
            show(.loading(L10n.t("lookup.downloading_model", "正在下载语言包…")))
            NSApp.activate(ignoringOtherApps: true)
            pending = Task { @MainActor in try await apple.downloadAndTranslate(req) }
        } else if let streaming = engine as? StreamingTranslationEngine {
            show(translating)
            oneShotAIMode = engine as? AIModeTranslationEngine
            pending = Task { @MainActor in try await streaming.translate(req, onPartial: { show(.partial($0)) }) }
        } else {
            show(translating)
            pending = Task.detached(priority: .userInitiated) { try await engine.translate(req) }
        }

        oneShotTask = Task { @MainActor [weak self] in
            do {
                let output = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: {
                    pending.cancel()
                }
                guard !Task.isCancelled else { return }
                let notes = [SelectionLookupController.clipNote(for: text), output.note].compactMap { $0 }
                show(.text(output.text, note: notes.isEmpty ? nil : notes.joined(separator: "\n")))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let primary: OneShotResultContent.Action
                if case TranslationEngineError.modelNotInstalled = error {
                    primary = .init(title: L10n.t("lookup.download_model", "下载语言包")) { [weak self] in
                        self?.performSelectionTranslation(of: text, downloadModel: true, engineOverride: engineOverride)
                    }
                } else if let aiMode = engine as? AIModeTranslationEngine, aiMode.blockedPage != nil {
                    primary = .init(title: L10n.t("lookup.show_page", "显示页面")) { [weak self] in
                        self?.performSelectionTranslation(of: text, resuming: aiMode)
                    }
                } else {
                    primary = retry
                }
                show(.error(message: TranslationEngineError.userMessage(for: error), actions: [primary] + onDevice))
            }
        }
    }

    /// 结束当前一次性结果(迟到的结果作废,看不见的网页归还)。
    private func cancelOneShot() {
        oneShotTask?.cancel()
        oneShotTask = nil
        oneShotGeneration &+= 1
        oneShotAIMode?.discard()
        oneShotAIMode = nil
    }

    // MARK: - F15 可视化 / 图片编辑(2026-07-03:AI Mode 让 Gemini 出图表或 nano banana 出图)

    /// 迷你工具条「可视化」开关(文字选区,与「翻译」同构):
    /// 开 = prompt 包装 + Google AI Mode,让 Gemini 用可视化图表或 nano banana
    /// 生成图片来可视化选中文字;药丸显示原文(可编辑重发)+ chip。再点 = 退回普通搜索。
    private func toggleSelectionVisualization() {
        guard let text = lastTextQuery, !text.isEmpty else { return }
        if promptMode == .visualize {
            performTextSearch(text)
            return
        }
        performSelectionVisualization(of: text)
    }

    private func performSelectionVisualization(of text: String) {
        let prompt = L10n.f("prompt.visualize_text",
                            "请可视化下面的内容:适合数据或结构就生成可视化图表(信息图/流程图/对比表等),更适合画面就用 nano banana 生成一张图片:\n\n%@",
                            text)
        guard let url = SearchURLBuilder.googleSearch(query: prompt,
                                                      viewport: overlay.viewportSize,
                                                      aiMode: true) else { return }
        promptMode = .visualize
        lastTextQuery = text
        let model = settings.tools.tool(id: ToolDefinition.builtInTextVisualizeID)?.model ?? .default
        overlay.requestAIModeModel(model, for: url)
        overlay.showResult(.web(url), query: text, chip: Self.visualizeChip)
    }

    /// 迷你工具条「翻译」（图片选区，与文字一致的真开关）：
    /// 开启 = 当前 Lens 会话 multisearch + AI Mode 翻译图内文字；再点 = 退回原始 Lens 识图结果。
    private func toggleImageTranslation() {
        if promptMode == .translate {
            returnToBaseLensResult()
            return
        }
        let targetName = currentTranslationTargetName()
        let prompt = L10n.f("prompt.translate_image",
                            "请把这张图片里的所有文字翻译成%@,按原文的结构和顺序输出译文。", targetName)
        promptMode = .translate
        fireLensPrompt(prompt, pillText: nil,
                       chip: QueryModeChip(mode: .translate, icon: "translate",
                                           label: L10n.f("chip.translate", "翻译 · %@", targetName)),
                       aiMode: true)
    }

    /// 迷你工具条「可视化」（图片选区，真开关）：开启 = AI Mode 可视化；再点 = 退回原始 Lens 结果。
    private func toggleImageVisualization() {
        if promptMode == .visualize {
            returnToBaseLensResult()
            return
        }
        let prompt = L10n.t("prompt.visualize_image",
                            "请可视化这张图片的内容:适合数据或结构就生成可视化图表(信息图/流程图/对比表等),更适合画面就用 nano banana 生成一张新图片来呈现。")
        promptMode = .visualize
        fireLensPrompt(prompt, pillText: nil, chip: Self.visualizeChip, aiMode: true)
    }

    /// 运行文字或图片工具（同样遵循真开关语义；文字一次性 Prompt 工具直出干净结果框，无 AI Mode 杂音）。
    private func toggleCustomTool(_ tool: ToolDefinition) {
        let mode = QueryPromptMode.custom(tool.id)
        if promptMode == mode {
            clearPromptMode()
            return
        }
        let targetName = currentTranslationTargetName()
        let chip = QueryModeChip(mode: mode, icon: tool.icon, label: tool.name)
        switch tool.target {
        case .text:
            guard let text = lastTextQuery, !text.isEmpty else { return }
            let prompt = tool.renderPrompt(selection: text, targetLanguage: targetName)
            promptMode = mode
            if tool.outputStyle == .oneShot {
                runOneShotTextTool(tool, selectionText: text, renderedPrompt: prompt, chip: chip)
            } else {
                guard let url = SearchURLBuilder.googleSearch(query: prompt,
                                                              viewport: overlay.viewportSize,
                                                              aiMode: true) else { return }
                overlay.requestAIModeModel(tool.model, for: url)
                overlay.showResult(.web(url), query: text, chip: chip)
            }
        case .image:
            let prompt = tool.renderPrompt(selection: "", targetLanguage: targetName)
            promptMode = mode
            fireLensPrompt(prompt, pillText: nil, chip: chip, aiMode: true)
        }
    }

    private func runOneShotTextTool(_ tool: ToolDefinition,
                                    selectionText: String,
                                    renderedPrompt: String,
                                    chip: QueryModeChip) {
        cancelOneShot()
        let gen = oneShotGeneration
        let lookupSettings = SelectionTranslateSettings.shared

        if let llm = lookupSettings.makeLLMEngine() {
            overlay.showResult(
                .oneShot(OneShotResultContent(title: tool.name,
                                              icon: tool.icon,
                                              subtitle: llm.model,
                                              body: .loading(SelectionLookupController.loadingText(for: tool)))),
                query: selectionText,
                chip: chip
            )
            let pending = Task.detached(priority: .userInitiated) {
                try await llm.runOneShotPrompt(renderedPrompt)
            }
            oneShotTask = Task { @MainActor [weak self] in
                do {
                    let resultText = try await withTaskCancellationHandler {
                        try await pending.value
                    } onCancel: {
                        pending.cancel()
                    }
                    guard let self, !Task.isCancelled,
                          self.phase == .overlayActive,
                          self.oneShotGeneration == gen else { return }
                    self.overlay.showResult(
                        .oneShot(OneShotResultContent(title: tool.name,
                                                      icon: tool.icon,
                                                      subtitle: llm.model,
                                                      body: .text(resultText))),
                        query: selectionText,
                        chip: chip
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !Task.isCancelled,
                          self.phase == .overlayActive,
                          self.oneShotGeneration == gen else { return }
                    let message = TranslationEngineError.userMessage(for: error)
                    self.overlay.showResult(
                        .oneShot(OneShotResultContent(
                            title: tool.name,
                            icon: tool.icon,
                            subtitle: llm.model,
                            body: .error(message: message, actions: [
                                .init(title: L10n.t("common.retry", "重试")) { [weak self] in
                                    self?.runOneShotTextTool(tool, selectionText: selectionText,
                                                             renderedPrompt: renderedPrompt, chip: chip)
                                }])
                        )),
                        query: selectionText,
                        chip: chip
                    )
                }
            }
        } else if let url = SearchURLBuilder.googleSearch(query: renderedPrompt,
                                                          viewport: overlay.viewportSize,
                                                          aiMode: true) {
            overlay.showResult(
                .oneShot(OneShotResultContent(title: tool.name,
                                              icon: tool.icon,
                                              subtitle: nil,
                                              body: .isolatedWeb(url))),
                query: selectionText,
                chip: chip
            )
        }
    }

    /// 退出当前工具模式（点药丸 modeChip × 或再次点击已激活工具）：
    /// 文字选区退回普通搜索；图片选区退回原始 Lens 识图结果。
    private func clearPromptMode() {
        if lastImageSearchRect != nil {
            returnToBaseLensResult()
        } else if let text = lastTextQuery, !text.isEmpty {
            performTextSearch(text)
        } else {
            promptMode = nil
        }
    }

    private func returnToBaseLensResult() {
        promptMode = nil
        pendingLensPrompt = nil
        if let base = baseLensURL {
            overlay.showResult(.web(base), query: nil, queryImage: lastLensThumbnail, chip: nil)
        } else if let rect = lastImageSearchRect {
            performImageSearch(overlayRect: rect)
        }
    }

    /// 编辑指令提交(v4,2026-07-03:迷你工具条「编辑」旁的内联输入框回车;
    /// 编辑模式下面板搜索框回车 = 同一入口):nano banana prompt 包装 +
    /// 当前 Lens 会话 multisearch + AI Mode。模式保持:改指令再回车 = 对原图重新编辑。
    private func performImageEdit(instruction: String) {
        let q = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        promptMode = .editImage
        let prompt = L10n.f("prompt.edit_image",
                            "请用 nano banana 编辑这张图片,直接生成编辑后的图片。编辑要求:%@", q)
        fireLensPrompt(prompt, pillText: q, chip: Self.editChip, aiMode: true)
    }

    private static var visualizeChip: QueryModeChip {
        QueryModeChip(mode: .visualize, icon: "chart.bar.xaxis",
                      label: L10n.t("common.visualize", "可视化"))
    }
    private static var editChip: QueryModeChip {
        QueryModeChip(mode: .editImage, icon: "wand.and.stars",
                      label: L10n.t("chip.edit", "编辑 · Nano Banana"))
    }

    /// 在当前圈图的 Lens 会话上挂 prompt 型查询:会话 URL(vsrid)已就绪 → 立即
    /// multisearch;未就绪(上传还在飞)→ 挂起,handleLensPageURL 就绪后自动发出。
    private func fireLensPrompt(_ query: String, pillText: String?,
                                chip: QueryModeChip?, aiMode: Bool) {
        // 后台载荷准备的几十毫秒内缩略图可能尚未就绪；仍记录用户意图，
        // 等 vsrid 到达后自动续发，不能让一次快速点击静默丢失。
        guard lastLensThumbnail != nil || lastImageSearchRect != nil
                || lensPreparationTask != nil else { return }
        if let base = lensSessionURL,
           let url = SearchURLBuilder.lensMultisearch(currentResultURL: base,
                                                      text: query, aiMode: aiMode) {
            lastTextQuery = pillText
            overlay.showResult(.web(url), query: pillText,
                               queryImage: lastLensThumbnail, chip: chip)
        } else {
            pendingLensPrompt = PendingLensPrompt(query: query, pillText: pillText,
                                                  chip: chip, aiMode: aiMode)
        }
    }

    private func currentTranslationTargetCode() -> String {
        if phase == .overlayActive {
            return overlay.activeTranslationTargetCode
        }
        return settings.translationTargetCode.isEmpty
            ? SelectionTranslateSettings.shared.targetLanguage
            : settings.translationTargetCode
    }

    private func currentTranslationTargetName() -> String {
        TranslationLanguageOption.option(for: currentTranslationTargetCode()).displayName
    }

    /// F11 搜索框提交路由:
    /// - 图搜会话中(药丸有缩略图 + 当前页带 vsrid)→ **multisearch**:同一 Lens 会话上
    ///   追加/替换 q,图不被顶掉(谷歌原生行为);
    /// - 否则 → 整条文字查询(搜索框 = 可编辑的查询,直接替换)。
    private func handleQuerySubmit(_ text: String, currentPageURL: URL?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch promptMode {
        case .translate where lastImageSearchRect == nil && lastLensThumbnail == nil:
            // 文字翻译模式:编辑药丸原文后回车 = 重译新文本(模式保持)
            performSelectionTranslation(of: trimmed)
            return
        case .visualize where lastImageSearchRect == nil && lastLensThumbnail == nil:
            // 文字可视化模式:编辑原文后回车 = 重新可视化(模式保持)
            performSelectionVisualization(of: trimmed)
            return
        case .custom(let id) where lastImageSearchRect == nil && lastLensThumbnail == nil:
            if let tool = settings.tools.tool(id: id) {
                lastTextQuery = trimmed
                promptMode = nil
                toggleCustomTool(tool)
                return
            }
        case .editImage:
            // 编辑模式(图片):回车 = 以新指令对原图重新编辑(模式保持)
            performImageEdit(instruction: trimmed)
            return
        case .translate, .visualize, .custom, nil:
            // 图片模式下在药丸输入新问题 = 退出工具模式，对当前图片发起同会话追问
            promptMode = nil
        }
        if lastLensThumbnail != nil,
           let base = baseLensURL ?? currentPageURL,
           let multisearch = SearchURLBuilder.lensMultisearch(currentResultURL: base,
                                                              text: trimmed,
                                                              aiMode: true) {
            lastTextQuery = trimmed
            overlay.showResult(.web(multisearch), query: trimmed, queryImage: lastLensThumbnail)
            return
        }
        performTextSearch(trimmed)
    }

    private func performImageSearch(overlayRect: CGRect) {
        guard let cap = currentCapture else { return }
        let px = cap.context.pixelRect(fromOverlay: overlayRect)
        guard !px.isNull, px.width >= 4, px.height >= 4,
              let cropped = cap.image.cropping(to: px) else { return }
        lastTextQuery = nil
        pendingLensPrompt = nil
        promptMode = nil
        lensSessionURL = nil // 新上传 = 新会话,旧 vsrid 作废(防可视化/编辑挂错图)
        baseLensURL = nil
        lastImageSearchRect = overlayRect
        lastLensThumbnail = nil
        // F9 二维码检测(纯增量,与下面的 Lens 图搜互不影响)
        detectBarcode(in: cropped, forRect: overlayRect)
        lensAttempt += 1
        let attempt = lensAttempt
        lensPreparationTask?.cancel()
        overlay.showResult(.loading(query: nil), query: nil)
        lensPreparationTask = Task.detached(priority: .userInitiated) { [weak self] in
            // 只降采样一次原图，再从已降采样的图派生 240px 缩略图，避免 5K 原图被重复缩放两遍。
            do {
                guard let processed = LensService.downscaled(cropped, maxDimension: LensService.maxImageDimension) else {
                    throw LensService.LensError.encodingFailed
                }
                let thumbnail = LensService.downscaled(processed, maxDimension: 240)
                let payload = try LensService().uploadPayload(forPreparedImage: processed, attempt: attempt)
                guard !Task.isCancelled else { return }
                await self?.finishImageSearchPreparation(payload: payload,
                                                         thumbnail: thumbnail,
                                                         rect: overlayRect,
                                                         attempt: attempt)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.failImageSearchPreparation(error, rect: overlayRect, attempt: attempt)
            }
        }
    }

    private func finishImageSearchPreparation(payload: LensUploadPayload,
                                              thumbnail: CGImage?,
                                              rect: CGRect,
                                              attempt: Int) {
        guard phase == .overlayActive, lensAttempt == attempt,
              lastImageSearchRect == rect else { return }
        lensPreparationTask = nil
        lastLensThumbnail = thumbnail
        overlay.showResult(.lensUpload(payload), query: nil, queryImage: thumbnail)
    }

    private func failImageSearchPreparation(_ error: Error, rect: CGRect, attempt: Int) {
        guard phase == .overlayActive, lensAttempt == attempt,
              lastImageSearchRect == rect else { return }
        lensPreparationTask = nil
        let message = (error as? LocalizedError)?.errorDescription
            ?? L10n.t("error.image_search_failed", "图像搜索失败,请重试。")
        overlay.showResult(.error(message: message, retry: { [weak self] in
            self?.performImageSearch(overlayRect: rect)
        }, login: nil), query: nil, queryImage: lastLensThumbnail)
    }

    /// F9 二维码检测(切片一):在圈选裁剪图上跑 Vision,与 Lens 图搜并行,命中即回填
    /// 给覆盖层(工具条按钮行下方出卡片)。守卫 `lastImageSearchRect + phase`:迟到的
    /// 检测若选区已变(快速改框到别处)或已退出覆盖层一律丢弃,不串卡。
    private func detectBarcode(in image: CGImage, forRect rect: CGRect) {
        overlay.updateBarcode(nil) // 新选区:先撤旧卡
        barcodeTask?.cancel()
        let barcode = self.barcode
        barcodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await barcode.detect(in: image)
            guard !Task.isCancelled else { return }
            await self?.applyBarcodeResult(result, forRect: rect)
        }
    }

    /// 检测回主线程:选区未变(且仍在覆盖层)才回填,否则丢弃(迟到 = 已被顶掉)。
    private func applyBarcodeResult(_ result: BarcodeResult?, forRect rect: CGRect) {
        guard phase == .overlayActive, lastImageSearchRect == rect else { return }
        overlay.updateBarcode(result)
    }

    /// 底部工具条「整屏提问」与全屏图片工具共用入口：整张截图发 Lens，结果页(vsrid)就绪后
    /// 自动以 multisearch 追加提问/指令 —— 图+文 AI 问答（支持可选 modeChip 与模型档位）。
    private func askAboutScreen(_ question: String,
                                pillText: String? = nil,
                                chip: QueryModeChip? = nil,
                                model: AIModeModel = .default) {
        guard let cap = currentCapture else { return }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let displayQuery = pillText ?? (chip == nil ? q : nil)
        lastTextQuery = nil
        lastImageSearchRect = nil
        promptMode = chip?.mode
        lensSessionURL = nil // 新上传 = 新会话
        baseLensURL = nil
        // 统一走 Google AI Mode（与编辑器提问对齐，消除「同叫提问、不同结果面」的割裂）
        pendingLensPrompt = PendingLensPrompt(query: q, pillText: displayQuery,
                                              chip: chip, aiMode: true, model: model)
        lastLensThumbnail = nil
        lensAttempt += 1
        let attempt = lensAttempt
        let image = cap.image
        lensPreparationTask?.cancel()
        overlay.showResult(.loading(query: displayQuery), query: displayQuery, chip: chip)
        lensPreparationTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                guard let processed = LensService.downscaled(image, maxDimension: LensService.maxImageDimension) else {
                    throw LensService.LensError.encodingFailed
                }
                let thumbnail = LensService.downscaled(processed, maxDimension: 240)
                let payload = try LensService().uploadPayload(forPreparedImage: processed, attempt: attempt)
                guard !Task.isCancelled else { return }
                await self?.finishScreenQuestionPreparation(payload: payload,
                                                            thumbnail: thumbnail,
                                                            query: displayQuery,
                                                            chip: chip,
                                                            attempt: attempt)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.failScreenQuestionPreparation(error,
                                                          question: q,
                                                          pillText: pillText,
                                                          displayQuery: displayQuery,
                                                          chip: chip,
                                                          model: model,
                                                          attempt: attempt)
            }
        }
    }

    private func translateFullScreenViaAI() {
        let targetName = currentTranslationTargetName()
        let prompt = L10n.f("prompt.translate_image",
                            "请把这张图片里的所有文字翻译成%@,按原文的结构和顺序输出译文。", targetName)
        let model = settings.tools.tool(id: ToolDefinition.builtInImageTranslateID)?.model ?? .default
        askAboutScreen(prompt,
                       pillText: nil,
                       chip: QueryModeChip(mode: .translate, icon: "translate",
                                           label: L10n.f("chip.translate", "翻译 · %@", targetName)),
                       model: model)
    }

    private func visualizeFullScreen() {
        let prompt = L10n.t("prompt.visualize_image",
                            "请可视化这张图片的内容:适合数据或结构就生成可视化图表(信息图/流程图/对比表等),更适合画面就用 nano banana 生成一张新图片来呈现。")
        let model = settings.tools.tool(id: ToolDefinition.builtInImageVisualizeID)?.model ?? .default
        askAboutScreen(prompt, pillText: nil, chip: Self.visualizeChip, model: model)
    }

    private func editFullScreen(instruction: String) {
        let q = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let prompt = L10n.f("prompt.edit_image",
                            "请用 nano banana 编辑这张图片,直接生成编辑后的图片。编辑要求:%@", q)
        let model = settings.tools.tool(id: ToolDefinition.builtInImageEditID)?.model ?? .default
        askAboutScreen(prompt, pillText: q, chip: Self.editChip, model: model)
    }

    private func runFullScreenCustomTool(_ tool: ToolDefinition) {
        let targetName = currentTranslationTargetName()
        let prompt = tool.renderPrompt(selection: "", targetLanguage: targetName)
        let chip = QueryModeChip(mode: .custom(tool.id), icon: tool.icon, label: tool.name)
        askAboutScreen(prompt, pillText: nil, chip: chip, model: tool.model)
    }

    private func finishScreenQuestionPreparation(payload: LensUploadPayload,
                                                 thumbnail: CGImage?,
                                                 query: String?,
                                                 chip: QueryModeChip?,
                                                 attempt: Int) {
        guard phase == .overlayActive, lensAttempt == attempt,
              lastImageSearchRect == nil else { return }
        lensPreparationTask = nil
        lastLensThumbnail = thumbnail
        overlay.showResult(.lensUpload(payload), query: query, queryImage: thumbnail, chip: chip)
    }

    private func failScreenQuestionPreparation(_ error: Error,
                                               question: String,
                                               pillText: String?,
                                               displayQuery: String?,
                                               chip: QueryModeChip?,
                                               model: AIModeModel,
                                               attempt: Int) {
        guard phase == .overlayActive, lensAttempt == attempt,
              lastImageSearchRect == nil else { return }
        lensPreparationTask = nil
        let message = (error as? LocalizedError)?.errorDescription
            ?? L10n.t("error.image_search_failed", "图像搜索失败,请重试。")
        overlay.showResult(.error(message: message, retry: { [weak self] in
            self?.askAboutScreen(question, pillText: pillText, chip: chip, model: model)
        }, login: nil), query: displayQuery, queryImage: lastLensThumbnail, chip: chip)
    }

    /// 面板页面 URL 变化:带 vsrid 的 Lens 结果页 = 当前圈图会话的真源
    /// (可视化/编辑在其上 multisearch);挂起的 prompt 此刻才能发出。
    private func handleLensPageURL(_ url: URL?) {
        guard let url else { return }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           items.contains(where: { $0.name == "vsrid" }) {
            lensSessionURL = url
            if baseLensURL == nil {
                baseLensURL = url
            }
        }
        guard let pending = pendingLensPrompt,
              let multisearch = SearchURLBuilder.lensMultisearch(currentResultURL: url,
                                                                 text: pending.query,
                                                                 aiMode: pending.aiMode)
        else { return }
        pendingLensPrompt = nil
        lastTextQuery = pending.pillText
        overlay.requestAIModeModel(pending.model, for: multisearch)
        overlay.showResult(.web(multisearch), query: pending.pillText,
                           queryImage: lastLensThumbnail, chip: pending.chip)
    }

    /// 圈选迷你工具条「📸 截图」（用户拍板）：
    /// 裁剪当前选区交付进截图管线，退出圈选覆盖层并直接打开截图标注编辑器（带右侧搜索/AI 面板）。
    private func shootSelection(overlayRect: CGRect) {
        guard let cap = currentCapture else { return }
        let px = cap.context.pixelRect(fromOverlay: overlayRect)
        guard !px.isNull, px.width >= 2, px.height >= 2,
              let cropped = cap.image.cropping(to: px) else { return }
        let originGlobal = cap.context.globalRect(fromOverlay: overlayRect)
        let screenFrame = cap.context.screenFrame
        Haptics.confirm()
        dismissOverlay(immediate: true, restoreFocus: false)
        shotPipeline.deliver(
            .init(image: cropped, pointSize: overlayRect.size, forcePNG: false,
                  originGlobal: originGlobal),
            on: screenFrame,
            onDelivered: { [weak self] item in
                self?.editorManager.open(item)
            }
        )
    }

    /// 迷你工具条「复制」(图片选区):按坐标真源裁剪并写入剪贴板。
    private func copyImageSelection(overlayRect: CGRect) {
        guard let cap = currentCapture else { return }
        let px = cap.context.pixelRect(fromOverlay: overlayRect)
        guard !px.isNull, let cropped = cap.image.cropping(to: px) else { return }
        let image = NSImage(cgImage: cropped, size: overlayRect.size)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        Haptics.confirm()
    }

    /// 面板 WebView 报告被 Google 风控拦截(403):
    /// 匿名会话在部分网络出口必被拒,登录一次 Google(cookie 持久化)即根治。
    private func handleLensBlocked(_ reason: String) {
        guard phase == .overlayActive else { return }
        let rect = lastImageSearchRect
        overlay.showResult(.error(
            message: reason,
            retry: rect.map { r in { [weak self] in self?.performImageSearch(overlayRect: r) } },
            login: { [weak self] in
                guard let self,
                      let url = URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fwww.google.com%2F")
                else { return }
                self.overlay.showResult(.web(url), query: nil)
            }), query: nil, queryImage: lastLensThumbnail)
    }

    /// Lens 表单 POST 的 DNS/TLS/离线等导航失败：显示原生错误卡并保留重试入口。
    private func handleLensFailure(_ reason: String) {
        guard phase == .overlayActive else { return }
        let retry: (() -> Void)? = lastImageSearchRect.map { rect in
            { [weak self] in
                guard let self else { return }
                self.performImageSearch(overlayRect: rect)
            }
        }
        overlay.showResult(.error(message: reason, retry: retry, login: nil),
                           query: nil, queryImage: lastLensThumbnail)
    }

    // MARK: - 用户可感知的错误(原项目静默失败 → 必须反馈)

    private var lastHotkeyErrorMessage: String?

    private func showHotkeyError(_ message: String) {
        // 同一错误只弹一次:设置任何变更都会触发 apply() 重注册,
        // 注册持续失败时不能每改一个无关开关就弹一个模态框
        guard message != lastHotkeyErrorMessage else { return }
        lastHotkeyErrorMessage = message
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.t("alert.hotkey_failed_title", "热键注册失败")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func showCaptureError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.t("alert.capture_failed_title", "无法截取屏幕")
        alert.alertStyle = .warning
        if let e = error as? CaptureService.CaptureError, case .noPermission = e {
            // TCC 既定行为:授权只对之后新启动的进程生效,已运行的进程必须重启
            alert.informativeText = L10n.t("alert.capture_no_permission_body",
                                           "请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 Ringgo。\n若已允许,需要重新启动 Ringgo 才会生效。")
            alert.addButton(withTitle: L10n.t("alert.open_system_settings", "打开系统设置"))
            alert.addButton(withTitle: L10n.t("common.restart_ringgo", "重新启动 Ringgo"))
            alert.addButton(withTitle: L10n.t("common.cancel", "取消"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            case .alertSecondButtonReturn:
                relaunch()
            default:
                break
            }
        } else {
            alert.informativeText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            alert.runModal()
        }
    }

    /// 以新进程重开自身后退出(授权后刷新 TCC 状态的唯一途径)。
    public func relaunch(completion: ((Bool) -> Void)? = nil) {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let currentPID = ProcessInfo.processInfo.processIdentifier
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { application, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if error == nil,
                       let application,
                       application.processIdentifier != currentPID {
                        completion?(true)
                        NSApp.terminate(nil)
                        return
                    }

                    // 新实例未真正启动时保留当前进程，避免“重新启动”变成单纯退出。
                    completion?(false)
                    let alert = NSAlert()
                    alert.messageText = L10n.t("alert.relaunch_failed_title", "无法重新启动 Ringgo")
                    alert.informativeText = error?.localizedDescription
                        ?? L10n.t("alert.relaunch_failed_body", "系统没有启动新的 Ringgo 实例，请手动退出后重新打开应用。")
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }
}
