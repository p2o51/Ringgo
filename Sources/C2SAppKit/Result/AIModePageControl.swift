import AppKit
import WebKit
import os

/// 语音 / 模型档位的诊断日志(notice 级,`log show --predicate 'subsystem == "dev.ringgo.Ringgo" AND category == "voice"'` 可查)。
let voiceLog = Logger(subsystem: "dev.ringgo.Ringgo", category: "voice")
import C2SCore

// MARK: - AI 模式页面自带输入框的原生遥控(语音 + 模型档位)
//
// 只用页面自己的界面:语音 = 点页面输入框旁的麦克风(Google 自己识别),
// 模型 = 点输入框左侧「+」菜单里的档位。不接任何别的语音 / 模型 API。
//
// 页面结构(2026-12-13 实测,登录态 + 匿名都一样;aria-label 随界面语言变化):
// - 落地页 https://www.google.com/search?udm=50 底部有输入框 <textarea placeholder="Ask anything">;
//   结果页(带 q)没有输入框 —— 语音、选模型都得在落地页上做,然后由页面自己提交。
// - 麦克风:<button aria-label="Microphone" data-xid="h4gG8">
// - 「+」:<button aria-label="Add files, tools, and select a model">,点开是
//   <div role="menu" data-is-aim-input-menu="true">,档位是 <button role="menuitemradio"
//   aria-checked data-locked data-menu-item-id="1|9|8">「4 Hydrogen • Everyday help」等。
// - 发送:<button aria-label="Send" data-xid="input-plate-send-button">(输入框有字才出现)。
// - 每次新提问档位都会回到 Hydrogen;URL 没有档位参数。
// 选择器全部「先认稳定属性,再认多语言 aria-label,且只在输入框附近找」,认不出就如实返回失败。

/// AI 模式页面的地址判断与页面脚本。
@MainActor
public enum AIModePage {

    /// AI 模式落地页(带输入框)。
    public static func landingURL() -> URL {
        landingURL(darkMode: isDarkAppearance)
    }

    public static func landingURL(darkMode: Bool) -> URL {
        var comps = URLComponents(string: "https://www.google.com/search")!
        var items = [URLQueryItem(name: "udm", value: "50"), URLQueryItem(name: "gsc", value: "2")]
        if darkMode { items.append(URLQueryItem(name: "cs", value: "1")) }
        comps.queryItems = items
        return comps.url!
    }

    static var isDarkAppearance: Bool {
        NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// google.com(含 www)的 /search 且 udm=50。
    nonisolated static func isAIModeURL(_ url: URL?) -> Bool {
        guard let url, isGoogleHost(url.host), url.path == "/search",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return false }
        return items.contains { $0.name == "udm" && $0.value == "50" }
    }

    /// AI 模式 URL 里的提问(没有 / 空 = nil)。
    nonisolated static func query(of url: URL?) -> String? {
        guard let url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let q = items.first(where: { $0.name == "q" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !q.isEmpty else { return nil }
        return q
    }

    /// 带 vsrid 的是 Lens 图搜会话:落地页重提问会丢掉图片,不走档位选择。
    nonisolated static func isLensSession(_ url: URL?) -> Bool {
        guard let url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        return items.contains { $0.name == "vsrid" }
    }

    nonisolated static func isGoogleHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "google.com" || host == "www.google.com"
    }

    /// 结果面板 WebView 的媒体权限:只给 google.com AI 模式页面的麦克风,其余一律拒绝
    /// (摄像头、别的站点、普通搜索页)。系统级麦克风授权仍由 macOS 在首次使用时询问。
    nonisolated static func mediaCaptureDecision(originProtocol: String, originHost: String,
                                                 pageURL: URL?, wantsCamera: Bool) -> WKPermissionDecision {
        guard !wantsCamera, originProtocol.lowercased() == "https", isGoogleHost(originHost),
              isAIModeURL(pageURL) else { return .deny }
        return .grant
    }

    // MARK: 页面脚本

    /// 注入一次、幂等;所有动作都返回短字符串,原生侧按值判断。
    static let script = #"""
    (function () {
      if (window.__c2sAim && window.__c2sAim.v === 1) { return; }
      function vis(e) {
        if (!e) { return false; }
        var r = e.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }
      function label(e) { return (e.getAttribute('aria-label') || '').trim(); }
      function composer() {
        var list = Array.prototype.slice.call(document.querySelectorAll('textarea'));
        for (var i = 0; i < list.length; i++) { if (vis(list[i])) { return list[i]; } }
        return null;
      }
      // 只在输入框附近(往上 8 层祖先内)找:页面别处也可能有同名按钮
      function nearComposer(match) {
        var scope = composer();
        for (var depth = 0; scope && depth < 8; depth++, scope = scope.parentElement) {
          var found = Array.prototype.slice.call(scope.querySelectorAll('button,[role=button]'))
            .filter(function (b) { return vis(b) && match(b); });
          if (found.length) { return found[0]; }
        }
        return null;
      }
      var micRe = /^(microphone|search by voice|voice search|use voice|麦克风|麥克風|语音|語音|按语音搜索|マイク|音声)/i;
      var plusRe = /(select a model|add files|tools|模型|模式|添加|新增|モデル|ファイル|ツール)/i;
      function mic() {
        return nearComposer(function (b) { return b.getAttribute('data-xid') === 'h4gG8'; })
          || nearComposer(function (b) { return micRe.test(label(b)); });
      }
      function plus() {
        return nearComposer(function (b) { return plusRe.test(label(b)) && !micRe.test(label(b)); });
      }
      function send() {
        return nearComposer(function (b) { return b.getAttribute('data-xid') === 'input-plate-send-button'; })
          || nearComposer(function (b) { return /^(send|submit|发送|傳送|送信|提交)/i.test(label(b)); });
      }
      var modelIDs = { hydrogen: '1', neon: '9', carbon: '8' };
      function radios() {
        return Array.prototype.slice.call(document.querySelectorAll('[role=menuitemradio]')).filter(vis);
      }
      function findRadio(name) {
        var list = radios();
        var re = new RegExp('\\b' + name + '\\b', 'i');
        for (var i = 0; i < list.length; i++) { if (re.test(list[i].innerText || label(list[i]))) { return list[i]; } }
        for (var j = 0; j < list.length; j++) { if (list[j].getAttribute('data-menu-item-id') === modelIDs[name]) { return list[j]; } }
        return null;
      }
      window.__c2sAim = {
        v: 1,
        ready: function () { return composer() ? 'ready' : 'waiting'; },
        clickMic: function () {
          var b = mic();
          if (!b) { return 'not-found'; }
          b.click();
          return 'clicked';
        },
        openModelMenu: function () {
          if (radios().length) { return 'open'; }
          var b = plus();
          if (!b) { return 'no-plus'; }
          b.click();
          return 'clicked';
        },
        menuOpen: function () { return radios().length ? 'open' : 'closed'; },
        pickModel: function (name) {
          var r = findRadio(name);
          if (!r) { return radios().length ? 'not-found' : 'no-menu'; }
          if (r.getAttribute('data-locked') === 'true' || r.getAttribute('aria-disabled') === 'true') {
            var p = plus(); if (p) { p.click(); } // 关菜单,保持 Hydrogen
            return 'locked';
          }
          var already = r.getAttribute('aria-checked') === 'true';
          r.click(); // 点已选中的项同样会关菜单
          return already ? 'already' : 'picked';
        },
        checkedModel: function () {
          var list = radios();
          for (var i = 0; i < list.length; i++) {
            if (list[i].getAttribute('aria-checked') === 'true') { return (list[i].innerText || '').trim(); }
          }
          return '';
        },
        submit: function (text) {
          var ta = composer();
          if (!ta) { return 'no-composer'; }
          var setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
          ta.focus();
          setter.call(ta, text);
          ta.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));
          var s = send();
          if (s && !s.disabled) { s.click(); return 'sent'; }
          ta.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
          return 'enter';
        }
      };
    })();
    """#

    /// 注入脚本并调用 `window.__c2sAim.<call>`;页面没准备好 / 出错 = nil。
    static func call(_ webView: WKWebView, _ call: String) async -> String? {
        let js = script + "\n;(function(){ try { return String(window.__c2sAim." + call + "); } catch (e) { return 'error'; } })();"
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in
                continuation.resume(returning: result as? String)
            }
        }
    }

    /// JS 字符串字面量(给 pickModel / submit 传参)。
    nonisolated static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    /// 等落地页输入框出现(按 150ms 轮询)。`stale` = 加载前在旧页面打的记号,
    /// 防止旧页面(也可能是 AI 模式页)被误认为已就绪。
    static func waitForComposer(in webView: WKWebView, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            // 人机验证页:不会有输入框,别干等(由页面本身让用户完成验证)
            if webView.url?.path.hasPrefix("/sorry") == true { return false }
            let stale = await withCheckedContinuation { continuation in
                webView.evaluateJavaScript("window.__c2sStale === 1") { result, _ in
                    continuation.resume(returning: (result as? Bool) ?? false)
                }
            }
            if !stale, await call(webView, "ready()") == "ready" {
                return true
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    /// 带着图的 AI 模式落地页:同一个 Lens 会话,去掉提问(未带 vsrid → nil)。
    nonisolated static func lensLandingURL(for url: URL) -> URL? {
        guard isLensSession(url), var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = comps.queryItems?.filter { $0.name != "q" }
        return comps.url
    }

    /// 在旧页面上打记号后加载落地页。
    static func loadLanding(_ url: URL? = nil, in webView: WKWebView) async {
        _ = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("window.__c2sStale = 1; 1") { _, _ in continuation.resume(returning: ()) }
        }
        webView.load(URLRequest(url: url ?? landingURL()))
    }
}

// MARK: - 模型档位

/// AI 模式模型档位选择(页面「+」菜单)。
///
/// 调用方(工具执行):文字工具走 AI 模式时,把工具的 `model` 交给结果面板:
/// `resultModel.requestAIModeModel(tool.model, for: url)` 再 `showResult(.web(url))`;
/// 面板 WebView 加载这条 URL 时自动走 `run(query:model:in:)`。
/// 失败会回落到 Hydrogen 照常出结果,并经 `ResultSheetModel.onAIModeModelOutcome` 报告,
/// 调用方可以显示一行轻提示(见 `Outcome.note`)。
@MainActor
public enum AIModeModelPicker {

    public enum Failure: Equatable, Sendable {
        /// 落地页输入框没出现(网络慢、人机验证、页面改版)。
        case pageNotReady
        /// 找不到「+」或菜单没打开。
        case menuNotFound
        /// 菜单里没有这个档位。
        case modelNotFound
        /// 档位存在但当前账号用不了。
        case modelLocked
        /// 档位选好了但提交失败。
        case submitFailed
        /// 图搜会话(带图片)不能在落地页重提问。
        case unsupportedQuery
    }

    public enum Outcome: Equatable, Sendable {
        /// Hydrogen / 默认:什么都不做,直接加载原 URL。
        case notNeeded
        /// 已选好档位并提交。
        case applied(AIModeModel)
        /// 没选成,已按 Hydrogen 加载原 URL。
        case fellBack(Failure)

        /// 给用户的一行提示(nil = 不用提示)。
        public var note: String? {
            guard case .fellBack(let failure) = self else { return nil }
            switch failure {
            case .modelLocked:
                return L10n.t("aimode.model.locked", "这个账号用不了所选模型，已用默认模型回答。")
            default:
                return L10n.t("aimode.model.fallback", "没能切换模型，已用默认模型回答。")
            }
        }
    }

    /// 页面里档位名(英文产品名,各语言界面都一样)。
    nonisolated static func pageName(_ model: AIModeModel) -> String? {
        switch model {
        case .default, .hydrogen: return nil
        case .neon: return "neon"
        case .carbon: return "carbon"
        }
    }

    /// 在**已加载好的落地页**上选档位(不提交)。Hydrogen / 默认 = 什么都不做,返回 true。
    @discardableResult
    public static func apply(_ model: AIModeModel, to webView: WKWebView) async -> Bool {
        await select(model, in: webView) == nil
    }

    /// 用指定档位跑一条 AI 模式提问:Hydrogen 直接加载 `url`;其余先开落地页 → 「+」→ 选档位
    /// → 由页面自己提交。任何一步失败都回落为直接加载 `url`(Hydrogen)。
    ///
    /// `keepingPicture`(截图编辑器):带图的提问在同一个 Lens 会话的 AI 模式页上选档位。提交后地址里
    /// 必须还带着这个会话,否则回落——绝不能拿一个没看到图的回答顶上。
    @discardableResult
    public static func run(url: URL, model: AIModeModel, in webView: WKWebView,
                           keepingPicture: Bool = false) async -> Outcome {
        guard pageName(model) != nil else {
            webView.load(URLRequest(url: url))
            return .notNeeded
        }
        let isLens = AIModePage.isLensSession(url)
        guard let query = AIModePage.query(of: url), !isLens || (keepingPicture && !lensPageHasNoComposer) else {
            webView.load(URLRequest(url: url))
            return .fellBack(.unsupportedQuery)
        }
        await AIModePage.loadLanding(isLens ? AIModePage.lensLandingURL(for: url) : nil, in: webView)
        guard await AIModePage.waitForComposer(in: webView, timeout: isLens ? 6 : 8) else {
            // 验证页不算;页面确实没有输入框 → 这次运行里不再白等
            if isLens, !Task.isCancelled, AIModePage.isLensSession(webView.url) { lensPageHasNoComposer = true }
            return fallBack(.pageNotReady, url: url, in: webView)
        }
        if let failure = await select(model, in: webView) {
            return fallBack(failure, url: url, in: webView)
        }
        let submitted = await AIModePage.call(webView, "submit(\(AIModePage.jsString(query)))")
        guard submitted == "sent" || submitted == "enter" else {
            return fallBack(.submitFailed, url: url, in: webView)
        }
        if isLens, !(await keptPicture(in: webView)) {
            return fallBack(.unsupportedQuery, url: url, in: webView)
        }
        lookupLog.info("ai mode: model \(model.rawValue, privacy: .public) applied")
        return .applied(model)
    }

    private static var lensPageHasNoComposer = false

    /// 提交后等地址变成带提问的结果页,并确认还是同一个带图的会话。
    private static func keptPicture(in webView: WKWebView) async -> Bool {
        for _ in 0..<40 {
            if Task.isCancelled { return false }
            if AIModePage.query(of: webView.url) != nil { return AIModePage.isLensSession(webView.url) }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    private static func fallBack(_ failure: Failure, url: URL, in webView: WKWebView) -> Outcome {
        // 已取消:这个 WebView 可能已经还给热池,不能再往里加载
        guard !Task.isCancelled else { return .fellBack(failure) }
        lookupLog.info("ai mode: model fallback \(String(describing: failure), privacy: .public)")
        webView.load(URLRequest(url: url))
        return .fellBack(failure)
    }

    /// nil = 成功(或不需要)。
    private static func select(_ model: AIModeModel, in webView: WKWebView) async -> Failure? {
        guard let name = pageName(model) else { return nil }
        guard await AIModePage.call(webView, "ready()") == "ready" else { return .pageNotReady }
        let opened = await AIModePage.call(webView, "openModelMenu()")
        guard opened == "clicked" || opened == "open" else { return .menuNotFound }
        // 菜单是点开后异步渲染的
        var menuOpen = false
        for _ in 0..<12 {
            if await AIModePage.call(webView, "menuOpen()") == "open" { menuOpen = true; break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard menuOpen else { return .menuNotFound }
        switch await AIModePage.call(webView, "pickModel(\(AIModePage.jsString(name)))") {
        case "picked", "already": return nil
        case "locked": return .modelLocked
        case "no-menu": return .menuNotFound
        default: return .modelNotFound
        }
    }
}

// MARK: - 语音输入(AI 模式页面自己的麦克风)

/// 一次语音提问会话:在 AI 模式落地页上点页面自己的麦克风,Google 识别完会自己提交。
///
/// 状态:`preparing`(开页面 / 找按钮)→ `listening`(WebView 正在用麦克风)→ `submitted(问题)`
/// (页面跳到带 q 的结果页);认不出按钮、麦克风没打开(用户拒绝授权等)→ `failed`;
/// 说完没提交 → 回到 `idle`。会话随 `cancel()` 或面板卸载结束。
///
/// 一般不直接用:结果面板的 `ResultSheetModel.startVoiceInput()` 会处理好「面板里还没有
/// 网页」的情况并把状态发布到 `voiceState`。
@MainActor
public final class ResultVoiceInput {

    /// 语音提问入口总开关：Google 页面麦克风遥控暂不稳定，先隐藏 🎤 按钮与空格快捷键；
    /// 底层 `ResultVoiceInput` / `VoiceCapturePage` 保留，后续接入稳定方案时改回 `true` 即可恢复。
    public nonisolated static let isUIEnabled = false

    public enum Failure: Equatable, Sendable {
        /// AI 模式页面没加载出来(网络、人机验证)。
        case pageNotReady
        /// 页面上找不到麦克风按钮(页面改版)。
        case micButtonNotFound
        /// 点了麦克风但没有开始收音(拒绝了麦克风权限,或页面没有响应)。
        case micUnavailable
        /// 说完了,但页面没认出一句话(太短、太吵或没说话)。
        case nothingHeard

        public var message: String {
            switch self {
            case .pageNotReady:
                return L10n.t("voice.err.page", "AI 模式页面没打开，稍后再试。")
            case .micButtonNotFound:
                return L10n.t("voice.err.button", "没找到 AI 模式页面上的麦克风按钮。")
            case .micUnavailable:
                return L10n.t("voice.err.mic", "麦克风没有打开。请在「系统设置 › 隐私与安全性 › 麦克风」里允许 Ringgo。")
            case .nothingHeard:
                return L10n.t("voice.err.nothing", "没听清，再说一次。")
            }
        }
    }

    public enum State: Equatable, Sendable {
        case idle
        case preparing
        case listening
        case submitted(String)
        case failed(Failure)
    }

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    public var onStateChange: ((State) -> Void)?

    private weak var webView: WKWebView?
    private var task: Task<Void, Never>?
    private var captureObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var startURL: URL?
    private var heardSomething = false
    private var timeout: DispatchWorkItem?

    /// 收音迟迟不开始就判失败(含系统授权弹窗的思考时间)。
    static let micStartTimeout: TimeInterval = 12
    /// 说完(麦克风关了)后等页面提交的时间。
    static let submitGrace: TimeInterval = 4

    /// 看不见的桌面版落地页(`startHidden`);nil = 直接操作传进来的 WebView。
    private var capture: VoiceCapturePage?
    private var listenPoll: Task<Void, Never>?

    private init(webView: WKWebView) {
        self.webView = webView
    }

    /// 在看不见的桌面版 AI 模式页上开始一次语音提问(结果面板用 iPhone UA,那里没有麦克风按钮)。
    /// 识别出的问题以 `.submitted(问题)` 交给调用方,由调用方带上下文去问;面板页面不动。
    @discardableResult
    public static func startHidden(host: NSView, onStateChange: ((State) -> Void)? = nil) -> ResultVoiceInput {
        let page = VoiceCapturePage(host: host)
        let session = ResultVoiceInput(webView: page.webView)
        session.capture = page
        session.onStateChange = onStateChange
        page.onQuery = { [weak session] query in
            guard let session, session.state == .preparing || session.state == .listening else { return }
            session.finish(.submitted(query))
        }
        session.begin(loadIfNeeded: true)
        return session
    }

    /// 在 `webView` 里开始一次语音提问。`loadIfNeeded = false`:调用方已在加载落地页,只等它就绪。
    @discardableResult
    public static func start(in webView: WKWebView, loadIfNeeded: Bool = true,
                             onStateChange: ((State) -> Void)? = nil) -> ResultVoiceInput {
        let session = ResultVoiceInput(webView: webView)
        session.onStateChange = onStateChange
        session.begin(loadIfNeeded: loadIfNeeded)
        return session
    }

    public func cancel() {
        voiceLog.notice("voice cancel (state=\(String(describing: self.state), privacy: .public))")
        task?.cancel()
        task = nil
        timeout?.cancel()
        captureObservation = nil
        urlObservation = nil
        listenPoll?.cancel()
        listenPoll = nil
        capture?.tearDown()
        capture = nil
        if state == .preparing || state == .listening { state = .idle }
    }

    /// 说完了:按页面自己的「发送」(桌面版 AI 模式的语音不会自己提交,要点发送)。
    /// 页面随后提交问题,由 `VoiceCapturePage` 截下;几秒内没有问题 = 没听清。
    public func sendNow() {
        guard state == .listening || state == .preparing, let webView else { cancel(); return }
        Task { @MainActor [weak self] in
            let result = await withCheckedContinuation { continuation in
                webView.evaluateJavaScript(Self.clickSendJS) { value, _ in
                    continuation.resume(returning: (value as? String) ?? "nil")
                }
            }
            voiceLog.notice("voice send → \(result, privacy: .public)")
            guard let self, self.state == .listening || self.state == .preparing else { return }
            guard result == "clicked" else { self.finish(.failed(.nothingHeard)); return }
            self.armTimeout(Self.submitGrace + 2) { [weak self] in
                guard let self, self.state == .listening || self.state == .preparing else { return }
                self.finish(.failed(.nothingHeard))
            }
        }
    }

    /// 页面上可见的「发送」按钮(语音模式下输入框会被替换,所以全页找)。
    static let clickSendJS = #"""
    (function(){
      function vis(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;}
      var re=/^(send|submit|发送|傳送|送出|送信|提交)$/i;
      var b=Array.prototype.slice.call(document.querySelectorAll('button,[role=button]')).filter(function(e){return vis(e)&&re.test((e.getAttribute('aria-label')||'').trim());})[0];
      if(!b){return 'no-send';}
      b.click();
      return 'clicked';
    })()
    """#

    private func begin(loadIfNeeded: Bool) {
        voiceLog.notice("voice begin url=\(self.webView?.url?.absoluteString ?? "nil", privacy: .public) loadIfNeeded=\(loadIfNeeded)")
        state = .preparing
        task = Task { @MainActor [weak self] in
            guard let self, let webView = self.webView else { return }
            let onLanding = AIModePage.isAIModeURL(webView.url) && AIModePage.query(of: webView.url) == nil
            if loadIfNeeded, !onLanding {
                await AIModePage.loadLanding(in: webView)
            }
            let composerReady = await AIModePage.waitForComposer(in: webView, timeout: 10)
            voiceLog.notice("voice composer ready=\(composerReady) url=\(webView.url?.absoluteString ?? "nil", privacy: .public)")
            guard composerReady, !Task.isCancelled else {
                if !Task.isCancelled { self.finish(.failed(.pageNotReady)) }
                return
            }
            self.startURL = webView.url
            self.observe(webView)
            let result = await AIModePage.call(webView, "clickMic()")
            voiceLog.notice("voice clickMic → \(result ?? "nil", privacy: .public) capture=\(webView.microphoneCaptureState.rawValue)")
            guard !Task.isCancelled else { return }
            guard result == "clicked" else {
                self.finish(.failed(.micButtonNotFound))
                return
            }
            if self.capture != nil { self.pollListening(webView) }
            self.armTimeout(self.capture != nil ? Self.micStartTimeout + 8 : Self.micStartTimeout) { [weak self] in
                guard let self, self.state == .preparing else { return }
                self.finish(.failed(.micUnavailable))
            }
        }
    }

    private func observe(_ webView: WKWebView) {
        captureObservation = webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] view, _ in
            let capture = view.microphoneCaptureState
            MainActor.assumeIsolated { self?.captureStateChanged(capture) }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            MainActor.assumeIsolated { self?.urlChanged(url) }
        }
    }

    private func captureStateChanged(_ capture: WKMediaCaptureState) {
        voiceLog.notice("voice capture state=\(capture.rawValue) (0 none,1 active,2 muted) voiceState=\(String(describing: self.state), privacy: .public)")
        switch capture {
        case .active:
            heardSomething = true
            timeout?.cancel()
            if state == .preparing { state = .listening; voiceLog.notice("voice → listening (mic active)") }
        case .none, .muted:
            guard state == .listening else { return }
            // 说完了:等页面提交;等不到就回到空闲(什么都没听到 / 用户点了停止)
            armTimeout(Self.submitGrace) { [weak self] in
                guard let self, self.state == .listening else { return }
                self.finish(.idle)
            }
        @unknown default:
            break
        }
    }

    private func urlChanged(_ url: URL?) {
        guard state == .preparing || state == .listening,
              url != startURL, AIModePage.isAIModeURL(url), let query = AIModePage.query(of: url) else { return }
        finish(.submitted(query))
    }

    private var pollTick = 0
    /// 诊断:页面此刻的样子(网址、输入框字数、可见性、播报区 / 对话框里的文字)。
    static let probeJS = #"""
    (function(){
      function vis(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;}
      var ta=Array.prototype.slice.call(document.querySelectorAll('textarea')).filter(vis)[0];
      var live=Array.prototype.slice.call(document.querySelectorAll('[aria-live],[role=status],[role=dialog],[role=alert]')).filter(vis)
        .map(function(e){return (e.getAttribute('role')||'live')+':'+(e.innerText||'').replace(/\s+/g,' ').slice(0,80);}).filter(function(t){return t.length>6;}).slice(0,4);
      var btns=Array.prototype.slice.call(document.querySelectorAll('button')).filter(vis).map(function(b){return b.getAttribute('aria-label')||'';}).filter(Boolean).slice(0,12);
      return JSON.stringify({u:location.pathname+location.search.slice(0,60),vis:document.visibilityState,ta:ta?ta.value.length:-1,live:live,btns:btns});
    })()
    """#

    /// 网页语音识别不一定反映在 `microphoneCaptureState` 上:输入框里出现识别中的文字也算在听。
    private func pollListening(_ webView: WKWebView) {
        listenPoll = Task { @MainActor [weak self, weak webView] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, let webView, self.state == .preparing || self.state == .listening else { return }
                let text = await withCheckedContinuation { continuation in
                    webView.evaluateJavaScript("(function(){var t=Array.prototype.slice.call(document.querySelectorAll('textarea')).filter(function(e){var r=e.getBoundingClientRect();return r.width>0&&r.height>0;})[0];return t?t.value:'';})()") { result, _ in
                        continuation.resume(returning: (result as? String) ?? "")
                    }
                }
                self.pollTick += 1
                if self.pollTick % 4 == 0 {
                    let probe = await withCheckedContinuation { continuation in
                        webView.evaluateJavaScript(Self.probeJS) { result, _ in
                            continuation.resume(returning: (result as? String) ?? "nil")
                        }
                    }
                    voiceLog.notice("voice probe t=\(self.pollTick / 4)s capture=\(webView.microphoneCaptureState.rawValue) \(probe, privacy: .public)")
                }
                if !text.isEmpty, self.state == .preparing {
                    voiceLog.notice("voice hearing (composer has text)")
                    self.timeout?.cancel()
                    self.heardSomething = true
                    self.state = .listening
                }
            }
        }
    }

    private func armTimeout(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        timeout?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func finish(_ final: State) {
        voiceLog.notice("voice finish → \(String(describing: final), privacy: .public)")
        listenPoll?.cancel()
        listenPoll = nil
        if let page = capture {
            capture = nil
            DispatchQueue.main.async { page.tearDown() }
        }
        timeout?.cancel()
        captureObservation = nil
        urlObservation = nil
        task = nil
        state = final
    }
}

// MARK: - 面板 WebView 句柄

/// 结果面板当前 WebView 的弱引用(ResultWebView 挂上 / 卸下时更新)。
/// 语音输入、模型档位等需要直接操作页面的功能经它拿到 WebView。
@MainActor
public final class ResultWebViewHandle {
    public private(set) weak var webView: WKWebView?
    var onAttach: ((WKWebView) -> Void)?
    var onDetach: (() -> Void)?

    public init() {}

    func attach(_ webView: WKWebView) {
        self.webView = webView
        onAttach?(webView)
    }

    func detach(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        self.webView = nil
        onDetach?()
    }
}
