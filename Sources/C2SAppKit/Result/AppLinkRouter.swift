import AppKit
import WebKit

/// 网页「打开应用」的桌面落地(2026-10-08):面板伪装 iPhone UA,站点的「打开 App」
/// 要么直跳自定义 scheme(spotify://…、mailto: 等),要么经 Branch 等跳板判定「未安装」后
/// 落到 iOS App Store(实测 Spotify:?go=1 → spotify.app.link → apps.apple.com/app/id…)。
/// WKWebView 对两者都静默失败 → 按钮「点不了」。
///
/// 对策:自定义 scheme 交系统打开;落向 App Store 时改用当前页 App Links 元数据
/// (`al:ios:url` 等,实测跳转期间原页面仍是已提交文档)里本机有 App 能接的那条。
/// 只认用户刚交互过的导航,挡住页面加载即自动唤起 App 的骚扰。
final class AppLinkRouter {
    /// WebView 自己能处理的 scheme;其余一律不交给 WebKit(它只会静默失败)。
    static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript"]

    /// 当前主框架页面声明的 App 深链(didFinish 时读取,didCommit 清空)。
    private var pageAppLink: URL?

    /// 读 App Links / Smart App Banner 元数据;返回首个候选(空串 = 无)。
    static let metadataScript = #"""
    (function () {
      var keys = ['al:ios:url', 'al:iphone:url', 'al:ipad:url', 'al:android:url'];
      for (var i = 0; i < keys.length; i++) {
        // 规范写 property,Spotify 等实际用 name → 两者都认
        var meta = document.querySelector('meta[property="' + keys[i] + '"], meta[name="' + keys[i] + '"]');
        if (meta && meta.content) { return meta.content; }
      }
      var banner = document.querySelector('meta[name="apple-itunes-app"]');
      var match = banner && /app-argument=([^,]+)/.exec(banner.content || '');
      return match ? match[1].trim() : '';
    })();
    """#

    func pageDidCommit() { pageAppLink = nil }

    func pageDidFinish(_ webView: WKWebView) {
        webView.evaluateJavaScript(Self.metadataScript) { [weak self] result, _ in
            guard let string = result as? String, let url = URL(string: string),
                  let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme)
            else { return }
            self?.pageAppLink = url
        }
    }

    /// 返回 true = 已接管,调用方应 `.cancel`。`onOpened`:确实拉起了外部 App(退出覆盖层)。
    func intercept(_ action: WKNavigationAction, in webView: WKWebView, onOpened: () -> Void) -> Bool {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return false }
        let userInitiated = action.navigationType == .linkActivated
            || (webView as? ContextMenuWebView)?.hadRecentUserInteraction == true

        if Self.isAppStore(url) {
            if userInitiated, let appLink = pageAppLink, Self.openIfHandled(appLink) {
                onOpened()
                return true
            }
            // 无可用深链:网页版 App Store 照常加载;itms-apps 不擅自拉起 Mac App Store(iOS App 在那儿多半没有)
            return !Self.webSchemes.contains(scheme)
        }

        guard !Self.webSchemes.contains(scheme) else { return false }
        if userInitiated, Self.openIfHandled(url) { onOpened() }
        return true
    }

    static func isAppStore(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if ["itms-apps", "itms-appss", "macappstore"].contains(scheme) { return true }
        guard scheme.hasPrefix("http"), let host = url.host?.lowercased() else { return false }
        return (host == "apps.apple.com" || host == "itunes.apple.com") && url.path.contains("/app/")
    }

    /// 本机有 App 认领该 scheme 才打开(否则 NSWorkspace 会弹「找不到应用程序」)。
    private static func openIfHandled(_ url: URL) -> Bool {
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else { return false }
        return NSWorkspace.shared.open(url)
    }
}
