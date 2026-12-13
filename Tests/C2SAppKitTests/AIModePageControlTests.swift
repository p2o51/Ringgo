import AppKit
import WebKit
import XCTest
import C2SCore
@testable import C2SAppKit

/// AI 模式页面遥控(语音 + 模型档位)的接线测试。
/// 页面用本地 HTML 仿出 2026-12 实测的 Google AI 模式输入框结构(不联网)。
@MainActor
final class AIModePageControlTests: XCTestCase {

    // MARK: - 纯逻辑

    func testAIModeURLDetection() {
        XCTAssertTrue(AIModePage.isAIModeURL(URL(string: "https://www.google.com/search?udm=50&q=hi")))
        XCTAssertTrue(AIModePage.isAIModeURL(AIModePage.landingURL(darkMode: false)))
        XCTAssertFalse(AIModePage.isAIModeURL(URL(string: "https://www.google.com/search?q=hi")))
        XCTAssertFalse(AIModePage.isAIModeURL(URL(string: "https://evil.example/search?udm=50")))
        XCTAssertFalse(AIModePage.isAIModeURL(URL(string: "https://www.google.com/maps?udm=50")))
        XCTAssertEqual(AIModePage.query(of: URL(string: "https://www.google.com/search?udm=50&q=%20hi%20")), "hi")
        XCTAssertNil(AIModePage.query(of: AIModePage.landingURL(darkMode: true)))
        XCTAssertTrue(AIModePage.isLensSession(URL(string: "https://www.google.com/search?vsrid=abc&udm=50")))
    }

    func testMicrophoneOnlyForGoogleAIMode() {
        let aiMode = URL(string: "https://www.google.com/search?udm=50")
        XCTAssertEqual(AIModePage.mediaCaptureDecision(originProtocol: "https", originHost: "www.google.com",
                                                       pageURL: aiMode, wantsCamera: false), .grant)
        // 摄像头、非 AI 模式页、别的站点、http 一律拒绝
        XCTAssertEqual(AIModePage.mediaCaptureDecision(originProtocol: "https", originHost: "www.google.com",
                                                       pageURL: aiMode, wantsCamera: true), .deny)
        XCTAssertEqual(AIModePage.mediaCaptureDecision(originProtocol: "https", originHost: "www.google.com",
                                                       pageURL: URL(string: "https://www.google.com/search?q=x"),
                                                       wantsCamera: false), .deny)
        XCTAssertEqual(AIModePage.mediaCaptureDecision(originProtocol: "https", originHost: "evil.example",
                                                       pageURL: aiMode, wantsCamera: false), .deny)
        XCTAssertEqual(AIModePage.mediaCaptureDecision(originProtocol: "http", originHost: "www.google.com",
                                                       pageURL: aiMode, wantsCamera: false), .deny)
    }

    func testModelRequestIsOneShotAndURLBound() {
        let model = ResultSheetModel()
        let url = URL(string: "https://www.google.com/search?udm=50&q=a")!
        model.requestAIModeModel(.neon, for: url)
        XCTAssertNil(model.takeAIModeModel(for: URL(string: "https://www.google.com/search?udm=50&q=b")!))
        XCTAssertEqual(model.takeAIModeModel(for: url), .neon)
        XCTAssertNil(model.takeAIModeModel(for: url), "档位请求只用一次")
        model.requestAIModeModel(.hydrogen, for: url)
        XCTAssertNil(model.takeAIModeModel(for: url), "Hydrogen = 什么都不做")
    }

    func testOutcomeNotes() {
        XCTAssertNil(AIModeModelPicker.Outcome.notNeeded.note)
        XCTAssertNil(AIModeModelPicker.Outcome.applied(.carbon).note)
        XCTAssertNotNil(AIModeModelPicker.Outcome.fellBack(.modelLocked).note)
        XCTAssertNotNil(AIModeModelPicker.Outcome.fellBack(.menuNotFound).note)
        XCTAssertEqual(AIModePage.jsString("a\"b\n"), #""a\"b\n""#)
    }

    // MARK: - 仿真页面

    /// 仿 AI 模式落地页:输入框 + 「+」(点开出三档 menuitemradio)+ 麦克风 + 发送。
    private static let fakePage = """
    <!doctype html><html><body>
    <div id="plate"><div><div>
      <textarea placeholder="Ask anything" style="width:200px;height:24px"></textarea>
      <div>
        <button id="plus" aria-label="Add files, tools, and select a model" style="width:40px;height:30px">+</button>
        <button id="mic" aria-label="Microphone" data-xid="h4gG8" style="width:30px;height:30px">m</button>
        <button id="send" aria-label="Send" data-xid="input-plate-send-button" style="width:30px;height:30px">s</button>
      </div>
    </div></div></div>
    <div id="menu" role="menu" data-is-aim-input-menu="true" style="display:none">
      <button role="menuitemradio" aria-checked="true" data-locked="false" data-menu-item-id="1">4 Hydrogen • Everyday help</button>
      <button role="menuitemradio" aria-checked="false" data-locked="false" data-menu-item-id="9">4 Neon • Deeper analysis</button>
      <button role="menuitemradio" aria-checked="false" data-locked="LOCKED" data-menu-item-id="8">4 Carbon • Most complex work</button>
    </div>
    <script>
      var menu = document.getElementById('menu');
      document.getElementById('plus').onclick = function () {
        setTimeout(function () { menu.style.display = menu.style.display === 'none' ? 'block' : 'none'; }, 30);
      };
      menu.querySelectorAll('[role=menuitemradio]').forEach(function (r) {
        r.onclick = function () {
          menu.querySelectorAll('[role=menuitemradio]').forEach(function (x) { x.setAttribute('aria-checked', 'false'); });
          r.setAttribute('aria-checked', 'true');
          window.picked = r.textContent;
          menu.style.display = 'none';
        };
      });
      document.getElementById('mic').onclick = function () {
        window.micClicked = true;
        // 模拟识别完自动提交(同源 pushState,URL 带上 q)
        setTimeout(function () { history.pushState({}, '', '/search?udm=50&q=' + encodeURIComponent('hello world')); }, 200);
      };
      document.getElementById('send').onclick = function () {
        window.sent = document.querySelector('textarea').value;
      };
    </script>
    </body></html>
    """

    private func makeFakePage(carbonLocked: Bool = true) async throws -> (NSWindow, WKWebView) {
        _ = NSApplication.shared
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 500))
        let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        let html = Self.fakePage.replacingOccurrences(of: "LOCKED", with: carbonLocked ? "true" : "false")
        webView.loadHTMLString(html, baseURL: URL(string: "https://www.google.com/search?udm=50&gsc=2")!)
        let deadline = Date().addingTimeInterval(5)
        while webView.isLoading || webView.url == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return (window, webView)
    }

    private func eval(_ webView: WKWebView, _ js: String) async -> Any? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in continuation.resume(returning: result) }
        }
    }

    func testComposerReadyAndModelPick() async throws {
        let (window, webView) = try await makeFakePage()
        defer { window.close() }
        let ready = await AIModePage.waitForComposer(in: webView, timeout: 3)
        XCTAssertTrue(ready)

        let neon = await AIModeModelPicker.apply(.neon, to: webView)
        XCTAssertTrue(neon)
        let picked = await eval(webView, "window.picked") as? String
        XCTAssertEqual(picked, "4 Neon • Deeper analysis")

        let locked = await AIModeModelPicker.apply(.carbon, to: webView)
        XCTAssertFalse(locked, "锁住的档位 = 失败,保持原档位")
        try await Task.sleep(nanoseconds: 150_000_000)
        let menuHidden = await eval(webView, "document.getElementById('menu').style.display") as? String
        XCTAssertEqual(menuHidden, "none", "失败也要把菜单关上")

        let hydrogen = await AIModeModelPicker.apply(.hydrogen, to: webView)
        XCTAssertTrue(hydrogen, "Hydrogen 什么都不做")

        let submitted = await AIModePage.call(webView, "submit(\(AIModePage.jsString("什么是光合作用")))")
        XCTAssertEqual(submitted, "sent")
        let sent = await eval(webView, "window.sent") as? String
        XCTAssertEqual(sent, "什么是光合作用")
    }

    func testVoiceClicksPageMicAndReportsSubmission() async throws {
        let (window, webView) = try await makeFakePage()
        defer { window.close() }
        var states: [ResultVoiceInput.State] = []
        let session = ResultVoiceInput.start(in: webView, loadIfNeeded: false) { states.append($0) }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .submitted = session.state { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let clicked = await eval(webView, "window.micClicked === true") as? Bool
        XCTAssertEqual(clicked, true, "点的是页面自己的麦克风")
        XCTAssertEqual(session.state, .submitted("hello world"))
        XCTAssertEqual(states.first, .preparing)
    }

    func testVoiceReportsMissingMicButton() async throws {
        let (window, webView) = try await makeFakePage()
        defer { window.close() }
        _ = await eval(webView, "document.getElementById('mic').remove(); 1")
        let session = ResultVoiceInput.start(in: webView, loadIfNeeded: false)
        let deadline = Date().addingTimeInterval(4)
        while session.state == .preparing, Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(session.state, .failed(.micButtonNotFound))
        XCTAssertFalse(ResultVoiceInput.Failure.micButtonNotFound.message.isEmpty)
    }
}
