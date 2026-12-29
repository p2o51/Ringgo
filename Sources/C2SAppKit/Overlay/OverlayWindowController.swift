import AppKit
import QuartzCore
import SwiftUI
import WebKit
import C2SCore

/// borderless 窗口默认拿不到键盘焦点,必须重写这两个属性(机制 §3)。
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 让 SwiftUI 内容可成为第一响应者(接键盘事件)。
private final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { true }
}

struct OverlayToast: Equatable {
    let message: String
    let isWarning: Bool
}

/// 工具条共享状态(翻译目标语言等,选择后即时反映到底部工具条，默认仅本次会话生效，不悄悄改写全局设置)。
@MainActor
final class OverlayToolbarState: ObservableObject {
    /// 全局默认 BCP-47（空 = 跟随系统）。
    @Published var defaultTargetCode: String = ""
    /// 本次覆盖层会话临时语言（空 = 跟随全局默认）。
    @Published var targetCode: String = ""
    /// 图片选区「编辑」内联输入展开中（提到状态层供 Esc 分层收起，避免一次 Esc 直接关掉整张覆盖层）。
    @Published var imageEditExpanded = false
    /// 整屏未圈选时按 `3` 进入的「编辑整屏」输入态（Esc 优先收起）。
    @Published var fullScreenEditMode = false
    /// 贴身提问框是否处于键盘焦点（打字态）：命令态下为 false，空格与 1–9 直达语音和预设工具。
    @Published var askFieldFocused = false
    /// 底部全屏提问框是否处于键盘焦点（打字态）。
    @Published var bottomFieldFocused = false
    /// 贴身提问框底层原生 NSTextField 弱引用，供键盘事件监听器同步切换焦点以保留中文/日文输入法首键。
    weak var askTextField: NSTextField?
    /// 底部全屏提问框底层原生 NSTextField 弱引用。
    weak var bottomAskTextField: NSTextField?
    /// 顶部轻提示（⌘C 复制确认、语音报错、AI Mode 模型降级提示）。
    @Published var toast: OverlayToast?
    private var toastTask: Task<Void, Never>?
    let languages = TranslationLanguageOption.menuOptions()

    var effectiveDefaultCode: String {
        defaultTargetCode.isEmpty ? (languages.first?.id ?? "en") : defaultTargetCode
    }

    var currentTarget: TranslationLanguageOption {
        let code = targetCode.isEmpty ? effectiveDefaultCode : targetCode
        return TranslationLanguageOption.option(for: code)
    }

    var isSessionOverridden: Bool {
        !targetCode.isEmpty && targetCode != effectiveDefaultCode
    }

    func showToast(_ message: String, duration: TimeInterval = 1.1, isWarning: Bool = false) {
        toastTask?.cancel()
        toast = OverlayToast(message: message, isWarning: isWarning)
        let nanos = UInt64(max(0.5, duration) * 1_000_000_000)
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func resetTransientState() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
        imageEditExpanded = false
        fullScreenEditMode = false
        askFieldFocused = false
        bottomFieldFocused = false
        askTextField = nil
        bottomAskTextField = nil
    }
}

/// 覆盖层窗口控制器(机制 §3):borderless + canBecomeKey 的复用窗口、
/// `.screenSaver` 层级、盖全屏 App、ESC 取消(local monitor 吃掉事件)。
@MainActor
public final class OverlayWindowController {

    public struct Callbacks {
        public var onTextSearch: (String) -> Void = { _ in }
        /// 覆盖层点坐标的图搜选区(coordinator 负责换算像素并裁剪)。
        public var onImageSearch: (CGRect) -> Void = { _ in }
        /// 搜索框提交:(文字, 面板当前页 URL)。coordinator 按上下文路由:
        /// 图搜会话 → multisearch(在带 vsrid 的 URL 上加 q);否则整条文字查询。
        public var onQuerySubmit: (String, URL?) -> Void = { _, _ in }
        /// 面板 WebView 报告 Lens 被风控拦截(参数 = 用户可读原因)。
        public var onLensBlocked: (String) -> Void = { _ in }
        /// 面板 WebView 报告 Lens 导航失败(离线、DNS、TLS 等)。
        public var onLensFailure: (String) -> Void = { _ in }
        /// 底部工具条:整屏提问(整张截图发 Lens + 配上文字,安卓同款)。
        public var onAskAboutScreen: (String) -> Void = { _ in }
        /// 选区右下角提问框:带当前圈选图片或文字直接向 AI Mode 提问。
        public var onAskAboutSelection: (String) -> Void = { _ in }
        /// 底部工具条 🎤：使用 AI Mode 内置语音输入直接提问。
        public var onVoiceInputScreen: () -> Void = {}
        /// 选区右下角提问框 🎤：带当前选区进入 AI Mode 并开启内置语音输入。
        public var onVoiceInputSelection: () -> Void = {}
        /// AI Mode 语音会话状态变化（含 `.submitted(spokenQuestion)`）。
        public var onVoiceStateChange: ((ResultVoiceInput.State) -> Void)?
        /// 迷你工具条:复制图片选区(coordinator 裁剪并写剪贴板)。
        public var onCopyImage: (CGRect) -> Void = { _ in }
        /// 面板页面 URL 变化(整屏提问等待带 vsrid 的结果页就绪)。
        public var onLensPageURL: (URL?) -> Void = { _ in }
        /// 迷你工具条「翻译」开关(选区翻译 = prompt 包装 + Google AI Mode)。
        public var onToggleTranslateSelection: () -> Void = {}
        /// 迷你工具条「可视化」开关(文字选区:prompt 包装 + AI Mode,图表/nano banana)。
        public var onToggleVisualizeSelection: () -> Void = {}
        /// 迷你工具条「翻译」(图片选区:Lens 会话 multisearch + AI Mode,一次性动作)。
        public var onTranslateImage: () -> Void = {}
        /// 迷你工具条「可视化」(图片选区:Lens 会话 multisearch + AI Mode,一次性动作)。
        public var onVisualizeImage: () -> Void = {}
        /// 迷你工具条「编辑」指令提交(图片选区:内联输入框回车,nano banana 编辑)。
        public var onSubmitImageEdit: (String) -> Void = { _ in }
        /// 未圈选时整屏图片工具快捷回调（macOS 15 以下翻译兜底、可视化、编辑、自定义图片工具）。
        public var onTranslateScreen: () -> Void = {}
        public var onVisualizeScreen: () -> Void = {}
        public var onSubmitScreenEdit: (String) -> Void = { _ in }
        public var onCustomScreenTool: (ToolDefinition) -> Void = { _ in }
        /// 自定义文字/图片工具动作。
        public var onCustomTool: (ToolDefinition) -> Void = { _ in }
        /// 点击结果面板模式 chip × 退出工具模式。
        public var onClearPromptMode: () -> Void = {}
        /// F24 迷你工具条「📸 截图」:退出覆盖层并送进截图标注编辑器。
        public var onShootSelection: (CGRect) -> Void = { _ in }
        /// 「改选文字」框内无已知词时的定向补刀 OCR(coordinator 裁剪选区重识别;
        /// 返回覆盖层坐标词框,空 = 确实没字)。
        public var onFocusedOCR: (CGRect) async -> [OCRWord] = { _ in [] }
        /// 整屏 OCR 尚未完成时，用户抢先轻点/画圈/涂抹的局部极速 ROI OCR(~170ms)。
        public var onQuickPendingOCR: (CGRect) async -> [OCRWord] = { _ in [] }
        public var onDismiss: () -> Void = {}
        public init() {}
    }

    /// F20 截图模式回调(spec §8:动作由模式注入,与圈选 Callbacks 平行)。
    public struct ShotCallbacks {
        /// 区域松手即拍(覆盖层点坐标)。
        public var onRegion: (CGRect) -> Void = { _ in }
        /// 点击整窗即拍。
        public var onWindow: (PickableWindow) -> Void = { _ in }
        /// ⏎ 当前屏全屏。
        public var onFullScreen: () -> Void = {}
        public var onDismiss: () -> Void = {}
        public init() {}
    }

    public init() {
        self.sheetModel = ResultSheetModel()
        self.viewModel = SelectionViewModel()
    }

    public private(set) var isPresenting = false
    /// 当前会话模式(present/presentShot 设定;键盘分发按它走)。
    public private(set) var mode: OverlayMode = .search

    private var window: OverlayWindow?
    private var hostingView: OverlayHostingView<AnyView>?
    private let sheetModel: ResultSheetModel
    private let viewModel: SelectionViewModel
    private let shotViewModel = ShotSelectionViewModel()
    private var keyMonitor: Any?
    private var callbacks = Callbacks()
    private var toolsStore: ToolsStore?
    private var context: DisplayContext?
    private var reduceEffects = false
    private let toolbarState = OverlayToolbarState()
    /// TranslationController(macOS 15+;旧系统 nil)。Any 盒装避免类型层面的可用性传染。
    private var translationBox: Any? = {
        if #available(macOS 15.0, *) { return TranslationController() }
        return nil
    }()
    /// 供圈选一次性文字翻译挂载 `.translationTask` 的 AppleTranslationBridge（macOS 15+）。
    private var oneShotAppleBridgeBox: Any? = {
        if #available(macOS 15.0, *) { return AppleTranslationBridge() }
        return nil
    }()

    /// AI 模式翻译的网页垫在这里(看不见,但窗口可见,网页才会正常运行)。
    var hiddenPageHost: NSView? { isPresenting ? window?.contentView : nil }

    @available(macOS 15.0, *)
    var oneShotAppleBridge: AppleTranslationBridge? {
        oneShotAppleBridgeBox as? AppleTranslationBridge
    }
    private var onSetDefaultTranslationTarget: (String) -> Void = { _ in }

    /// 画布右键退出(设置「右键退出」;coordinator 每次进覆盖层前同步)。
    public var rightClickDismisses = true

    /// 右键退出走 Esc 同一通道(callbacks 每次 present 重设,调用时再取)。
    private var rightClickAction: (() -> Void)? {
        guard rightClickDismisses else { return nil }
        return { [weak self] in self?.callbacks.onDismiss() }
    }

    /// 当前覆盖层视口点尺寸(= capture.context.pointSize;未展示时 .zero)。
    public var viewportSize: CGSize {
        context?.pointSize ?? .zero
    }

    /// 当前覆盖层会话生效的翻译目标语言代码（含底栏临时切换）。
    public var activeTranslationTargetCode: String {
        toolbarState.currentTarget.id
    }

    /// 仅收起结果面板（保留冻屏覆盖层与当前选区）。
    public func hideResultPanel() {
        sheetModel.stopVoiceInput()
        sheetModel.content = .hidden
        sheetModel.detailURL = nil
    }

    /// AI Mode 语音会话状态（供调用方检查或驱动 UI）。
    public var voiceState: ResultVoiceInput.State {
        sheetModel.voiceState
    }

    /// 用 AI Mode 页面自带麦克风开始语音提问。
    public func startVoiceInput() {
        guard isPresenting, mode == .search else { return }
        sheetModel.startVoiceInput()
    }

    /// 停止当前语音提问会话。
    public func stopVoiceInput() {
        sheetModel.stopVoiceInput()
    }

    /// 切换语音提问：收音中再按一次 = 说完了，发送；准备中再按 = 取消；其余状态开始收音。
    public func toggleVoiceInput() {
        guard isPresenting, mode == .search else { return }
        if sheetModel.voiceState == .preparing || sheetModel.voiceState == .listening {
            // 听的时候再按一次 = 说完了,发送(Esc 才是取消)
            sheetModel.finishVoiceInput()
        } else {
            sheetModel.startVoiceInput()
        }
    }

    /// 在下一次加载该 AI Mode URL 时切换工具指定的模型档位（仅对该 URL 生效一次）。
    public func requestAIModeModel(_ model: AIModeModel, for url: URL) {
        guard isPresenting, mode == .search else { return }
        sheetModel.requestAIModeModel(model, for: url)
    }

    /// 在 capture.context.screenFrame 对应屏幕上展示冻结覆盖层。
    public func present(capture: CaptureResult,
                        callbacks: Callbacks,
                        tools: ToolsStore,
                        reduceEffects: Bool,
                        translationTargetCode: String = "",
                        onSetDefaultTranslationTarget: @escaping (String) -> Void = { _ in }) {
        self.mode = .search
        self.callbacks = callbacks
        self.toolsStore = tools
        self.context = capture.context
        self.reduceEffects = reduceEffects
        self.toolbarState.defaultTargetCode = translationTargetCode
        self.toolbarState.targetCode = translationTargetCode
        self.toolbarState.resetTransientState()
        self.onSetDefaultTranslationTarget = onSetDefaultTranslationTarget
        if #available(macOS 15.0, *), let tc = translationBox as? TranslationController {
            tc.dismiss() // 上一次会话的盖板不得串场
        }

        // 状态复位 + 接线(选择状态机的出口全部指向 coordinator 的回调)
        viewModel.reset()
        viewModel.prepare(viewport: capture.context.pointSize)
        viewModel.onTextSearch = callbacks.onTextSearch
        viewModel.onImageSearch = callbacks.onImageSearch
        viewModel.onDismiss = callbacks.onDismiss
        viewModel.onFocusedOCR = callbacks.onFocusedOCR
        viewModel.onQuickPendingOCR = callbacks.onQuickPendingOCR
        sheetModel.content = .hidden
        sheetModel.query = nil
        sheetModel.queryImage = nil
        sheetModel.modeChip = nil
        sheetModel.currentPageURL = nil
        sheetModel.onQuerySubmit = { [weak self] text in
            guard let self else { return }
            self.callbacks.onQuerySubmit(text, self.sheetModel.currentPageURL)
        }
        sheetModel.onLensBlocked = callbacks.onLensBlocked
        sheetModel.onLensFailure = callbacks.onLensFailure
        sheetModel.onDismiss = callbacks.onDismiss
        sheetModel.onCollapse = { [weak self] in self?.hideResultPanel() }
        sheetModel.onClearModeChip = callbacks.onClearPromptMode
        sheetModel.dismissAccessibilityLabel = L10n.t("common.exit_selection", "退出圈选")
        sheetModel.onPageURLChanged = callbacks.onLensPageURL
        sheetModel.onVoiceStateChange = { [weak self] state in
            guard let self else { return }
            if case .failed(let failure) = state {
                self.toolbarState.showToast(failure.message, duration: 3.4, isWarning: true)
            }
            self.callbacks.onVoiceStateChange?(state)
        }
        sheetModel.onAIModeModelOutcome = { [weak self] outcome in
            guard let self, let note = outcome.note else { return }
            self.toolbarState.showToast(note, duration: 3.0, isWarning: true)
        }
        sheetModel.userMovedPanel = false
        sheetModel.dockTrailing = true

        let root = OverlayRootView(capture: capture,
                                   viewModel: viewModel,
                                   sheetModel: sheetModel,
                                   toolbarState: toolbarState,
                                   tools: tools,
                                   translationBox: translationBox,
                                   oneShotAppleBridgeBox: oneShotAppleBridgeBox,
                                   reduceEffects: reduceEffects,
                                   onAskAboutScreen: callbacks.onAskAboutScreen,
                                   onSubmitScreenEdit: callbacks.onSubmitScreenEdit,
                                   onAskAboutSelection: callbacks.onAskAboutSelection,
                                   onVoiceInputScreen: callbacks.onVoiceInputScreen,
                                   onVoiceInputSelection: callbacks.onVoiceInputSelection,
                                   onCopyImage: callbacks.onCopyImage,
                                   onPickTranslationTarget: { [weak self] code in
                                       // 仅修改本次会话语言，不静默覆写全局设置
                                       self?.toolbarState.targetCode = code
                                   },
                                   onSetDefaultTranslationTarget: { [weak self] code in
                                       self?.toolbarState.defaultTargetCode = code
                                       self?.toolbarState.targetCode = code
                                       self?.onSetDefaultTranslationTarget(code)
                                   },
                                   onToggleTranslateSelection: callbacks.onToggleTranslateSelection,
                                   onToggleVisualizeSelection: callbacks.onToggleVisualizeSelection,
                                   onTranslateImage: callbacks.onTranslateImage,
                                   onVisualizeImage: callbacks.onVisualizeImage,
                                   onSubmitImageEdit: callbacks.onSubmitImageEdit,
                                   onCustomTool: callbacks.onCustomTool,
                                   onShootSelection: callbacks.onShootSelection,
                                   onRightClickCanvas: rightClickAction,
                                   onReturnToCommandFocus: { [weak self] in
                                       self?.resignTextFocusIfNeeded()
                                   })
        mountAndShow(root: AnyView(root), screenFrame: capture.context.screenFrame)
    }

    /// F1 晃动唤起:全局点(AppKit 坐标)换算到覆盖层本地,就地落一次轻点。
    /// 晃动点不在本屏(抓的是指针所在屏,晃完瞬间跨屏的极端情况)→ 静默放弃,只开覆盖层。
    public func focus(atGlobal point: CGPoint) {
        guard isPresenting, mode == .search, let context else { return }
        viewModel.focus(at: context.overlayPoint(fromGlobal: point))
    }

    /// F24 会话级窗口快照到达(圈选模式的窗口手柄数据源,spec S7)。
    public func updateSearchWindows(_ windows: [PickableWindow]) {
        guard isPresenting, mode == .search else { return }
        viewModel.pickableWindows = windows
    }

    /// F20 截图模式覆盖层(spec §8 平行模式):精简根视图,跳过 sheet/工具条/翻译装配;
    /// Esc 复用同一 onDismiss 通道,⏎ 由键盘监听按 mode 分发。
    /// - Parameters:
    ///   - hint: 底部提示文案(nil = 截图默认文案;F25 录制框选传自己的)。
    ///   - flash: 快门闪白(录制框选不是「拍」,关掉)。
    public func presentShot(capture: CaptureResult,
                            callbacks: ShotCallbacks,
                            reduceEffects: Bool,
                            hint: String? = nil,
                            flash: Bool = true) {
        self.mode = .shot
        self.context = capture.context
        self.reduceEffects = reduceEffects
        // Esc/热键退出走既有 callbacks.onDismiss 通道(monitor 只认它)
        var searchCB = Callbacks()
        searchCB.onDismiss = callbacks.onDismiss
        self.callbacks = searchCB

        shotViewModel.reset()
        shotViewModel.prepare(viewport: capture.context.pointSize)
        shotViewModel.reduceMotion = shouldReduceMotion || !flash
        shotViewModel.onRegion = callbacks.onRegion
        shotViewModel.onWindow = callbacks.onWindow
        shotViewModel.onFullScreen = callbacks.onFullScreen

        let root = ShotOverlayRootView(capture: capture,
                                       viewModel: shotViewModel,
                                       reduceEffects: reduceEffects,
                                       hint: hint,
                                       onRightClickCanvas: rightClickAction)
        mountAndShow(root: AnyView(root), screenFrame: capture.context.screenFrame)
    }

    /// F20 会话级窗口快照到达(主线程;shot 模式的窗口高亮/命中数据源)。
    public func updateShotWindows(_ windows: [PickableWindow]) {
        guard isPresenting, mode == .shot else { return }
        shotViewModel.windows = windows
    }

    /// 两模式共用的窗口装配与淡入(覆盖层与抓屏同屏,坐标 P0)。
    private func mountAndShow(root: AnyView, screenFrame: CGRect) {
        let window = ensureWindow()
        if let hostingView {
            hostingView.rootView = root
        } else {
            let hv = OverlayHostingView(rootView: root)
            hostingView = hv
            window.contentView = hv
        }
        window.setFrame(screenFrame, display: true)

        // 冻结帧与原屏幕像素对齐，直接 100% 不透明上屏（省去 140ms 窗口淡入延迟），
        // 由内部 Shimmer / 波纹从第 1 帧起接管进场过渡。
        window.alphaValue = 1
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if let hostingView { window.makeFirstResponder(hostingView) }
        installKeyMonitor()
        if !isPresenting { NSCursor.crosshair.push() }
        isPresenting = true
    }

    /// OCR 完成后发布词框(主线程调用)。`isFinal == false` 表示单块渐进回填。
    public func updateWords(_ words: [OCRWord], isFinal: Bool = true) {
        guard isPresenting else { return }
        viewModel.updateWords(words, isFinal: isFinal)
    }

    /// F9 二维码检测结果发布(主线程调用;nil = 清除,如新选区检测未命中)。
    public func updateBarcode(_ result: BarcodeResult?) {
        guard isPresenting else { return }
        viewModel.barcodeResult = result
    }

    /// 驱动结果面板(query/queryImage = 药丸里的查询上下文:文字或图搜缩略图)。
    public func showResult(_ content: ResultContent, query: String?, queryImage: CGImage? = nil,
                           chip: QueryModeChip? = nil) {
        guard isPresenting else { return }
        // 自动换边:选区在右半屏 → 面板停靠左侧(手动拖过则尊重手动位置)
        if !sheetModel.userMovedPanel,
           let bounds = viewModel.selectionBounds,
           let context {
            sheetModel.dockTrailing = bounds.midX <= context.pointSize.width / 2
        }
        sheetModel.loadToken &+= 1 // 同 URL 的新搜索也要强制重新加载
        sheetModel.content = content
        sheetModel.query = query
        sheetModel.queryImage = queryImage
        sheetModel.modeChip = chip // 默认 nil:任何新普通搜索都退出 prompt 模式
    }


    /// 关闭覆盖层。幂等;内部不得再回调 onDismiss(防递归)。
    /// immediate:跳过淡出动画立即收窗——跨模式切换要在旧覆盖层还在屏上时
    /// 避免它被拍进新冻结帧(spec S1;抓屏不排除自家窗口)。
    public func dismiss(immediate: Bool = false) {
        guard isPresenting else { return }
        isPresenting = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        NSCursor.pop()
        if #available(macOS 15.0, *), let tc = translationBox as? TranslationController {
            tc.dismiss()
        }
        if #available(macOS 15.0, *), let bridge = oneShotAppleBridgeBox as? AppleTranslationBridge {
            bridge.cancel()
        }
        viewModel.reset()
        shotViewModel.reset()
        toolbarState.resetTransientState()
        sheetModel.stopVoiceInput()
        sheetModel.content = .hidden
        sheetModel.query = nil
        sheetModel.queryImage = nil
        toolsStore = nil
        context = nil

        guard let window else { return }
        if immediate || shouldReduceMotion {
            window.alphaValue = 0
            window.orderOut(nil)
            releaseContentAfterDismiss()
        } else {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.09
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                window.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    // 淡出期间被重新 present 则不收窗口
                    guard let self, !self.isPresenting else { return }
                    self.window?.orderOut(nil)
                    self.releaseContentAfterDismiss()
                }
            })
        }
    }

    /// 空闲期不持有整屏截图:rootView 里的 CGImage 在 5K Retina 上 ~50MB,
    /// 收窗后必须连 hostingView 一起放掉(present 会按需重建)。
    private func releaseContentAfterDismiss() {
        guard !isPresenting else { return }
        window?.contentView = nil
        hostingView = nil
    }

    // MARK: - 窗口(懒创建一次,之后复用)

    private func ensureWindow() -> OverlayWindow {
        if let window { return window }
        let w = OverlayWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        window = w
        return w
    }

    private var shouldReduceMotion: Bool {
        reduceEffects || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    // MARK: - 键盘路由：Esc 分层、⌘C、空格语音、1–9 预设工具、Tab/回车聚焦与直接打字提问

    /// firstResponder 是否落在某个 WKWebView 内(沿 superview 链上溯)。
    /// WKWebView 聚焦时 window.firstResponder 是它内部的 WKContentView,
    /// 非 WKWebView 本身,需向上找到外层 WKWebView 才能判定「焦点在结果面板网页里」。
    static func responderIsInWebView(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    private func resignTextFocusIfNeeded() {
        guard let window, let hostingView else { return }
        if window.firstResponder !== hostingView {
            window.makeFirstResponder(hostingView)
        }
        if toolbarState.askFieldFocused {
            toolbarState.askFieldFocused = false
        }
        if toolbarState.bottomFieldFocused {
            toolbarState.bottomFieldFocused = false
        }
        if toolbarState.fullScreenEditMode {
            toolbarState.fullScreenEditMode = false
        }
    }

    @discardableResult
    private func focusAskBar() -> Bool {
        let isSelection = (viewModel.miniToolbarKind != nil)
        guard let window,
              let field = isSelection ? toolbarState.askTextField : toolbarState.bottomAskTextField else {
            return false
        }
        let ok = window.makeFirstResponder(field)
        if ok {
            // 保留已有提问草稿：将光标落到末尾，避免默认全选把已打到一半的问题冲掉。
            if let editor = field.currentEditor() as? NSTextView {
                let end = (field.stringValue as NSString).length
                editor.selectedRange = NSRange(location: end, length: 0)
            }
            if isSelection {
                if !toolbarState.askFieldFocused { toolbarState.askFieldFocused = true }
            } else {
                if !toolbarState.bottomFieldFocused { toolbarState.bottomFieldFocused = true }
            }
        }
        return ok
    }

    private func toggleFullScreenTranslation() {
        if #available(macOS 15.0, *),
           let controller = translationBox as? TranslationController {
            let lines = viewModel.allVisualLines.map { (rect: $0.rect, text: $0.text) }
            controller.toggle(lines: lines, targetCode: toolbarState.currentTarget.id)
        } else {
            callbacks.onTranslateScreen()
        }
    }

    private func dispatchToolShortcut(index: Int) {
        guard let toolsStore else { return }
        if let kind = viewModel.miniToolbarKind {
            let targetKind: ToolTargetKind = (kind == .text) ? .text : .image
            let ordered = toolsStore.tools(for: targetKind)
            guard index >= 0, index < ordered.count else { return }
            let tool = ordered[index]
            Haptics.confirm()
            switch kind {
            case .text:
                switch tool.id {
                case ToolDefinition.builtInTextTranslateID:
                    callbacks.onToggleTranslateSelection()
                case ToolDefinition.builtInTextVisualizeID:
                    callbacks.onToggleVisualizeSelection()
                default:
                    callbacks.onCustomTool(tool)
                }
            case .image:
                switch tool.id {
                case ToolDefinition.builtInImageTranslateID:
                    callbacks.onTranslateImage()
                case ToolDefinition.builtInImageVisualizeID:
                    callbacks.onVisualizeImage()
                case ToolDefinition.builtInImageEditID:
                    toolbarState.imageEditExpanded = true
                default:
                    callbacks.onCustomTool(tool)
                }
            }
            return
        }

        // 未圈选（全屏待命态）：1–9 按图片工具顺序直接对整屏生效
        guard case .none = viewModel.state else { return }
        let ordered = toolsStore.tools(for: .image)
        guard index >= 0, index < ordered.count else { return }
        let tool = ordered[index]
        Haptics.confirm()
        switch tool.id {
        case ToolDefinition.builtInImageTranslateID:
            toggleFullScreenTranslation()
        case ToolDefinition.builtInImageVisualizeID:
            callbacks.onVisualizeScreen()
        case ToolDefinition.builtInImageEditID:
            toolbarState.fullScreenEditMode = true
            _ = focusAskBar()
        default:
            callbacks.onCustomScreenTool(tool)
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event -> NSEvent? in
            var consume = false
            MainActor.assumeIsolated {
                guard let self, self.isPresenting else { return }
                if let eventWindow = event.window, let overlayWindow = self.window, eventWindow !== overlayWindow {
                    return
                }
                let firstResponder = self.window?.firstResponder
                let editor = firstResponder as? NSTextView
                let canRunCommands: Bool = {
                    if self.viewModel.miniToolbarKind != nil { return true }
                    if case .none = self.viewModel.state { return true }
                    return false
                }()
                let keyContext = OverlayKeyContext(
                    mode: self.mode,
                    canRunCommands: canRunCommands,
                    imageEditExpanded: self.toolbarState.imageEditExpanded || self.toolbarState.fullScreenEditMode,
                    voiceActive: self.sheetModel.voiceState == .preparing || self.sheetModel.voiceState == .listening,
                    voiceEntryEnabled: ResultVoiceInput.isUIEnabled,
                    hasDetailURL: self.sheetModel.detailURL != nil,
                    inTextEditor: editor != nil,
                    editorHasMarkedText: editor?.hasMarkedText() == true,
                    editorHasSelection: (editor?.selectedRange().length ?? 0) > 0,
                    inWebView: Self.responderIsInWebView(firstResponder),
                    canCopySelection: self.viewModel.selectedText != nil || self.viewModel.rectSelection != nil
                )
                let action = OverlayKeyRouter.route(input: OverlayKeyInput(event: event), context: keyContext)
                switch action {
                case .passthrough:
                    return
                case .consumeSilent:
                    consume = true
                case .collapseImageEdit:
                    self.toolbarState.imageEditExpanded = false
                    self.toolbarState.fullScreenEditMode = false
                    self.resignTextFocusIfNeeded()
                    consume = true
                case .stopVoice:
                    self.sheetModel.stopVoiceInput()
                    consume = true
                case .closeDetail:
                    self.sheetModel.detailURL = nil
                    consume = true
                case .dismiss:
                    self.callbacks.onDismiss()
                    consume = true
                case .fireShotFullScreen:
                    self.shotViewModel.fireFullScreen()
                    consume = true
                case .copySelection:
                    if let text = self.viewModel.selectedText {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(text, forType: .string)
                        Haptics.confirm()
                        self.toolbarState.showToast(L10n.t("overlay.copied_text", "已复制文字"))
                        consume = true
                    } else if let rect = self.viewModel.rectSelection {
                        // 图片选区:coordinator 按坐标真源裁剪写剪贴板(v2,复制按钮已移除)
                        self.callbacks.onCopyImage(rect)
                        self.toolbarState.showToast(L10n.t("overlay.copied_image", "已复制图片"))
                        consume = true
                    }
                case .toggleVoice:
                    Haptics.confirm()
                    if self.viewModel.miniToolbarKind != nil {
                        self.callbacks.onVoiceInputSelection()
                    } else {
                        self.callbacks.onVoiceInputScreen()
                    }
                    consume = true
                case .triggerTool(let index):
                    self.dispatchToolShortcut(index: index)
                    consume = true
                case .focusAskBar:
                    if self.focusAskBar() {
                        consume = true
                    }
                case .focusAskBarAndForward:
                    // 同步切焦点到原生 NSTextField 后返回原事件（consume = false），
                    // 由 AppKit 直接派发给刚就位的字段编辑器与系统输入法（不吞中/日文拼音首键）。
                    _ = self.focusAskBar()
                    consume = false
                }
            }
            return consume ? nil : event
        }
    }
}
