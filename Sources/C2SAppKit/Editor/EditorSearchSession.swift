import AppKit
import SwiftUI
import WebKit
import C2SCore

/// 截图编辑器里的搜索(每个窗口一份,关窗即结束):按下一个工具 → 压平当前画布 → 上传到 Lens →
/// 在同一个 Lens 会话里问 → 结果交给面板。
///
/// - 图和标注没变时沿用上一次的 Lens 会话,不再上传;「重试」一定重新上传。
/// - 翻译、提问、自定义文字工具:网页垫在看不见的地方(`HiddenWebContainer`),只把回答读出来(`AIModeAnswerReader`);
///   识图、可视化、改图:面板里就是 Google 的页面。读不出回答时退回整页,不会空着。
/// - 按下工具之前什么都不上传。
@MainActor
final class EditorSearchSession: NSObject, ObservableObject {

    enum Action {
        case visualSearch
        case tool(ToolDefinition)
        case edit(String)
        case ask(String)
    }

    static let visualSearchID = "lens"
    static let askID = "ask"

    enum Recovery: Equatable { case retry, login, showPage }

    /// 面板里此刻是什么。
    enum Face: Equatable {
        case none
        case waiting
        case answer(EditorAnswerText, question: String?, note: String?, done: Bool)
        case page
        case error(String, [Recovery])
    }

    struct Request {
        enum Style: Equatable { case page, answer(findsPicture: Bool) }
        let id: String
        /// nil = 纯识图。
        let prompt: String?
        /// 面板最上面灰字的那句(用户自己打的问题)。
        let question: String?
        let style: Style
        let model: AIModeModel
        var document: AnnotationDocument
    }

    struct Timing {
        /// 多久还没有内容,面板先出来。
        var reveal: TimeInterval = 3
        /// 结果页打开以后多久读不出回答就显示整页。
        var unreadable: TimeInterval = 20
        /// 从按下到现在什么都没等到。
        var total: TimeInterval = 45
        /// 指定了 Neon / Carbon:要先选档位,也想得更久。
        var totalWithModel: TimeInterval = 90
        /// 写到一半停住多久就收尾。
        var stall: TimeInterval = 20
        /// Lens 会话多久以后不再沿用。
        var sessionAge: TimeInterval = 30 * 60
    }

    // MARK: 给界面看的

    /// 有颜色的那个词:正在找的,或结果正摆着的。
    @Published private(set) var currentID: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isOpen = false
    /// 改图:输入框里写的是「怎么改」。
    @Published var isEditing = false
    @Published private(set) var face: Face = .none
    /// 新结果还没到,旧的先淡着。
    @Published private(set) var isStale = false
    @Published private(set) var notice: String?
    /// 点开的结果链接,在同一块面板里看。
    @Published private(set) var detail: (url: URL, token: Int)?
    @Published private(set) var pageURL: URL?

    /// 面板要重画 / 重新量高;`fresh` = 换了一个新结果(可以重新选边)。
    var onRender: ((_ fresh: Bool) -> Void)?
    var onClose: (() -> Void)?
    /// 工具里的 {target_language}。
    var targetLanguage: () -> String = { "" }
    var editModel: () -> AIModeModel = { .default }

    var timing = Timing()
    /// 测试 / 截图:不连 Google。
    var loadOverride: ((WKWebView, Load) -> Void)?

    enum Load {
        case upload(LensUploadPayload)
        case url(URL)
        case prompt(URL, AIModeModel)
    }

    /// 语音提问(入口暂时隐藏,见 `ResultVoiceInput.isUIEnabled`)。
    let voice = ResultSheetModel()

    // MARK: 内部

    private enum Phase { case idle, uploading, asking, login }

    private let model: EditorModel
    /// 看不见的网页垫在哪(窗口内容视图)。
    private weak var host: NSView?
    /// 网页可见时放哪。
    private weak var pageHolder: NSView?
    /// 网页可见时的尺寸(先按这个排好,搬进去不用重排)。
    var pageSize: () -> CGSize = { HiddenWebContainer.pageSize }

    private var entry: WarmWebViewPool.Entry?
    private var container: HiddenWebContainer?
    private var proxy: LookupScriptProxy?
    private var coordinator: ResultWebView.Coordinator?

    private var phase: Phase = .idle
    private var request: Request?
    private var lens: (document: AnnotationDocument, base: URL, date: Date)?
    /// 已经摆出来的结果(取消新的时退回它;同一个工具再按时直接用)。
    private var shown: (request: Request, face: Face, date: Date)?
    private var generation = 0
    private var attempt = 0
    private var prepareTask: Task<Void, Never>?
    private var modelTask: Task<Void, Never>?
    private var timers: [String: DispatchWorkItem] = [:]
    private var staleVSRID: String?
    private var sawUploadCommit = false
    /// 开始前网页上的那句提问:它迟到的首帧 / 文字不算这一次的。
    private var staleQuery: String?
    private var blocked = false
    /// 指定的档位没用上时,结果上面说一句。
    var modelNote: String?
    private var answerPageSeen = false
    private(set) var uploadCount = 0

    init(model: EditorModel) {
        self.model = model
        super.init()
        voice.onVoiceStateChange = { [weak self] state in
            guard let self else { return }
            self.objectWillChange.send()
            switch state {
            case .submitted(let spoken): self.perform(.ask(spoken))
            case .failed(let failure): self.fail(failure.message, [])
            default: break
            }
        }
    }

    func attach(host: NSView, pageHolder: NSView) {
        self.host = host
        self.pageHolder = pageHolder
    }

    var webView: WKWebView? { entry?.webView }

    // MARK: - 用户按了什么

    /// 操作条上的词:正在找 → 取消;结果正摆着 → 收起;其余 → 开始。
    func press(_ action: Action) {
        if currentID == Self.id(of: action) {
            if isBusy { cancel() } else { close() }
            return
        }
        perform(action)
    }

    /// 改图:先写怎么改,回车才开始。
    func pressEdit() {
        if isEditing {
            isEditing = false
        } else if currentID == ToolDefinition.builtInImageEditID {
            if isBusy { cancel() } else { close() }
        } else {
            isEditing = true
        }
    }

    func submit(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        perform(isEditing ? .edit(text) : .ask(text))
    }

    func perform(_ action: Action) {
        model.commitTextEditing()
        start(makeRequest(action), forceUpload: false)
    }

    func retry() {
        guard var request else { return }
        model.commitTextEditing()
        request.document = model.document
        start(request, forceUpload: true)
    }

    /// 收起面板(×、Esc、再按一次)。结果留着,没有新的之前再按同一个工具马上就有。
    func close() {
        stopWork()
        isBusy = false
        isOpen = false
        isStale = false
        currentID = nil
        detail = nil
        onClose?()
    }

    func cancel() {
        guard isBusy else { return }
        stopWork()
        isBusy = false
        // 旧结果只是淡着、还没被换掉 → 退回它
        if isOpen, isStale, let shown {
            isStale = false
            currentID = shown.request.id
            request = shown.request
            onRender?(false)
        } else {
            if shown?.face == .page { shown = nil } // 网页已经走开了
            close()
        }
    }

    /// Esc:退出改图 → 取消 / 收起。返回 false = 没有可收的。
    func escape() -> Bool {
        if isEditing { isEditing = false; return true }
        if isBusy { cancel(); return true }
        if isOpen { close(); return true }
        return false
    }

    func recover(_ recovery: Recovery) {
        switch recovery {
        case .retry:
            retry()
        case .showPage:
            showPage()
        case .login:
            guard let url = URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fwww.google.com%2F"),
                  let webView = readyWebView() else { return }
            phase = .login
            webView.load(URLRequest(url: url))
            showPage()
        }
    }

    func openDetail(_ url: URL) {
        detail = (url, (detail?.token ?? 0) + 1)
        onRender?(false)
    }

    func closeDetail() {
        detail = nil
        onRender?(false)
    }

    func toggleVoice() {
        if voice.voiceState == .preparing || voice.voiceState == .listening {
            voice.finishVoiceInput()
        } else {
            voice.startVoiceInput()
        }
    }

    var answerText: String? {
        guard case .answer(let text, _, _, let done) = face, done, !text.isEmpty else { return nil }
        return text.plain
    }

    func copyAnswer() -> Bool {
        guard let answerText else { return false }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(answerText, forType: .string)
        Haptics.confirm()
        return true
    }

    /// 识图页与上传会话绑定,在别的浏览器里打不开。
    var openInBrowserDisabledReason: String? {
        if detail != nil { return nil }
        if request?.id == Self.visualSearchID, face == .page, Self.vsrid(of: pageURL) != nil {
            return L10n.t("result.lens_bound_reason", "Lens 结果与本面板会话绑定,外部浏览器打开会失效")
        }
        if isBusy && !answerPageSeen { return L10n.t("result.page_not_loaded", "页面尚未加载") }
        return pageURL == nil ? L10n.t("result.page_not_loaded", "页面尚未加载") : nil
    }

    // MARK: - 请求

    private static func id(of action: Action) -> String {
        switch action {
        case .visualSearch: return visualSearchID
        case .tool(let tool): return tool.id
        case .edit: return ToolDefinition.builtInImageEditID
        case .ask: return askID
        }
    }

    private func makeRequest(_ action: Action) -> Request {
        let id = Self.id(of: action), document = model.document
        switch action {
        case .visualSearch:
            return Request(id: id, prompt: nil, question: nil, style: .page, model: .default, document: document)
        case .tool(let tool):
            var prompt = tool.renderPrompt(selection: "", targetLanguage: targetLanguage())
            let style: Request.Style
            switch tool.id {
            case ToolDefinition.builtInImageVisualizeID, ToolDefinition.builtInImageEditID: style = .page
            case ToolDefinition.builtInImageTranslateID:
                style = .answer(findsPicture: false)
                prompt += "\n" + L10n.t("prompt.only_translation", "只输出译文本身:不要标题、说明,也不要在最后提问或给建议。")
            default: style = .answer(findsPicture: true) // 自定义工具:回答里有生成的图就改用整页
            }
            return Request(id: id, prompt: prompt, question: nil, style: style, model: tool.model, document: document)
        case .edit(let instruction):
            let prompt = L10n.f("prompt.edit_image",
                                "请用 nano banana 编辑这张图片,直接生成编辑后的图片。编辑要求:%@", instruction)
            return Request(id: id, prompt: prompt, question: nil, style: .page, model: editModel(), document: document)
        case .ask(let text):
            return Request(id: id, prompt: text, question: text, style: .answer(findsPicture: false),
                           model: .default, document: document)
        }
    }

    private func start(_ request: Request, forceUpload: Bool) {
        // 同一张图、同一个工具:刚才的结果还在,直接摆出来(要重新生成的不算)
        if !forceUpload, let shown, shown.request.id == request.id, shown.request.prompt == request.prompt,
           request.id == Self.visualSearchID || request.id == ToolDefinition.builtInImageTranslateID,
           shown.request.document == request.document, Date().timeIntervalSince(shown.date) < timing.sessionAge {
            stopWork()
            self.request = shown.request
            currentID = request.id
            isBusy = false
            isStale = false
            isEditing = false
            detail = nil
            face = shown.face
            isOpen = true
            onRender?(true)
            return
        }

        stopWork()
        self.request = request
        currentID = request.id
        isBusy = true
        isEditing = false
        detail = nil
        blocked = false
        modelNote = nil
        answerPageSeen = false
        if isOpen {
            if case .answer(let text, _, _, _) = face, !text.isEmpty {
                isStale = true
            } else {
                notice = nil
                face = .waiting
            }
            onRender?(false)
        }
        guard readyWebView() != nil else { return fail(TranslationEngineError.userMessage(for: TranslationEngineError.emptyResult), [.retry]) }
        concealPage()
        if shown?.face == .page { shown = nil } // 网页要去别处了
        staleQuery = AIModePage.query(of: webView?.url)

        after("reveal", timing.reveal) { $0.revealEarly() }
        after("total", AIModeModelPicker.pageName(request.model) == nil ? timing.total : timing.totalWithModel) {
            $0.giveUp()
        }
        if !forceUpload, let lens, lens.document == request.document,
           Date().timeIntervalSince(lens.date) < timing.sessionAge {
            ask(base: lens.base, freshlyLoaded: false)
        } else {
            upload(request)
        }
    }

    /// 压平 + 编码在后台;界面不锁(「完成」不闪)。
    private func upload(_ request: Request) {
        phase = .uploading
        lens = nil
        staleVSRID = Self.vsrid(of: webView?.url)
        sawUploadCommit = false
        attempt += 1
        uploadCount += 1
        let source = model.source, document = request.document, attempt = attempt, generation = generation
        prepareTask = Task.detached(priority: .userInitiated) { [weak self] in
            let payload: LensUploadPayload? = {
                guard let flat = AnnotationRenderer.flatten(document, source: source) else { return nil }
                return try? LensService().uploadPayload(for: flat, attempt: attempt)
            }()
            guard !Task.isCancelled else { return }
            await self?.uploadPrepared(payload, generation: generation)
        }
    }

    private func uploadPrepared(_ payload: LensUploadPayload?, generation: Int) {
        guard generation == self.generation, phase == .uploading else { return }
        prepareTask = nil
        guard let payload, let webView else {
            return fail(L10n.t("error.image_search_failed", "图像搜索失败,请重试。"), [.retry])
        }
        load(.upload(payload), in: webView)
    }

    private func ask(base: URL, freshlyLoaded: Bool) {
        guard let request, let webView else { return }
        phase = .asking
        guard let prompt = request.prompt else {
            if !freshlyLoaded { load(.url(base), in: webView) }
            return
        }
        guard let url = SearchURLBuilder.lensMultisearch(currentResultURL: base, text: prompt, aiMode: true) else {
            return fail(L10n.t("error.image_search_failed", "图像搜索失败,请重试。"), [.retry])
        }
        load(.prompt(url, request.model), in: webView)
    }

    private func load(_ load: Load, in webView: WKWebView) {
        if let loadOverride { return loadOverride(webView, load) }
        switch load {
        case .upload(let payload):
            webView.loadHTMLString(payload.html, baseURL: payload.baseURL)
        case .url(let url):
            webView.load(URLRequest(url: url))
        case .prompt(let url, let model):
            guard AIModeModelPicker.pageName(model) != nil else {
                webView.load(URLRequest(url: url))
                return
            }
            // 工具指定了 Neon / Carbon:在带着这张图的 AI 模式页上选好档位,再由页面提交
            let generation = generation
            modelTask = Task { @MainActor [weak self] in
                let outcome = await AIModeModelPicker.run(url: url, model: model, in: webView, keepingPicture: true)
                guard !Task.isCancelled, let self, self.generation == generation else { return }
                self.modelTask = nil
                self.modelNote = outcome.note
                if let note = outcome.note {
                    self.notice = note
                    if self.isOpen { self.onRender?(false) }
                }
            }
        }
    }

    // MARK: - 网页

    /// 借一个 WebView,一直用到关窗。
    private func readyWebView() -> WKWebView? {
        if let entry { return entry.webView }
        guard let host else { return nil }
        let entry = WarmWebViewPool.shared.checkout()
        self.entry = entry
        // 导航规则(详情页、打开 App、403、验证页放行)与圈选面板共用同一份
        let rules = ResultWebView(
            source: .url(AIModePage.landingURL(), token: 0),
            isLoading: Binding(get: { true }, set: { [weak self] loading in if !loading { self?.pageIsReadable() } }),
            onBlocked: { [weak self] reason in self?.fail(reason, [.retry, .login]) },
            onFailure: { [weak self] reason in self?.fail(reason, [.retry]) },
            onURLChange: { [weak self] url in self?.pageMoved(to: url) },
            onOpenDetail: { [weak self] url in self?.openDetail(url) })
        let coordinator = ResultWebView.Coordinator(rules)
        self.coordinator = coordinator
        entry.webView.navigationDelegate = coordinator
        entry.webView.uiDelegate = coordinator
        entry.firstPaintHandler.onFirstPaint = { [weak coordinator, weak webView = entry.webView] href in
            guard let webView else { return }
            coordinator?.handleSearchFirstPaint(href: href, in: webView)
        }
        let proxy = LookupScriptProxy { [weak self] body in self?.receive(body) }
        self.proxy = proxy
        entry.webView.configuration.userContentController.add(proxy, name: AIModeAnswerReader.messageName)
        let container = HiddenWebContainer(webView: entry.webView)
        self.container = container
        host.addSubview(container, positioned: .below, relativeTo: nil)
        return entry.webView
    }

    /// 网页收进看不见的地方,按将来在面板里的尺寸排好。
    private func concealPage() {
        guard let webView else { return }
        if webView.superview !== container { container?.adopt(webView) }
        if case .page? = request?.style { webView.frame = CGRect(origin: .zero, size: pageSize()) }
    }

    private func revealPage() {
        guard let webView, let pageHolder else { return }
        if webView.superview !== pageHolder {
            webView.frame = pageHolder.bounds
            webView.autoresizingMask = [.width, .height]
            pageHolder.addSubview(webView)
        }
    }

    private func pageMoved(to url: URL?) {
        guard let url, let request, let webView else { return }
        let kind = AIModeTranslationRun.kind(of: url)
        if phase == .login {
            pageURL = url
            // 登录完 Google 会回到首页:接着刚才的
            if url.host?.lowercased() == "www.google.com", url.path == "/" || url.path.isEmpty { retry() }
            return
        }
        switch kind {
        case .humanCheck: return block(.humanCheck)
        case .consent: return block(.consentNeeded)
        case .answer, .other: break
        }
        if phase == .uploading {
            guard kind == .answer, let id = Self.vsrid(of: url) else {
                sawUploadCommit = true
                return
            }
            guard sawUploadCommit, id != staleVSRID else { return }
            staleVSRID = nil
            lens = (request.document, url, Date())
            unblock()
            ask(base: url, freshlyLoaded: true)
            pageURL = url
            return
        }
        guard phase == .asking, kind == .answer, !isLate(url) else { return }
        pageURL = url
        unblock()
        guard request.prompt != nil, AIModePage.query(of: url) != nil || modelTask != nil else { return }
        if case .answer(let findsPicture) = request.style {
            webView.evaluateJavaScript(AIModeAnswerReader.script(rich: true, findsPicture: findsPicture),
                                       completionHandler: nil)
            if !answerPageSeen, AIModePage.query(of: url) != nil {
                after("unreadable", timing.unreadable) { $0.showPage(final: true) }
            }
        }
        answerPageSeen = true
    }

    /// 上一页迟到的消息。
    private func isLate(_ url: URL) -> Bool {
        guard let staleQuery, staleQuery != request?.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return AIModePage.query(of: url) == staleQuery
    }

    /// 首帧画出来了(或加载完了)。
    private func pageIsReadable() {
        guard isBusy, phase == .asking, let request, case .page = request.style, !blocked,
              let url = webView?.url, AIModeTranslationRun.kind(of: url) == .answer, !isLate(url) else { return }
        // 选档位用的空白页不算
        if request.prompt != nil, AIModePage.query(of: url) == nil || !answerPageSeen { return }
        showPage(final: true)
    }

    /// 需要用户处理的页面(人机验证 / 同意条款)。
    private func block(_ error: TranslationEngineError) {
        guard !blocked else { return }
        blocked = true
        stopTimers()
        modelTask?.cancel()
        modelTask = nil
        if case .page? = request?.style {
            showPage()
        } else {
            fail(TranslationEngineError.userMessage(for: error), [.showPage, .retry])
        }
    }

    /// 处理完了,页面回到结果页。
    private func unblock() {
        guard blocked, let request else { return }
        blocked = false
        isBusy = true
        after("total", timing.total) { $0.giveUp() }
        if case .answer = request.style {
            face = .waiting
            concealPage()
            onRender?(false)
        }
    }

    // MARK: - 结果

    private func receive(_ body: Any) {
        guard isBusy, phase == .asking, !blocked, answerPageSeen, let request, case .answer = request.style,
              let url = webView?.url, AIModeTranslationRun.kind(of: url) == .answer,
              AIModePage.query(of: url) != nil, !isLate(url),
              let message = body as? [String: Any] else { return }
        if message["p"] as? Bool == true { return showPage(final: true) }
        guard let raw = message["t"] as? String else { return }
        let done = message["d"] as? Bool ?? false
        let text = EditorAnswerText(marked: AIModeTranslationText.cleanPictureAnswer(
            raw, isTranslation: request.id == ToolDefinition.builtInImageTranslateID, isComplete: done))
        guard !text.isEmpty else { return }
        if case .answer(let old, _, _, _) = face, old == text, !done, !isStale { return }
        stopTimer("total")
        stopTimer("unreadable")
        if done {
            deliver(text, note: nil)
        } else {
            after("stall", timing.stall) { session in
                guard case .answer(let text, _, _, _) = session.face else { return }
                session.deliver(text, note: L10n.t("editor.answer.incomplete", "Google 没有写完，可能不完整。"))
            }
            setFace(.answer(text, question: request.question, note: nil, done: false))
        }
    }

    private func deliver(_ text: EditorAnswerText, note: String?) {
        guard let request else { return }
        stopTimers()
        isBusy = false
        setFace(.answer(text, question: request.question, note: note, done: true))
        shown = (request, face, Date())
    }

    private func setFace(_ new: Face) {
        let fresh = isStale || !isOpen || !Self.isAnswer(face)
        notice = modelNote
        isStale = false
        face = new
        isOpen = true
        stopTimer("reveal")
        onRender?(fresh)
    }

    private static func isAnswer(_ face: Face) -> Bool {
        if case .answer = face { return true }
        return false
    }

    /// 网页直接摆进面板。`final` = 这就是结果,不再等。
    private func showPage(final: Bool = false) {
        guard let request else { return }
        stopTimer("reveal")
        revealPage()
        notice = modelNote
        isStale = false
        face = .page
        isOpen = true
        if final || blocked || phase == .login {
            stopTimers()
            isBusy = false
        }
        if final { shown = (request, .page, Date()) }
        onRender?(true)
    }

    /// 等了一会儿还没有内容:面板先出来。
    private func revealEarly() {
        guard isBusy, let request else { return }
        if case .page = request.style, phase == .asking, pageURL != nil,
           request.prompt == nil || answerPageSeen {
            showPage()
            return
        }
        guard !isOpen || isStale else { return }
        isStale = false
        notice = modelNote
        face = .waiting
        isOpen = true
        onRender?(true)
    }

    /// 等到头了:页面开着就给整页,连页面都没有才算失败。
    private func giveUp() {
        if phase == .asking, answerPageSeen {
            showPage(final: true)
        } else {
            fail(TranslationEngineError.userMessage(for: URLError(.timedOut)), [.retry])
        }
    }

    func fail(_ message: String, _ recoveries: [Recovery]) {
        stopTimers()
        prepareTask?.cancel()
        modelTask?.cancel()
        isBusy = false
        isStale = false
        shown = nil
        if !blocked { lens = nil }
        concealPage()
        detail = nil
        notice = nil
        face = .error(message, recoveries)
        isOpen = true
        onRender?(true)
    }

    // MARK: - 收尾

    private func after(_ name: String, _ seconds: TimeInterval, _ work: @escaping @MainActor (EditorSearchSession) -> Void) {
        timers[name]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isBusy else { return }
                work(self)
            }
        }
        timers[name] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func stopTimer(_ name: String) { timers.removeValue(forKey: name)?.cancel() }

    private func stopTimers() {
        timers.values.forEach { $0.cancel() }
        timers = [:]
    }

    private func stopWork() {
        generation += 1
        stopTimers()
        prepareTask?.cancel()
        prepareTask = nil
        modelTask?.cancel()
        modelTask = nil
        if isBusy { webView?.stopLoading() }
        phase = .idle
    }

    /// 关窗:归还网页。幂等。
    func tearDown() {
        stopWork()
        isBusy = false
        voice.stopVoiceInput()
        onRender = nil
        onClose = nil
        guard let entry else { return }
        self.entry = nil
        entry.webView.configuration.userContentController
            .removeScriptMessageHandler(forName: AIModeAnswerReader.messageName)
        proxy = nil
        coordinator = nil
        entry.webView.removeFromSuperview()
        container?.removeFromSuperview()
        container = nil
        WarmWebViewPool.shared.recycle(entry)
    }

    static func vsrid(of url: URL?) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "vsrid" })?.value
    }
}
