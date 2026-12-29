import AppKit
import SwiftUI
import C2SCore

/// ⌥S「划词，不冻结」主流程：
/// 读选中文字（AX → ⌘C 兜底）→ 语言判断 → 紧凑的一次性结果框（无 AI Mode 网页）。
/// - 命中「需要翻译的语言」→ 立即在结果框里输出译文（Google AI 模式 / Apple / Google / DeepL / 大模型；
///   AI 模式在看不见的网页里问，边写边显示，结果框里只有译文文字），
///   顶部可一键切换「解释 / 总结 / 润色 / 自定义一次性工具」或按需展开常规 Google 搜索。
/// - 未命中需要翻译的语言 → 顶部同样提供一次性工具栏，下方展示常规 Google 搜索（非 AI Mode）。
/// - 读不到选区 → 回退圈选（同 ⌘⇧S）。
@MainActor
public final class SelectionLookupController {

    public static let shared = SelectionLookupController(settings: .shared)

    struct Metrics: Equatable {
        var selectionRead: Duration?
        var panelShown: Duration?
        /// 第一批译文可见(不边写边给的引擎 = translationVisible)。
        var firstText: Duration?
        /// 完整译文可见。
        var translationVisible: Duration?
        var searchFirstPaint: Duration?
        var aiTranslationRevealed: Duration?
        /// 翻译引擎本身耗时(请求发出 → 拿到译文)。
        var engineDuration: Duration?
    }

    let settings: SelectionTranslateSettings
    let reader = SelectionReader()
    /// 共享工具库（由 AppCoordinator 注入，确保设置里新建的一次性工具实时同步）。
    var toolsStore: ToolsStore?
    private lazy var fallbackToolsStore = ToolsStore()
    private var activeToolsStore: ToolsStore { toolsStore ?? fallbackToolsStore }

    private(set) lazy var panelController: LookupPanelController = makePanelController()
    private(set) var metrics = Metrics()
    /// 当前浮窗对应的选区与语言判断。
    private(set) var selection: SelectedText?
    private(set) var decision: LanguageGate.Decision?
    private(set) var activeToolID: String?
    private(set) var isSearchVisible = false
    private var request: TranslationRequest?
    private var translationTask: Task<Void, Never>?
    private var isReading = false
    private var pressedAt = ContinuousClock.now
    private var appleBridgeStorage: AnyObject?
    private weak var resultTextBody: LookupTextBody?
    private weak var resultWebBody: LookupWebBody?
    private weak var resultCard: LookupCardView?
    /// 当前结果卡是否提供「替换原文」(⌘↩ 同步)。
    private var canReplace = false
    /// 每次新选区 +1：迟到的异步结果一律作废。
    private var generation = 0
    /// 同一选区内各一次性工具已完成的纯文本结果缓存（切回瞬显）。
    private var cachedResults: [String: CachedResult] = [:]
    private struct CachedResult {
        let text: String
        var note: String?
    }
    /// 正在用的 AI 模式翻译(握着一个看不见的 WebView):切工具、关窗时要归还。
    private var aiModeEngine: AIModeTranslationEngine?
    /// 当前选区的搜索卡:切换工具时原样保留(不重载网页、不闪)。
    private var searchCardCache: (generation: Int, view: LookupCardView, body: LookupWebBody)?
    /// 打开「设置」(缺 key / 配置时错误卡上的按钮;AppDelegate 注入)。
    public var onOpenSettings: (() -> Void)?

    /// 送进翻译引擎的长度上限(整页误选也不至于把请求撑爆);超出时译文下面会写明只翻译了开头。
    /// AI 模式的文字走网址:5000 个汉字约 45 KB,2026-12-30 实测能完整送达并译完。
    static let maxTranslateLength = 5000
    /// 送进搜索卡和 AI 模式网页卡的长度上限。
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
        self.pressedAt = pressedAt
        metrics = Metrics()
        translationTask?.cancel()
        translationTask = nil
        cancelAppleBridge()
        releaseAIMode()
        cachedResults.removeAll()
        searchCardCache = nil
        self.selection = selection

        let text = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let decision = LanguageGate.decide(text: text,
                                           languagesToTranslate: settings.languagesToTranslate,
                                           targetLanguage: settings.targetLanguage)
        self.decision = decision
        lookupLog.info("lookup: decision \(String(describing: decision), privacy: .public)")

        if case .translate = decision {
            activeToolID = ToolDefinition.builtInTextTranslateID
            isSearchVisible = settings.searchCard == .googleSearch
        } else {
            activeToolID = nil
            isSearchVisible = true
        }

        rebuildCards(showPanel: true)
        metrics.panelShown = ContinuousClock.now - pressedAt
        lookupLog.info("lookup: panel shown at \(Self.ms(self.metrics.panelShown!), privacy: .public)")
    }

    /// 切换顶部一次性工具（翻译 / 解释 / 总结 / 润色 / 自定义一次性指令）。
    func selectTool(id: String) {
        guard selection != nil else { return }
        if activeToolID == id { return }
        activeToolID = id
        rebuildCards(showPanel: false)
    }

    /// ⌘1…⌘9:按顶部工具条顺序切换。
    func selectTool(at index: Int) -> Bool {
        let tools = activeToolsStore.oneShotTextTools()
        guard selection != nil, tools.indices.contains(index) else { return false }
        selectTool(id: tools[index].id)
        return true
    }

    /// 显示/隐藏底部的常规 Google 搜索卡（不含 AI Mode）。
    func toggleSearchCard() {
        guard selection != nil else { return }
        // 若没有激活任何一次性工具，则保持搜索卡可见避免空窗
        if isSearchVisible && activeToolID == nil { return }
        isSearchVisible.toggle()
        rebuildCards(showPanel: false)
    }

    public func close() {
        panelController.close()
    }

    // MARK: - 组装卡片

    private func rebuildCards(showPanel: Bool) {
        guard let selection else { return }
        let gen = generation
        let text = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        translationTask?.cancel()
        translationTask = nil
        cancelAppleBridge()
        releaseAIMode()
        resultTextBody = nil
        resultWebBody = nil
        resultCard = nil
        canReplace = false

        let oneShotTools = activeToolsStore.oneShotTextTools()
        let stripItems = oneShotTools.map {
            LookupToolStripView.Item(id: $0.id, title: $0.name, symbol: $0.icon)
        }
        panelController.configureToolStrip(items: stripItems,
                                           activeToolID: activeToolID,
                                           searchVisible: isSearchVisible)
        panelController.toolStrip.onSelectTool = { [weak self] id in
            self?.selectTool(id: id)
        }
        panelController.toolStrip.onToggleSearch = { [weak self] in
            self?.toggleSearchCard()
        }

        var cards: [(view: LookupCardView, sizing: LookupCardLayout.Sizing)] = []
        var pendingSearch: (body: LookupWebBody, url: URL)?
        var pendingOneShotWeb: (body: LookupWebBody, url: URL)?

        var primaryCard: (view: LookupCardView, sizing: LookupCardLayout.Sizing)?
        if let activeID = activeToolID,
           let tool = oneShotTools.first(where: { $0.id == activeID }) {
            if tool.id == ToolDefinition.builtInTextTranslateID {
                let source: String? = {
                    if case .translate(let s, _) = decision { return s }
                    return LanguageGate.detect(text).language
                }()
                let req = TranslationRequest(text: String(text.prefix(Self.maxTranslateLength)),
                                             source: source,
                                             target: settings.targetLanguage)
                self.request = req
                let engineKind = effectiveEngineKind
                if let engine = makeEngine(engineKind, model: tool.model) {
                    let (card, body) = makeTextResultCard(
                        title: pairTitle(req),
                        symbol: "translate",
                        toolTip: engineKind.displayName,
                        loadingText: L10n.t("lookup.translating_plain", "正在翻译…"),
                        allowReplace: selection.isEditable
                    )
                    primaryCard = (card, .fitContent)
                    if let cached = cachedResults[tool.id] {
                        body.setState(.text(cached.text, note: cached.note))
                        card.titleBar.setPreview(cached.text)
                    } else {
                        run(TranslationJob(request: req, toolID: tool.id, generation: gen), with: engine, in: body)
                    }
                }
            } else {
                // 其他一次性 Prompt 工具（解释 / 总结 / 润色 / 自定义一次性指令）
                self.request = nil
                let targetName = LanguageCodes.localizedName(settings.targetLanguage)
                let rendered = tool.renderPrompt(selection: String(text.prefix(Self.maxTranslateLength)),
                                                 targetLanguage: targetName)
                if let llm = settings.makeLLMEngine() {
                    let (card, body) = makeTextResultCard(
                        title: tool.name,
                        symbol: tool.icon,
                        toolTip: llm.model,
                        loadingText: Self.loadingText(for: tool),
                        allowReplace: selection.isEditable && Self.resultCanReplaceSelection(tool)
                    )
                    primaryCard = (card, .fitContent)
                    if let cached = cachedResults[tool.id] {
                        body.setState(.text(cached.text, note: cached.note))
                        card.titleBar.setPreview(cached.text)
                    } else {
                        runOneShotLLMPrompt(engine: llm, prompt: rendered, body: body,
                                            tool: tool, generation: gen)
                    }
                } else {
                    let (card, body, url) = makeOneShotIsolatedCard(tool: tool, prompt: rendered, generation: gen)
                    let sizing: LookupCardLayout.Sizing = isSearchVisible ? .fixedFraction(0.5) : .fill
                    primaryCard = (card, sizing)
                    pendingOneShotWeb = (body, url)
                }
            }
        } else {
            self.request = nil
        }

        var searchCardPair: (view: LookupCardView, sizing: LookupCardLayout.Sizing)?
        if isSearchVisible {
            if let cached = searchCardCache, cached.generation == gen, cached.view.superview != nil {
                searchCardPair = (cached.view, .fill) // 同一选区:网页原样保留
            } else {
                let search = makeSearchCard(query: text, generation: gen)
                searchCardPair = (search.view, .fill)
                pendingSearch = (search.body, search.url)
                searchCardCache = (gen, search.view, search.body)
            }
        } else {
            searchCardCache = nil
        }

        if let primaryCard, let searchCardPair {
            cards = settings.cardOrder == .translationFirst
                ? [primaryCard, searchCardPair]
                : [searchCardPair, primaryCard]
        } else if let primaryCard {
            cards = [primaryCard]
        } else if let searchCardPair {
            cards = [searchCardPair]
        }

        panelController.setCards(cards)
        if let pendingOneShotWeb {
            pendingOneShotWeb.body.load(pendingOneShotWeb.url)
        }
        if let pendingSearch {
            pendingSearch.body.load(pendingSearch.url)
        }
        if showPanel {
            panelController.show()
        } else {
            panelController.applyLayout(animated: true)
        }
    }

    // MARK: - 卡片构造

    /// 常规 Google 搜索卡（绝不启用 AI Mode）。
    private func makeSearchCard(query: String, generation gen: Int) -> (view: LookupCardView, body: LookupWebBody, url: URL) {
        let q = String(query.prefix(Self.maxQueryLength))
        let url = SearchURLBuilder.googleSearch(query: q, viewport: webViewport, darkMode: isDark, aiMode: false)
            ?? URL(string: "https://www.google.com/")!
        let body = LookupWebBody(isolateAnswer: false,
                                 loadingText: L10n.t("lookup.loading_search", "正在打开 Google…"))
        body.onFirstPaint = { [weak self] in
            guard let self, self.generation == gen else { return }
            self.metrics.searchFirstPaint = ContinuousClock.now - self.pressedAt
            lookupLog.info("lookup: search first paint at \(Self.ms(self.metrics.searchFirstPaint!), privacy: .public)")
        }
        let card = LookupCardView(id: .search,
                                  title: L10n.t("lookup.search_kind.search", "Google 搜索"),
                                  symbol: "magnifyingglass",
                                  body: body)
        card.titleBar.setPreview(q)
        card.accessories = [openInBrowserButton(for: body, fallback: url)]
        return (card, body, url)
    }

    /// 原生纯文本一次性结果卡（翻译 + 已配置 LLM 的一次性 Prompt 工具共用）。
    private func makeTextResultCard(title: String,
                                    symbol: String,
                                    toolTip: String,
                                    loadingText: String,
                                    allowReplace: Bool) -> (LookupCardView, LookupTextBody) {
        let body = LookupTextBody()
        let card = LookupCardView(id: .translation, title: title, symbol: symbol, body: body)
        card.titleBar.toolTip = toolTip
        var accessories: [NSView] = [
            LookupCardTitleBar.iconButton(symbol: "doc.on.doc", help: L10n.t("lookup.copy_help", "复制结果（⌘C）")) { [weak self] in
                _ = self?.copyResult()
            },
        ]
        if allowReplace {
            accessories.append(LookupCardTitleBar.iconButton(
                symbol: "arrow.left.arrow.right.square",
                help: L10n.t("lookup.replace_help_key", "替换原文（⌘↩）")) { [weak self] in
                    _ = self?.replaceSelection()
                })
        }
        canReplace = allowReplace
        card.accessories = accessories
        body.onNaturalHeightChange = { [weak self, weak body, weak card] in
            guard let self, let body else { return }
            card?.accessoriesHidden = body.text == nil
            if case .partial = body.state { card?.isBusy = true } else { card?.isBusy = false }
            self.panelController.setContentHeight(body.naturalHeight(forWidth: self.cardWidth), for: .translation)
        }
        card.accessoriesHidden = true
        body.setState(.loading(loadingText))
        resultTextBody = body
        resultCard = card
        return (card, body)
    }

    /// 未配置 LLM API 时的一次性 Prompt 兜底卡：剥离页面顶栏/提问气泡/底部追问框，只保留干净回答正文。
    private func makeOneShotIsolatedCard(tool: ToolDefinition,
                                         prompt: String,
                                         generation gen: Int) -> (LookupCardView, LookupWebBody, URL) {
        let url = SearchURLBuilder.googleSearch(query: String(prompt.prefix(Self.maxQueryLength)),
                                                viewport: webViewport,
                                                darkMode: isDark,
                                                aiMode: true)
            ?? URL(string: "https://www.google.com/")!
        let body = LookupWebBody(isolateAnswer: true,
                                 loadingText: Self.loadingText(for: tool))
        body.pendingURL = url
        body.onRevealed = { [weak self] isolated in
            guard let self, self.generation == gen else { return }
            self.resultCard?.accessoriesHidden = !isolated // 只有隔离出回答才有可复制的正文
            self.metrics.aiTranslationRevealed = ContinuousClock.now - self.pressedAt
            lookupLog.info("lookup: one-shot answer revealed (isolated=\(isolated, privacy: .public)) at \(Self.ms(self.metrics.aiTranslationRevealed!), privacy: .public)")
        }
        let card = LookupCardView(id: .translation, title: tool.name, symbol: tool.icon, body: body)
        card.accessories = [
            LookupCardTitleBar.iconButton(symbol: "doc.on.doc", help: L10n.t("lookup.copy_help", "复制结果（⌘C）")) { [weak self] in
                _ = self?.copyResult()
            },
        ]
        card.accessoriesHidden = true
        resultWebBody = body
        resultCard = card
        return (card, body, url)
    }

    /// 内置工具名都是动词(「正在解释…」);自定义工具名可能是名词,统一说「正在生成…」。
    static func loadingText(for tool: ToolDefinition) -> String {
        tool.isBuiltIn ? L10n.f("lookup.running_tool", "正在%@…", tool.name)
                       : L10n.t("lookup.running_custom", "正在生成…")
    }

    /// 结果能不能拿去替换原文:翻译、润色、自定义改写可以;解释、总结是说明文字,不该覆盖原文。
    static func resultCanReplaceSelection(_ tool: ToolDefinition) -> Bool {
        switch tool.id {
        case ToolDefinition.builtInTextExplainID, ToolDefinition.builtInTextSummarizeID: return false
        default: return true
        }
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

    // MARK: - 翻译 & 一次性指令执行

    /// macOS 14 没有 Apple 本机翻译 → 退到 Google 免费端点。
    private var effectiveEngineKind: TranslationEngineKind {
        if settings.engine == .apple, #unavailable(macOS 15.0) { return .google }
        return settings.engine
    }

    /// 测试注入(截图工具):替换翻译引擎。nil = 按设置组装。
    var engineOverride: ((TranslationEngineKind) -> TranslationEngine?)?

    private func makeEngine(_ kind: TranslationEngineKind, model: AIModeModel = .default) -> TranslationEngine? {
        if let engineOverride { return engineOverride(kind) }
        if kind == .googleAIMode {
            return AIModeTranslationEngine(model: model) { [weak self] in self?.panelController.panel.contentView }
        }
        if #available(macOS 15.0, *) {
            return settings.makeTextEngine(kind: kind, appleBridge: appleBridge)
        }
        return settings.makeNetworkEngine(kind: kind)
    }

    /// 一次翻译的上下文:出错后重试 / 换本机翻译时原样再用。
    private struct TranslationJob {
        let request: TranslationRequest
        let toolID: String
        let generation: Int
    }

    private func run(_ job: TranslationJob, with engine: TranslationEngine, in body: LookupTextBody,
                     download: Bool = false) {
        translationTask?.cancel()
        let request = job.request
        body.setState(.loading(download ? L10n.t("lookup.downloading_model", "正在下载语言包…")
                                        : L10n.t("lookup.translating_plain", "正在翻译…")))
        let started = ContinuousClock.now
        let pending: Task<TranslationOutput, Error>
        if download, #available(macOS 15.0, *), let apple = engine as? AppleTranslationEngine {
            NSApp.activate(ignoringOtherApps: true)
            pending = Task { @MainActor in try await apple.downloadAndTranslate(request) }
        } else if let streaming = engine as? StreamingTranslationEngine {
            if let aiMode = engine as? AIModeTranslationEngine {
                aiModeEngine = aiMode
                aiMode.begin(request) // 同步开跑:先于搜索卡借走热 WebView
            }
            let onPartial = partialHandler(for: job, in: body)
            pending = Task { @MainActor in try await streaming.translate(request, onPartial: onPartial) }
        } else {
            pending = Task.detached(priority: .userInitiated) { try await engine.translate(request) }
        }
        finish(pending, job: job, engine: engine, in: body, started: started)
    }

    private func partialHandler(for job: TranslationJob, in body: LookupTextBody) -> @MainActor (String) -> Void {
        { [weak self, weak body] text in
            guard let self, let body, self.generation == job.generation, self.resultTextBody === body else { return }
            self.show(.partial(text), in: body)
        }
    }

    /// 译文上屏(含边写边显示),并记下首字 / 完成时间。
    private func show(_ state: LookupTextBody.State, in body: LookupTextBody) {
        body.setState(state)
        panelController.panel.displayIfNeeded()
        let now = ContinuousClock.now - pressedAt
        if metrics.firstText == nil { metrics.firstText = now }
        if case .text = state { metrics.translationVisible = now }
    }

    private func finish(_ pending: Task<TranslationOutput, Error>, job: TranslationJob, engine: TranslationEngine,
                        in body: LookupTextBody, started: ContinuousClock.Instant) {
        translationTask = Task { @MainActor [weak self, weak body] in
            do {
                let output = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: {
                    pending.cancel()
                }
                self?.metrics.engineDuration = ContinuousClock.now - started
                guard let self, let body, !Task.isCancelled, self.generation == job.generation else { return }
                let notes = [self.clipNote, output.note].compactMap { $0 }
                let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
                self.cachedResults[job.toolID] = CachedResult(text: output.text, note: note)
                self.resultCard?.titleBar.setPreview(output.text)
                self.show(.text(output.text, note: note), in: body)
                lookupLog.info("lookup: translation visible at \(Self.ms(self.metrics.translationVisible!), privacy: .public) (first text \(Self.ms(self.metrics.firstText!), privacy: .public)) via \(engine.kind.rawValue, privacy: .public)")
            } catch is CancellationError {
                return
            } catch {
                guard let self, let body, !Task.isCancelled, self.generation == job.generation else { return }
                self.showFailure(error, job: job, engine: engine, in: body)
            }
        }
    }

    /// 出错:一句人话 + 能做的事。绝不自己换引擎;换本机翻译要用户点,且只管这一次。
    private func showFailure(_ error: Error, job: TranslationJob, engine: TranslationEngine, in body: LookupTextBody) {
        let message = TranslationEngineError.userMessage(for: error)
        lookupLog.error("lookup: translation failed via \(engine.kind.rawValue, privacy: .public): \(message, privacy: .public)")
        var actions: [LookupTextBody.Action]
        if case TranslationEngineError.modelNotInstalled = error {
            actions = [.init(title: L10n.t("lookup.download_model", "下载语言包")) { [weak self, weak body] in
                guard let self, let body else { return }
                self.run(job, with: engine, in: body, download: true)
            }]
        } else if TranslationEngineError.needsSettings(error), onOpenSettings != nil {
            actions = [.init(title: L10n.t("lookup.open_settings", "打开设置")) { [weak self] in self?.openSettings() }]
        } else if let aiMode = engine as? AIModeTranslationEngine, aiMode.blockedPage != nil {
            actions = [.init(title: L10n.t("lookup.show_page", "显示页面")) { [weak self, weak body] in
                guard let self, let body else { return }
                self.showBlockedPage(of: aiMode, job: job, in: body)
            }]
        } else {
            actions = [retryAction(job, engine: engine, in: body)]
        }
        if let onDevice = onDeviceAction(job, insteadOf: engine, in: body) { actions.append(onDevice) }
        body.setState(.message(message, actions: actions))
    }

    private func retryAction(_ job: TranslationJob, engine: TranslationEngine,
                             in body: LookupTextBody) -> LookupTextBody.Action {
        .init(title: L10n.t("common.retry", "重试")) { [weak self, weak body] in
            guard let self, let body else { return }
            self.run(job, with: engine, in: body)
        }
    }

    /// 「用本机翻译」:只这一次,不改设置。
    private func onDeviceAction(_ job: TranslationJob, insteadOf engine: TranslationEngine,
                                in body: LookupTextBody) -> LookupTextBody.Action? {
        guard engine.kind == .googleAIMode, #available(macOS 15.0, *) else { return nil }
        return .init(title: L10n.t("lookup.use_on_device", "用本机翻译")) { [weak self, weak body] in
            guard let self, let body, let apple = self.makeEngine(.apple) else { return }
            self.run(job, with: apple, in: body)
            self.releaseAIMode()
            self.resultCard?.titleBar.toolTip = apple.kind.displayName
        }
    }

    /// 把 Google 的验证页放进结果框;处理完页面自己收起,接着出译文。
    private func showBlockedPage(of engine: AIModeTranslationEngine, job: TranslationJob, in body: LookupTextBody) {
        guard let page = engine.blockedPage else { return }
        translationTask?.cancel()
        body.setState(.page(page, actions: [retryAction(job, engine: engine, in: body),
                                            onDeviceAction(job, insteadOf: engine, in: body)].compactMap { $0 }))
        let onPartial = partialHandler(for: job, in: body)
        let pending = Task { @MainActor [weak body] in
            try await engine.continueAfterBlock(onPassed: {
                body?.setState(.loading(L10n.t("lookup.translating_plain", "正在翻译…")))
            }, onPartial: onPartial)
        }
        finish(pending, job: job, engine: engine, in: body, started: .now)
    }

    private func releaseAIMode() {
        aiModeEngine?.discard()
        aiModeEngine = nil
    }

    /// 选区比上限长:译文下面写明只翻译了开头。
    private var clipNote: String? {
        selection.flatMap { Self.clipNote(for: $0.text) }
    }

    static func clipNote(for text: String) -> String? {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).count > maxTranslateLength else { return nil }
        return L10n.f("lookup.note.clipped", "文字太长，只翻译了前 %d 个字。", maxTranslateLength)
    }

    private func runOneShotLLMPrompt(engine: LLMTranslationEngine, prompt: String,
                                     body: LookupTextBody, tool: ToolDefinition, generation gen: Int) {
        translationTask?.cancel()
        let pending = Task.detached(priority: .userInitiated) {
            try await engine.runOneShotPrompt(prompt)
        }
        translationTask = Task { @MainActor [weak self, weak body] in
            do {
                let text = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: {
                    pending.cancel()
                }
                guard let self, let body, !Task.isCancelled, self.generation == gen else { return }
                self.cachedResults[tool.id] = CachedResult(text: text)
                body.setState(.text(text))
                self.resultCard?.titleBar.setPreview(text)
                self.panelController.panel.displayIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                guard let self, let body, !Task.isCancelled, self.generation == gen else { return }
                let message = TranslationEngineError.userMessage(for: error)
                if TranslationEngineError.needsSettings(error), self.onOpenSettings != nil {
                    body.setState(.message(message, actions: [
                        .init(title: L10n.t("lookup.open_settings", "打开设置")) { [weak self] in self?.openSettings() }]))
                    return
                }
                body.setState(.message(message, actions: [
                    .init(title: L10n.t("common.retry", "重试")) { [weak self, weak body] in
                        guard let self, let body else { return }
                        body.setState(.loading(Self.loadingText(for: tool)))
                        self.runOneShotLLMPrompt(engine: engine, prompt: prompt, body: body, tool: tool, generation: gen)
                    }]))
            }
        }
    }

    @available(macOS 15.0, *)
    private var appleBridge: AppleTranslationBridge {
        if let bridge = appleBridgeStorage as? AppleTranslationBridge { return bridge }
        let bridge = AppleTranslationBridge()
        appleBridgeStorage = bridge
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

    /// ⌘C / 复制按钮：复制结果正文（支持原生纯文本与隔离回答卡）。
    func copyResult() -> Bool {
        if let text = resultTextBody?.text, !text.isEmpty {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            resultCard?.titleBar.flash(L10n.t("lookup.copied", "已复制"))
            Haptics.confirm()
            return true
        }
        if let webBody = resultWebBody {
            webBody.extractAnswerText { [weak self] text in
                guard let text, !text.isEmpty else { return }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                self?.resultCard?.titleBar.flash(L10n.t("lookup.copied", "已复制"))
                Haptics.confirm()
            }
            return true
        }
        return false
    }

    func copyTranslation() -> Bool { copyResult() }

    private func openSettings() {
        panelController.close()
        onOpenSettings?()
    }

    /// 用结果替换来源 App 里的选中文字(AX 写回;不行就粘贴并还原剪贴板)。
    /// 返回 false = 当前没有可替换的结果(⌘↩ 交还系统)。
    @discardableResult
    func replaceSelection() -> Bool {
        guard canReplace, let selection, let text = resultTextBody?.text, !text.isEmpty else { return false }
        panelController.close()
        Task { @MainActor [reader] in
            let result = await reader.replace(selection, with: text)
            lookupLog.info("lookup: replace via \(String(describing: result), privacy: .public)")
            if result == .failed { NSSound.beep() }
        }
        return true
    }

    // MARK: - 权限

    private func handleMissingAccessibility(fallback: @escaping () -> Void) {
        settings.accessibilityExplained = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.t("lookup.ax.title", "划词需要「辅助功能」权限")
        alert.informativeText = L10n.t("lookup.ax.body",
            "按下划词热键时，Ringgo 需要通过「辅助功能」读取当前应用的选中文字（无法直接读取时会临时复制并在读取后还原剪贴板）。仅在按下热键时读取一次。\n\n请在「系统设置 › 隐私与安全性 › 辅助功能」（macOS 27 为「设备控制和数据访问」）中允许 Ringgo，然后重试。如果列表中已打开仍无效，请先移除再重新添加。")
        alert.addButton(withTitle: L10n.t("lookup.ax.grant", "打开系统设置"))
        alert.addButton(withTitle: L10n.t("lookup.ax.circle", "改用圈选"))
        alert.addButton(withTitle: L10n.t("lookup.ax.cancel", "取消"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            SelectionReader.requestAccessibilityTrust()
            Self.openAccessibilitySettings()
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
        controller.onCopy = { [weak self] in self?.copyResult() ?? false }
        controller.onReplace = { [weak self] in self?.replaceSelection() ?? false }
        controller.onSelectToolIndex = { [weak self] index in self?.selectTool(at: index) ?? false }
        controller.onClose = { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.translationTask?.cancel()
            self.translationTask = nil
            self.cancelAppleBridge()
            self.releaseAIMode()
            self.selection = nil
            self.request = nil
            self.activeToolID = nil
            self.cachedResults.removeAll()
            self.searchCardCache = nil
            self.canReplace = false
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
