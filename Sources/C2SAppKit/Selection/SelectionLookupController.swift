import AppKit
import SwiftUI
import C2SCore

/// ⌥S「划词,不冻结」主流程:
/// 读选中文字(AX → ⌘C 兜底)→ 语言闸门 → 一个浮窗里叠卡片(翻译短卡 / AI 模式翻译半高卡 + 搜索长卡)。
/// 读不到选区 → 回退圈选(同 ⌘⇧S)。
///
/// 性能:取词在后台线程(AX 同步 IPC 加 0.3s 超时);浮窗先出骨架再并行发网页加载与翻译请求;
/// 网页卡用热池 WKWebView。关键时间点(按下热键 → 选区读到 / 浮窗出现 / 译文可见 / 搜索首帧)
/// 记在 `metrics` 并打到 os_log(category "lookup")。
@MainActor
public final class SelectionLookupController {

    public static let shared = SelectionLookupController(settings: .shared)

    struct Metrics: Equatable {
        var selectionRead: Duration?
        var panelShown: Duration?
        var translationVisible: Duration?
        var searchFirstPaint: Duration?
        var aiTranslationRevealed: Duration?
        /// 翻译引擎本身耗时(请求发出 → 拿到译文)。
        var engineDuration: Duration?
    }

    let settings: SelectionTranslateSettings
    let reader = SelectionReader()
    private(set) lazy var panelController: LookupPanelController = makePanelController()
    private(set) var metrics = Metrics()
    /// 当前浮窗对应的选区与翻译请求(替换选中文字、重试用)。
    private(set) var selection: SelectedText?
    private(set) var decision: LanguageGate.Decision?
    private var request: TranslationRequest?
    private var translationTask: Task<Void, Never>?
    private var isReading = false
    private var pressedAt = ContinuousClock.now
    private var appleBridgeStorage: AnyObject?
    private weak var translationBody: LookupTextBody?
    private weak var translationCard: LookupCardView?
    /// 每次换内容 +1:迟到的异步结果(上一轮的翻译/首帧)一律作废。
    private var generation = 0

    /// 送进翻译引擎 / 搜索的长度上限(整页误选也不至于把请求撑爆)。
    static let maxTranslateLength = 5000
    static let maxQueryLength = 1500

    init(settings: SelectionTranslateSettings) {
        self.settings = settings
    }

    // MARK: - 入口

    /// 读选区并展示;读不到就调用 `fallback`(回退圈选)。
    /// 浮窗已开着时再按:选区变了 = 原地换内容;没有选区或选区没变 = 关闭(开关语义)。
    func lookUp(pressedAt: ContinuousClock.Instant = .now, fallback: @escaping () -> Void) {
        guard !isReading else { return }
        guard SelectionReader.isAccessibilityTrusted else {
            handleMissingAccessibility(fallback: fallback)
            return
        }
        isReading = true
        let panelWasVisible = panelController.isVisible
        Task { @MainActor [weak self] in
            guard let self else { return }
            let selection = await self.reader.read(allowCopyFallback: self.settings.copyFallbackEnabled)
            self.isReading = false
            guard let selection else {
                lookupLog.info("lookup: no selection → \(panelWasVisible ? "close" : "circle select", privacy: .public)")
                if panelWasVisible { self.panelController.close() } else { fallback() }
                return
            }
            let readTime = ContinuousClock.now - pressedAt
            // 浮窗开着、选区没变 → 再按一次 = 关闭(开关语义);选区变了 = 原地换内容
            if panelWasVisible, self.panelController.isVisible,
               selection.text == self.selection?.text {
                self.panelController.close()
                return
            }
            self.present(selection, pressedAt: pressedAt)
            self.metrics.selectionRead = readTime
            lookupLog.info("lookup: selection via \(selection.origin == .accessibility ? "AX" : "⌘C", privacy: .public) in \(Self.ms(readTime), privacy: .public)")
        }
    }

    /// 已拿到选区 → 出浮窗(测试 / 截图工具也走这里)。
    func present(_ selection: SelectedText, pressedAt: ContinuousClock.Instant = .now) {
        generation &+= 1
        let gen = generation
        self.pressedAt = pressedAt
        metrics = Metrics()
        translationTask?.cancel()
        translationTask = nil
        cancelAppleBridge()
        self.selection = selection

        let text = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let decision = LanguageGate.decide(text: text,
                                           readLanguages: settings.readLanguages,
                                           targetOverride: settings.targetLanguageOverride)
        self.decision = decision
        lookupLog.info("lookup: decision \(String(describing: decision), privacy: .public)")

        var cards: [(view: LookupCardView, sizing: LookupCardLayout.Sizing)] = []
        let search = makeSearchCard(query: text, generation: gen)
        var translation: (view: LookupCardView, sizing: LookupCardLayout.Sizing)?

        if case .translate(let source, let target) = decision {
            let request = TranslationRequest(text: String(text.prefix(Self.maxTranslateLength)),
                                             source: source, target: target)
            self.request = request
            let engineKind = effectiveEngineKind
            if engineKind == .googleAIMode {
                translation = (makeAITranslationCard(request: request, generation: gen), .fixedFraction(0.5))
            } else if let engine = makeEngine(engineKind) {
                let (card, body) = makeTextTranslationCard(request: request, engine: engineKind)
                translation = (card, .fitContent)
                // 译文是第一屏最有用的内容:请求最先发出(后台执行),再去搭网页卡、出窗
                runTranslation(engine: engine, request: request, body: body, generation: gen)
            }
        } else {
            request = nil
        }

        if let translation {
            cards = settings.cardOrder == .translationFirst
                ? [translation, (search.view, .fill)]
                : [(search.view, .fill), translation]
        } else {
            cards = [(search.view, .fill)]
        }

        panelController.setCards(cards)
        // 网页先发(网络往返最长),再出窗,再发翻译
        search.body.load(search.url)
        if let aiBody = translation?.view.body as? LookupWebBody, let url = aiBody.pendingURL {
            aiBody.load(url)
        }
        panelController.show()
        metrics.panelShown = ContinuousClock.now - pressedAt
        lookupLog.info("lookup: panel shown at \(Self.ms(self.metrics.panelShown!), privacy: .public)")
    }

    public func close() {
        panelController.close()
    }

    // MARK: - 卡片

    private func makeSearchCard(query: String, generation gen: Int) -> (view: LookupCardView, body: LookupWebBody, url: URL) {
        let kind = settings.searchCard
        let q = String(query.prefix(Self.maxQueryLength))
        let url = SearchURLBuilder.googleSearch(query: q, viewport: webViewport, darkMode: isDark,
                                                aiMode: kind == .aiMode)
            ?? URL(string: "https://www.google.com/")!
        let body = LookupWebBody(isolateAnswer: false,
                                 loadingText: L10n.t("lookup.loading_search", "正在打开 Google…"))
        body.onFirstPaint = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.metrics.searchFirstPaint = ContinuousClock.now - self.pressedAt
            lookupLog.info("lookup: search first paint at \(Self.ms(self.metrics.searchFirstPaint!), privacy: .public)")
        }
        let card = LookupCardView(id: .search, title: kind.label,
                                  symbol: kind == .aiMode ? "sparkle.magnifyingglass" : "magnifyingglass",
                                  body: body)
        card.titleBar.setPreview(q)
        card.accessories = [openInBrowserButton(for: body, fallback: url)]
        return (card, body, url)
    }

    private func makeAITranslationCard(request: TranslationRequest, generation gen: Int) -> LookupCardView {
        let targetName = LanguageCodes.localizedName(request.target)
        let prompt = L10n.f("lookup.prompt.ai_translate",
                            "将下面的文字翻译成%1$@,只输出译文:\n\n%2$@",
                            targetName, String(request.text.prefix(Self.maxQueryLength)))
        let url = SearchURLBuilder.googleSearch(query: prompt, viewport: webViewport, darkMode: isDark, aiMode: true)
            ?? URL(string: "https://www.google.com/")!
        let body = LookupWebBody(isolateAnswer: true,
                                 loadingText: L10n.t("lookup.loading_ai_translate", "正在请 Google AI 模式翻译…"))
        body.pendingURL = url
        body.onRevealed = { [weak self] isolated in
            guard let self, self.generation == gen else { return }
            self.metrics.aiTranslationRevealed = ContinuousClock.now - self.pressedAt
            lookupLog.info("lookup: AI translation revealed (isolated=\(isolated, privacy: .public)) at \(Self.ms(self.metrics.aiTranslationRevealed!), privacy: .public)")
        }
        let card = LookupCardView(id: .translation, title: pairTitle(request), symbol: "translate", body: body)
        card.titleBar.setPreview(TranslationEngineKind.googleAIMode.displayName)
        card.accessories = [openInBrowserButton(for: body, fallback: url)]
        return card
    }

    private func makeTextTranslationCard(request: TranslationRequest,
                                         engine: TranslationEngineKind) -> (LookupCardView, LookupTextBody) {
        let body = LookupTextBody()
        let card = LookupCardView(id: .translation, title: pairTitle(request), symbol: "translate", body: body)
        card.titleBar.toolTip = engine.displayName
        var accessories: [NSView] = [
            LookupCardTitleBar.iconButton(symbol: "doc.on.doc", help: L10n.t("lookup.copy_help", "复制译文(⌘C)")) { [weak self] in
                _ = self?.copyTranslation()
            },
        ]
        if selection?.isEditable == true {
            accessories.append(LookupCardTitleBar.iconButton(
                symbol: "arrow.left.arrow.right.square",
                help: L10n.t("lookup.replace_help", "用译文替换选中文字")) { [weak self] in
                    self?.replaceSelection()
                })
        }
        card.accessories = accessories
        body.onNaturalHeightChange = { [weak self, weak body] in
            guard let self, let body else { return }
            self.panelController.setContentHeight(body.naturalHeight(forWidth: self.cardWidth), for: .translation)
        }
        body.setState(.loading(L10n.f("lookup.translating", "正在用 %@ 翻译…", engine.displayName)))
        translationBody = body
        translationCard = card
        return (card, body)
    }

    private func openInBrowserButton(for body: LookupWebBody, fallback: URL) -> NSButton {
        LookupCardTitleBar.iconButton(symbol: "arrow.up.forward.app",
                                      help: L10n.t("common.open_in_browser", "在默认浏览器中打开")) { [weak body] in
            NSWorkspace.shared.open(body?.webView?.url ?? fallback)
        }
    }

    private func pairTitle(_ request: TranslationRequest) -> String {
        let source = request.source.map(LanguageCodes.localizedName) ?? L10n.t("lookup.auto_detect", "自动检测")
        return "\(source) → \(LanguageCodes.localizedName(request.target))"
    }

    // MARK: - 翻译

    /// macOS 14 没有 Apple 本机翻译 → 退到 Google 免费端点。
    private var effectiveEngineKind: TranslationEngineKind {
        if settings.engine == .apple, #unavailable(macOS 15.0) { return .google }
        return settings.engine
    }

    private func makeEngine(_ kind: TranslationEngineKind) -> TranslationEngine? {
        if #available(macOS 15.0, *) {
            return settings.makeTextEngine(kind: kind, appleBridge: appleBridge)
        }
        return settings.makeNetworkEngine(kind: kind)
    }

    private func runTranslation(engine: TranslationEngine, request: TranslationRequest,
                                body: LookupTextBody, generation gen: Int, download: Bool = false) {
        translationTask?.cancel()
        if download {
            body.setState(.loading(L10n.t("lookup.downloading_model", "正在下载翻译模型…")))
        }
        let started = ContinuousClock.now
        // 网络引擎在后台立即开跑(不等主线程搭完浮窗);Apple 引擎本身在主线程
        let pending: Task<TranslationOutput, Error>
        if download, #available(macOS 15.0, *), let apple = engine as? AppleTranslationEngine {
            NSApp.activate(ignoringOtherApps: true) // 系统下载确认框需要前台
            pending = Task { @MainActor in try await apple.downloadAndTranslate(request) }
        } else {
            pending = Task.detached(priority: .userInitiated) { try await engine.translate(request) }
        }
        translationTask = Task { @MainActor [weak self, weak body] in
            do {
                let output = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: {
                    pending.cancel()
                }
                self?.metrics.engineDuration = ContinuousClock.now - started
                guard let self, let body, !Task.isCancelled, self.generation == gen else { return }
                body.setState(.text(output.text))
                self.translationCard?.titleBar.setPreview(output.text)
                self.panelController.panel.displayIfNeeded()
                self.metrics.translationVisible = ContinuousClock.now - self.pressedAt
                lookupLog.info("lookup: translation visible at \(Self.ms(self.metrics.translationVisible!), privacy: .public) via \(engine.kind.rawValue, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                guard let self, let body, !Task.isCancelled, self.generation == gen else { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                lookupLog.error("lookup: translation failed via \(engine.kind.rawValue, privacy: .public): \(message, privacy: .public)")
                if case TranslationEngineError.modelNotInstalled = error {
                    body.onAction = { [weak self, weak body] in
                        guard let self, let body else { return }
                        self.runTranslation(engine: engine, request: request, body: body, generation: gen, download: true)
                    }
                    body.setState(.message(message, actionTitle: L10n.t("lookup.download_model", "下载模型")))
                } else {
                    body.onAction = { [weak self, weak body] in
                        guard let self, let body else { return }
                        body.setState(.loading(L10n.f("lookup.translating", "正在用 %@ 翻译…", engine.kind.displayName)))
                        self.runTranslation(engine: engine, request: request, body: body, generation: gen)
                    }
                    body.setState(.message(message, actionTitle: L10n.t("common.retry", "重试")))
                }
            }
        }
    }

    @available(macOS 15.0, *)
    private var appleBridge: AppleTranslationBridge {
        if let bridge = appleBridgeStorage as? AppleTranslationBridge { return bridge }
        let bridge = AppleTranslationBridge()
        appleBridgeStorage = bridge
        // 1×1 宿主挂在浮窗里:.translationTask 需要在视图树上,系统下载确认框也以此为锚
        let host = NSHostingView(rootView: AppleTranslationHostView(bridge: bridge))
        host.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        panelController.panel.contentView?.addSubview(host, positioned: .below, relativeTo: nil)
        return bridge
    }

    private func cancelAppleBridge() {
        if #available(macOS 15.0, *), let bridge = appleBridgeStorage as? AppleTranslationBridge {
            bridge.cancel()
        }
    }

    // MARK: - 动作

    /// ⌘C / 复制按钮:复制译文。没有译文(只有搜索卡 / AI 模式翻译卡)返回 false,交给系统。
    func copyTranslation() -> Bool {
        guard let text = translationBody?.text, !text.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        translationCard?.titleBar.flash(L10n.t("lookup.copied", "已复制"))
        Haptics.confirm()
        return true
    }

    /// 用译文替换来源 App 里的选中文字(AX 写回;不行就粘贴并还原剪贴板)。
    func replaceSelection() {
        guard let selection, let text = translationBody?.text, !text.isEmpty else { return }
        panelController.close()
        Task { @MainActor [reader] in
            let result = await reader.replace(selection, with: text)
            lookupLog.info("lookup: replace via \(String(describing: result), privacy: .public)")
            if result == .failed { NSSound.beep() }
        }
    }

    // MARK: - 权限

    /// 没有辅助功能权限时每次都说明原因并给「打开辅助功能设置」,不再静默退回圈选
    /// (51 12-12:静默退回让 ⌥S 看起来和 ⌘⇧S 一样)。第一次额外弹系统授权提示,把 Ringgo 加进列表。
    private func handleMissingAccessibility(fallback: @escaping () -> Void) {
        let firstTime = !settings.accessibilityExplained
        settings.accessibilityExplained = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.t("lookup.ax.title", "划词需要「辅助功能」权限")
        alert.informativeText = L10n.t("lookup.ax.body",
            "按下划词热键时,Ringgo 要通过「辅助功能」读取你在当前 App 里选中的文字。读不到时会模拟一次 ⌘C,读完立即把剪贴板原样还原。只在你按热键的那一下读取,不会记录或上传。\n\n在「系统设置 › 隐私与安全性 › 辅助功能」(macOS 27 叫「设备控制和数据访问」)里打开 Ringgo,再按一次热键即可。如果列表里已经打开了却还是不行,把 Ringgo 从列表里删掉再重新加一次。")
        alert.addButton(withTitle: L10n.t("lookup.ax.grant", "打开辅助功能设置"))
        alert.addButton(withTitle: L10n.t("lookup.ax.circle", "这次先圈选"))
        alert.addButton(withTitle: L10n.t("lookup.ax.cancel", "取消"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // 第一次:系统授权提示会把 Ringgo 加进列表并自带「打开系统设置」;之后直接打开那一页。
            if firstTime { SelectionReader.requestAccessibilityTrust() } else { Self.openAccessibilitySettings() }
        case .alertSecondButtonReturn:
            fallback()
        default:
            break
        }
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - 辅助

    private func makePanelController() -> LookupPanelController {
        let controller = LookupPanelController(settings: settings)
        controller.onCopy = { [weak self] in self?.copyTranslation() ?? false }
        controller.onClose = { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.translationTask?.cancel()
            self.translationTask = nil
            self.cancelAppleBridge()
            self.selection = nil
            self.request = nil
        }
        return controller
    }

    private var cardWidth: CGFloat {
        panelController.panel.frame.width - panelController.layout.metrics.padding * 2
    }

    private var webViewport: CGSize {
        CGSize(width: cardWidth, height: panelController.layout.baseHeight)
    }

    private var isDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func ms(_ duration: Duration) -> String {
        let c = duration.components
        let value = Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
        return String(format: "%.0fms", value)
    }
}
