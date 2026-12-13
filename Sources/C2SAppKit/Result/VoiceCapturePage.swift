import AppKit
import WebKit

/// 语音提问用的「看不见的桌面版 AI 模式页」(2026-12-13 51 反馈语音不能用后改)。
///
/// 实测:Google 只在**桌面版** AI 模式页面上渲染麦克风按钮(`aria-label="麦克风"`,`data-xid="h4gG8"`);
/// 结果面板为了手机版布局用的是 iPhone Safari UA,那个页面上根本没有麦克风,所以原来点不到。
/// 桌面版的麦克风走的是 WebKit 语音识别(`webkitSpeechRecognition`,系统「语音识别」+「麦克风」授权),
/// 不需要我们接任何语音服务。
///
/// 做法:在当前可见窗口里放一个透明、不接收鼠标的桌面 UA WebView,加载 AI 模式落地页并点它的麦克风;
/// 页面识别完要提交问题时(带 `q=` 的导航)截下问题、取消导航,交给调用方像打字提问一样去问
/// (带上当前圈选的图 / 字)。结果面板本身的页面完全不动。
@MainActor
final class VoiceCapturePage: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    let webView: WKWebView
    /// 页面要提交识别出的问题时回调(只回调一次)。
    var onQuery: ((String) -> Void)?
    private var delivered = false
    private var urlObservation: NSKeyValueObservation?

    /// `host`:一个当前可见窗口里的视图。WebView 透明地叠在它最底层;页面必须在可见窗口里,
    /// 否则 WebKit 把页面当成隐藏状态,语音识别不会开始。
    init(host: NSView) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default() // 与结果面板同一份登录态
        webView = PassThroughWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        super.init()
        webView.customUserAgent = Self.desktopUserAgent
        webView.alphaValue = 0
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setAccessibilityElement(false)
        host.addSubview(webView, positioned: .below, relativeTo: nil)
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            MainActor.assumeIsolated { self?.check(url) }
        }
    }

    func tearDown() {
        urlObservation = nil
        onQuery = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    private func check(_ url: URL?) {
        guard !delivered, AIModePage.isAIModeURL(url),
              let query = AIModePage.query(of: url)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else { return }
        delivered = true
        voiceLog.notice("voice capture got query (\(query.count) chars)")
        webView.stopLoading()
        onQuery?(query)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, AIModePage.isAIModeURL(url),
           let query = AIModePage.query(of: url), !query.isEmpty {
            // 识别完页面要去问了:截下问题,这次提问不在这里发生
            decisionHandler(.cancel)
            check(url)
            return
        }
        decisionHandler(.allow)
    }

    // MARK: WKUIDelegate

    /// 麦克风:只给 google.com 的 AI 模式页面。
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let decision = AIModePage.mediaCaptureDecision(originProtocol: origin.protocol,
                                                       originHost: origin.host,
                                                       pageURL: webView.url,
                                                       wantsCamera: type != .microphone)
        voiceLog.notice("voice capture media request \(origin.host, privacy: .public) → \(decision == .grant ? "grant" : "deny", privacy: .public)")
        decisionHandler(decision)
    }

    /// 网页语音识别的授权(WebKit 的 WKUIDelegatePrivate 回调;不实现时 WebKit 默认拒绝)。
    /// 只放行 https 的 google.com;系统级「语音识别」「麦克风」授权仍由 macOS 首次使用时询问。
    @objc(_webView:requestSpeechRecognitionPermissionForOrigin:decisionHandler:)
    func webViewRequestSpeechRecognitionPermission(_ webView: WKWebView, for origin: WKSecurityOrigin,
                                                   decisionHandler: @escaping (Bool) -> Void) {
        let allow = origin.protocol.lowercased() == "https" && AIModePage.isGoogleHost(origin.host)
        voiceLog.notice("voice capture speech-recognition request \(origin.host, privacy: .public) → \(allow ? "grant" : "deny", privacy: .public)")
        decisionHandler(allow)
    }
}

/// 不接收鼠标、不抢焦点的 WebView(透明地垫在可见窗口最底层)。
private final class PassThroughWebView: WKWebView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}
