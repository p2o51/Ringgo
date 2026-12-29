import AppKit
import WebKit
import C2SCore

/// Google AI 模式翻译:在一个看不见的网页里问 AI 模式,只把回答的文字读出来,放进原生结果框。
///
/// 一次翻译 = 一次 `AIModeTranslationRun`:从热池借一个 WebView → 垫进可见窗口的 1×1 小洞里
/// (见 `HiddenWebContainer`)→ 打开 AI 模式结果页 → 页面脚本边写边报 → 写完立刻把 WebView 还回去。
///
/// 失败时**绝不**自己换别的引擎:抛出 `TranslationEngineError`,由界面让用户选。
/// 人机验证 / 同意条款页会留住那个网页(`blockedPage`),用户可以就地处理完再接着翻译。
@MainActor
final class AIModeTranslationEngine: StreamingTranslationEngine {
    nonisolated let kind: TranslationEngineKind = .googleAIMode

    struct Timeouts {
        /// 多久还没有第一个字就算失败。
        var firstText: TimeInterval = 15
        /// 指定了 Neon / Carbon 时:要先开落地页选档位,模型也想得更久。
        var firstTextWithModel: TimeInterval = 60
        /// 写到一半停住多久就收尾(5000 字的回答实测中途会停 6 秒多)。
        var stall: TimeInterval = 20
    }

    var timeouts = Timeouts()
    /// 单测 / 截图:不连 Google,自己往 WebView 里放页面。
    var loadOverride: ((WKWebView, URL) -> Void)?

    private let model: AIModeModel
    private let host: @MainActor () -> NSView?
    private var run: AIModeTranslationRun?
    private var begunRequest: TranslationRequest?

    /// - Parameter host: 一个可见窗口里的视图(浮窗 / 圈选覆盖层),网页要垫在它里面才会正常运行。
    init(model: AIModeModel = .default, host: @escaping @MainActor () -> NSView?) {
        self.model = model
        self.host = host
    }

    static func url(for request: TranslationRequest) -> URL? {
        SearchURLBuilder.googleSearch(
            query: AIModeTranslationText.prompt(text: request.text, target: request.target),
            viewport: HiddenWebContainer.pageSize, darkMode: AIModePage.isDarkAppearance, aiMode: true)
    }

    /// 立刻开始加载(同步借走热 WebView);随后的 `translate` 接着等这一次的结果。
    func begin(_ request: TranslationRequest) {
        discard()
        guard let host = host(), let url = Self.url(for: request) else { return }
        let run = AIModeTranslationRun(source: request.text, url: url, model: model,
                                       timeouts: timeouts, loadOverride: loadOverride)
        self.run = run
        begunRequest = request
        run.start(in: host)
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationOutput {
        try await translate(request, onPartial: { _ in })
    }

    func translate(_ request: TranslationRequest,
                   onPartial: @escaping @MainActor (String) -> Void) async throws -> TranslationOutput {
        if begunRequest != request || run == nil { begin(request) }
        begunRequest = nil // 同一请求再来一次(重试)要重新加载
        guard let run else { throw TranslationEngineError.aiModeUnavailable }
        return try await run.result(onPartial: onPartial)
    }

    /// 需要用户处理的页面(人机验证 / 同意条款);没有就是 nil。
    var blockedPage: NSView? { run?.blockedPage }

    /// 用户正在 `blockedPage` 上处理:等页面回到结果页,接着读译文。`onPassed` = 可以把页面收起来了。
    func continueAfterBlock(onPassed: @escaping @MainActor () -> Void,
                            onPartial: @escaping @MainActor (String) -> Void) async throws -> TranslationOutput {
        guard let run, run.blockedPage != nil else { throw TranslationEngineError.aiModeUnavailable }
        return try await run.resume(onPassed: onPassed, onPartial: onPartial)
    }

    /// 结束并归还 WebView(关窗、切工具、换引擎)。幂等。
    func discard() {
        run?.tearDown()
        run = nil
        begunRequest = nil
    }
}

// MARK: - 一次翻译

@MainActor
final class AIModeTranslationRun: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let source: String
    private let url: URL
    private let model: AIModeModel
    private let timeouts: AIModeTranslationEngine.Timeouts
    private let loadOverride: ((WKWebView, URL) -> Void)?

    private var entry: WarmWebViewPool.Entry?
    private var container: HiddenWebContainer?
    private var messageProxy: LookupScriptProxy?
    private var modelTask: Task<Void, Never>?
    private var timer: DispatchWorkItem?

    private var continuation: CheckedContinuation<TranslationOutput, Error>?
    /// 还没人等结果时先到的结局。
    private var outcome: Result<TranslationOutput, Error>?
    private var onPartial: ((String) -> Void)?
    private var onPassed: (() -> Void)?
    private var latest = ""
    private var modelNote: String?
    private(set) var isBlocked = false

    init(source: String, url: URL, model: AIModeModel, timeouts: AIModeTranslationEngine.Timeouts,
         loadOverride: ((WKWebView, URL) -> Void)?) {
        self.source = source
        self.url = url
        self.model = model
        self.timeouts = timeouts
        self.loadOverride = loadOverride
    }

    var blockedPage: NSView? { isBlocked ? entry?.webView : nil }

    func start(in host: NSView) {
        let entry = WarmWebViewPool.shared.checkout()
        self.entry = entry
        let webView = entry.webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        let proxy = LookupScriptProxy { [weak self] body in self?.receive(body) }
        messageProxy = proxy
        webView.configuration.userContentController.add(proxy, name: AIModeAnswerReader.messageName)
        let container = HiddenWebContainer(webView: webView)
        self.container = container
        host.addSubview(container, positioned: .below, relativeTo: nil)
        load()
    }

    private func load() {
        guard let webView = entry?.webView else { return }
        let needsModel = AIModeModelPicker.pageName(model) != nil
        armTimer(needsModel ? timeouts.firstTextWithModel : timeouts.firstText)
        if let loadOverride {
            loadOverride(webView, url)
        } else if needsModel {
            // 指定了档位:落地页「+」选好再由页面提交;选不成会自己改用默认模型
            modelTask = Task { @MainActor [weak self, url, model] in
                let outcome = await AIModeModelPicker.run(url: url, model: model, in: webView)
                guard !Task.isCancelled else { return }
                self?.modelNote = outcome.note
                self?.modelTask = nil
            }
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func result(onPartial: @escaping (String) -> Void) async throws -> TranslationOutput {
        self.onPartial = onPartial
        if !latest.isEmpty { onPartial(latest) }
        return try await wait()
    }

    func resume(onPassed: @escaping () -> Void, onPartial: @escaping (String) -> Void) async throws -> TranslationOutput {
        self.onPassed = onPassed
        self.onPartial = onPartial
        return try await wait()
    }

    private func wait() async throws -> TranslationOutput {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    tearDown()
                } else if let outcome {
                    self.outcome = nil
                    continuation.resume(with: outcome)
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.tearDown() }
        }
    }

    // MARK: 结局

    private func settle(_ result: Result<TranslationOutput, Error>) {
        timer?.cancel()
        onPartial = nil
        onPassed = nil
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        } else {
            outcome = result
        }
    }

    private func succeed(complete: Bool) {
        let text = latest
        guard !text.isEmpty else { return fail(.aiModeUnavailable) }
        let notes = [modelNote, complete ? nil : L10n.t("lookup.note.incomplete", "Google 没有写完，译文可能不完整。")]
        let note = notes.compactMap { $0 }.joined(separator: "\n")
        releasePage()
        settle(.success(TranslationOutput(text: text, detectedSource: nil, note: note.isEmpty ? nil : note)))
    }

    private func fail(_ error: Error) {
        releasePage()
        settle(.failure(error))
    }

    private func fail(_ error: TranslationEngineError) { fail(error as Error) }

    /// 需要人来处理的页面:网页留着,等 `resume`。
    private func block(_ error: TranslationEngineError) {
        guard !isBlocked else { return } // 验证页自己刷新 / 换题
        modelTask?.cancel()
        modelTask = nil
        isBlocked = true
        settle(.failure(error))
    }

    func tearDown() {
        releasePage()
        if continuation != nil { settle(.failure(CancellationError())) }
    }

    /// 归还 WebView(译文已经在原生文字里,网页不再占内存)。幂等。
    private func releasePage() {
        timer?.cancel()
        modelTask?.cancel()
        modelTask = nil
        isBlocked = false
        guard let entry else { return }
        self.entry = nil
        entry.webView.configuration.userContentController
            .removeScriptMessageHandler(forName: AIModeAnswerReader.messageName)
        messageProxy = nil
        entry.webView.removeFromSuperview()
        container?.removeFromSuperview()
        container = nil
        WarmWebViewPool.shared.recycle(entry)
    }

    private func armTimer(_ seconds: TimeInterval) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.entry != nil, !self.isBlocked else { return }
                if self.latest.isEmpty { self.fail(URLError(.timedOut)) } else { self.succeed(complete: false) }
            }
        }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: 页面 → 文字

    private func receive(_ body: Any) {
        guard entry != nil, !isBlocked, let message = body as? [String: Any],
              let raw = message["t"] as? String else { return }
        let done = (message["d"] as? Bool) ?? false
        let text = AIModeTranslationText.clean(raw, source: source, isFinal: done)
        if done {
            latest = text
            succeed(complete: true)
            return
        }
        guard !text.isEmpty, text != latest else { return }
        latest = text
        armTimer(timeouts.stall)
        onPartial?(text)
    }

    // MARK: 页面状态

    enum PageKind: Equatable { case answer, humanCheck, consent, other }

    static func kind(of url: URL?) -> PageKind {
        guard let url, url.scheme?.lowercased().hasPrefix("http") == true, let host = url.host?.lowercased() else {
            return .other
        }
        if url.path.hasPrefix("/sorry") { return .humanCheck }
        if host.hasPrefix("consent.") || host == "accounts.google.com" { return .consent }
        if host == "google.com" || host.hasPrefix("www.google."), url.path == "/search" { return .answer }
        return .other
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        switch Self.kind(of: webView.url) {
        case .humanCheck: block(.humanCheck)
        case .consent: block(.consentNeeded)
        case .other: break
        case .answer:
            if isBlocked {
                // 用户处理完了:页面回到结果页
                isBlocked = false
                container?.adopt(webView)
                onPassed?()
                onPassed = nil
                if AIModePage.query(of: webView.url) == nil { // 选档位时被拦的,回到的是空白落地页
                    webView.load(URLRequest(url: url))
                }
                armTimer(timeouts.firstText)
            }
            webView.evaluateJavaScript(AIModeAnswerReader.script, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if !isBlocked, modelTask == nil, Self.kind(of: webView.url) == .other { fail(.aiModeUnavailable) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // 人机验证页本身就是 429,要放行;别的错误状态没有译文可读
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse,
           http.statusCode >= 400, Self.kind(of: http.url) == .answer {
            decisionHandler(.cancel)
            fail(.aiModeUnavailable)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    private func navigationFailed(_ error: Error) {
        let error = error as NSError
        // 被新导航顶掉 / 我们自己取消的不算
        guard entry != nil, !isBlocked, error.domain == NSURLErrorDomain, error.code != NSURLErrorCancelled else { return }
        if latest.isEmpty { fail(URLError(URLError.Code(rawValue: error.code))) } else { succeed(complete: false) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard entry != nil else { return }
        if latest.isEmpty { fail(.aiModeUnavailable) } else { succeed(complete: false) }
    }

    /// 看不见的页面不许去别处;用户在验证页上点的外部链接交给默认浏览器。
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame ?? true, let url = navigationAction.request.url,
           ResultWebView.isExternalDestination(url), Self.kind(of: url) == .other {
            if isBlocked { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

// MARK: - 看不见但照常运行的网页

/// 给网页一个 1×1 的洞:网页按正常尺寸排版,露出来的只有一个点,而且垫在窗口内容最底层、窗口圆角外。
///
/// 不能用 `isHidden` 或 alpha = 0 藏:那样 WebKit 会暂停 requestAnimationFrame(见 `LookupWebBody` 占位层的说明)。
/// 实测这样放着 rAF 与 visibilityState 都正常。
@MainActor
final class HiddenWebContainer: NSView {
    static let pageSize = CGSize(width: 390, height: 700)

    init(webView: WKWebView) {
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        wantsLayer = true
        layer?.masksToBounds = true
        autoresizingMask = [.maxXMargin, .maxYMargin]
        adopt(webView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 把网页(重新)收进洞里。
    func adopt(_ webView: WKWebView) {
        webView.removeFromSuperview()
        webView.autoresizingMask = []
        webView.frame = NSRect(origin: .zero, size: Self.pageSize)
        addSubview(webView)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}
