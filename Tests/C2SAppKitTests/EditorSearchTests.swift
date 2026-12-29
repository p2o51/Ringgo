import AppKit
import WebKit
import XCTest
@testable import C2SAppKit
@testable import C2SCore

/// 截图编辑器的搜索:操作条放得下什么、一次 Lens 会话用几回、结果面板里是什么。网页是编的,不连 Google。
@MainActor
final class EditorSearchTests: XCTestCase {

    // MARK: 操作条

    func testBarKeepsTheTwoMainToolsAndFillsUpWhenThereIsRoom() {
        let titles = ["识图", "翻译", "可视化", "改图", "读菜单", "找错别字"]
        func fit(_ window: CGFloat, zoom: CGFloat = 103, export: CGFloat = 164, pinned: Int = 5) -> EditorSearchBar.Fit {
            EditorSearchBar.fit(titles: titles, pinned: pinned,
                                width: EditorFloatingLayout.barWidth(in: window, zoom: zoom, export: export), windowWidth: window)
        }
        XCTAssertEqual(fit(760), .init(visible: 2, showsTitles: true), "最窄的窗口也写得下两个词")
        XCTAssertEqual(fit(876), .init(visible: 2, showsTitles: true))
        XCTAssertEqual(fit(1276), .init(visible: 5, showsTitles: true), "宽窗口露出置顶的,未置顶的留在 ⋯")
        XCTAssertEqual(fit(1276, pinned: 4).visible, 4)
        let long = EditorSearchBar.fit(titles: ["Visual search with Lens", "Translate the picture"], pinned: 2, width: 380, windowWidth: 760)
        XCTAssertFalse(long.showsTitles, "字太长时只留图标,输入框不能没有")
    }

    func testBarNeverCoversItsNeighbours() {
        for export in [CGFloat(164), 190] {
            var last: CGFloat = 0
            for width in stride(from: CGFloat(760), through: 2600, by: 10) {
                let bar = EditorFloatingLayout.barWidth(in: width, zoom: 108, export: export)
                let left = EditorFloatingLayout.barX(in: width, bar: bar, zoom: 108, export: export)
                XCTAssertGreaterThanOrEqual(left, EditorFloatingLayout.margin + 108, "宽 \(width)")
                XCTAssertLessThanOrEqual(left + bar, width - EditorFloatingLayout.margin - export, "宽 \(width)")
                XCTAssertGreaterThanOrEqual(bar, last)
                last = bar
            }
        }
    }

    /// 最窄的窗口里,三种语言的提示都写得下(界面文字取自 l10n.json)。
    func testPlaceholdersFitInTheNarrowestWindow() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/l10n/l10n.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let table = (json["strings"] as? [String: Any]) ?? json
        func text(_ key: String, _ language: String) throws -> String {
            try XCTUnwrap((table[key] as? [String: String])?[language], key)
        }
        func width(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width)
        }
        for language in ["zh-Hans", "en", "ja"] {
            let export = try width(text("editor.drag_me", language), 11.5, .medium) + 141.5
            let bar = EditorFloatingLayout.barWidth(in: 760, zoom: 108, export: export)
            let titles = try [text("editor.bar.visual_search", language), text("common.translate", language)]
            XCTAssertTrue(EditorSearchBar.fit(titles: titles, pinned: 4, width: bar, windowWidth: 760).showsTitles, language)
            let room = bar - 61 - titles.reduce(0) { $0 + EditorSearchBar.itemWidth($1) } - 12
            for key in ["placeholder", "follow_up_placeholder", "edit_placeholder"] {
                let need = try width(text("editor.bar." + key, language), 14)
                XCTAssertGreaterThanOrEqual(room, need, "\(language) \(key)")
            }
        }
    }

    // MARK: 回答的排版

    func testAnswerTextKeepsHeadingsAndCopiesPlain() {
        let text = EditorAnswerText(marked: "\u{E001}台灯\u{E003}\n\n价格 \u{E002}189\u{E003} 欧元\n• 高 42")
        XCTAssertEqual(text.plain, "台灯\n\n价格 189 欧元\n• 高 42")
        let shown = text.attributed(question: nil, note: nil)
        XCTAssertEqual(shown.string, "台灯\n价格 189 欧元\n• 高 42", "空行变成段距")
        func font(_ s: String) -> NSFont? {
            shown.attribute(.font, at: (shown.string as NSString).range(of: s).location, effectiveRange: nil) as? NSFont
        }
        XCTAssertEqual(font("台灯")?.pointSize, 18)
        XCTAssertEqual(font("189")?.pointSize, 15)
        XCTAssertNotEqual(font("189")?.fontName, font("欧元")?.fontName)
        XCTAssertEqual(text.attributed(question: "多少钱?", note: "没写完").string, "多少钱?\n台灯\n价格 189 欧元\n• 高 42\n没写完")
    }

    func testPictureAnswerLosesOnlyTheChatAroundIt() {
        XCTAssertEqual(AIModeTranslationText.cleanPictureAnswer("\n\n\u{E001}台灯\u{E003}\n\n\n\n189 欧元\n\nAI 可能会出错，请注意核查 AI 回答\n"),
                       "\u{E001}台灯\u{E003}\n\n189 欧元")
        let titled = "\u{E001}图片文字翻译\u{E003}\n\nNona 台灯"
        XCTAssertEqual(AIModeTranslationText.cleanPictureAnswer(titled, isTranslation: true), "Nona 台灯")
        XCTAssertEqual(AIModeTranslationText.cleanPictureAnswer(titled), titled, "提问的回答里那可能就是内容")
        XCTAssertEqual(AIModeTranslationText.cleanPictureAnswer("放得下。"), "放得下。", "只有一行时不能删光")
    }

    func testOffersAtTheEndAreDropped() {
        func clean(_ s: String, _ done: Bool = true) -> String { AIModeTranslationText.cleanPictureAnswer(s, isComplete: done) }
        let answer = "高 42 厘米。\n\n• 直径 34 厘米\n• 电线 1.8 米"
        XCTAssertEqual(clean(answer + "\n\n如果你想了解这盏灯的更多信息，我可以帮你：\n\n• 翻译规格\n• 估算电压\n\n请告诉我你需要哪方面的协助。"), answer)
        XCTAssertEqual(clean(answer + "\n\n如果您想评估这盏灯，我可以为您提供以下帮助：\n\n• 换算价格"), answer)
        XCTAssertEqual(clean(answer), answer, "回答自己的列表不动")
        let list = "放得下,步骤:\n\n• 量一下\n• 摆上去"
        XCTAssertEqual(clean(list), list)
        XCTAssertEqual(clean(answer + "\n\n如果你想", false), answer, "没写完的先不给")
        let advice = answer + "\n\n如果你把灯放在卧室，换暖光灯泡。"
        XCTAssertEqual(clean(advice, false), answer)
        XCTAssertEqual(clean(advice), advice, "写完了,不是客套话 → 留下")
        XCTAssertEqual(clean("如果你想"), "如果你想")
    }

    func testLensLandingKeepsTheSession() {
        let url = URL(string: "https://www.google.com/search?vsrid=A1&udm=50&q=hello&lns_mode=mu")!
        let landing = AIModePage.lensLandingURL(for: url)
        XCTAssertEqual(EditorSearchSession.vsrid(of: landing), "A1")
        XCTAssertNil(AIModePage.query(of: landing))
        XCTAssertNil(AIModePage.lensLandingURL(for: URL(string: "https://www.google.com/search?udm=50&q=hello")!))
    }

    // MARK: 会话

    private final class Rig {
        var window: NSWindow!
        var model: EditorModel!
        var search: EditorSearchSession!
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 600))
        var loads: [String] = []
        var closed = 0
        /// 结果页的内容;nil = 什么都不返回。
        var answer: String? = EditorSearchTests.answer
        var delay: UInt64 = 0
    }

    private nonisolated static let answer = """
    <!doctype html><body><div data-container-id="main-col"><div data-sfc-cp=""><h2>台灯</h2><p><b>价格: </b>189</p></div>
    <div data-xid="Gd7Hsc">AI 可能会出错</div></div></body>
    """
    private var rig: Rig!

    override func setUp() async throws {
        _ = NSApplication.shared
        let rig = Rig()
        self.rig = rig
        rig.window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        rig.window.isReleasedWhenClosed = false
        let context = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        rig.model = EditorModel(source: context.makeImage()!, pointSize: CGSize(width: 20, height: 15), displayName: "t")
        rig.search = EditorSearchSession(model: rig.model)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        rig.window.contentView = content
        content.addSubview(rig.holder)
        rig.search.attach(host: content, pageHolder: rig.holder)
        rig.search.onClose = { [weak rig] in rig?.closed += 1 }
        rig.search.loadOverride = { [weak rig] web, load in
            guard let rig else { return }
            switch load {
            case .upload:
                rig.loads.append("upload")
                let id = rig.loads.count, form = "/form\(rig.search.uploadCount)-\(UUID().uuidString)"
                web.loadHTMLString("<p>", baseURL: URL(string: "https://www.google.com" + form)!)
                Task { @MainActor in
                    for _ in 0..<500 where web.url?.path != form || web.isLoading { try? await Task.sleep(nanoseconds: 10_000_000) }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    web.loadHTMLString("<p>matches</p>", baseURL: URL(string: "https://www.google.com/search?vsrid=S\(id)&udm=26")!)
                }
            case .url(let url):
                rig.loads.append("page")
                web.loadHTMLString("<p>matches</p>", baseURL: url)
            case .prompt(let url, let model):
                rig.loads.append("ask " + model.rawValue)
                guard let answer = rig.answer else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: rig.delay)
                    web.loadHTMLString(answer, baseURL: url)
                }
            }
        }
    }

    override func tearDown() async throws {
        rig.search.tearDown()
        rig.window.close()
        rig = nil
    }

    private func wait(_ what: String, _ seconds: Double = 8, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return XCTFail("没等到:\(what) face=\(rig.search.face) loads=\(rig.loads)") }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func finish(_ action: EditorSearchSession.Action) async {
        rig.search.perform(action)
        await wait("结果") { !self.rig.search.isBusy }
    }

    private var translate: EditorSearchSession.Action {
        .tool(ToolDefinition(id: ToolDefinition.builtInImageTranslateID, name: "翻译", target: .image, promptTemplate: "翻译"))
    }

    func testNothingIsUploadedBeforeAToolIsPressed() async {
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.loads, [])
        XCTAssertNil(rig.search.webView)
        rig.search.pressEdit()
        XCTAssertEqual(rig.loads, [], "改图先写要求,也还没上传")
    }

    func testOneUploadServesSeveralToolsUntilThePictureChanges() async {
        await finish(translate)
        XCTAssertEqual(rig.search.answerText, "台灯\n\n价格: 189")
        XCTAssertTrue(rig.search.isOpen)
        await finish(.ask("放得下吗?"))
        await finish(.visualSearch)
        XCTAssertEqual(rig.search.face, .page)
        XCTAssertEqual(rig.loads, ["upload", "ask default", "ask default", "page"])

        rig.model.addObject(AnnotationObject(shape: .line(from: .zero, to: CGPoint(x: 9, y: 9)), color: .presetRed, lineWidth: 2))
        await finish(translate)
        XCTAssertEqual(rig.search.uploadCount, 2, "画了一笔 → 重新上传")
        rig.search.retry()
        await wait("重试") { !self.rig.search.isBusy }
        XCTAssertEqual(rig.search.uploadCount, 3, "重试一定重新上传")
    }

    func testPressingAgainClosesAndThenShowsTheSameResultAtOnce() async {
        await finish(translate)
        rig.search.press(translate)
        XCTAssertFalse(rig.search.isOpen)
        XCTAssertNil(rig.search.currentID)
        XCTAssertEqual(rig.closed, 1)
        rig.search.press(translate)
        XCTAssertTrue(rig.search.isOpen)
        XCTAssertFalse(rig.search.isBusy)
        XCTAssertEqual(rig.loads, ["upload", "ask default"])
    }

    func testTheToolsModelIsUsed() async {
        await finish(.tool(ToolDefinition(id: "c", name: "c", target: .image, promptTemplate: "c", model: .carbon)))
        XCTAssertEqual(rig.loads.last, "ask " + AIModeModel.carbon.rawValue)
    }

    func testSlowAnswerOpensTheSheetAndCancelClosesIt() async {
        rig.answer = nil
        rig.search.timing.reveal = 0.4
        rig.search.perform(translate)
        XCTAssertFalse(rig.search.isOpen, "先不开面板")
        await wait("面板") { self.rig.search.isOpen }
        XCTAssertEqual(rig.search.face, .waiting)
        XCTAssertTrue(rig.search.isBusy)
        XCTAssertTrue(rig.search.escape())
        XCTAssertFalse(rig.search.isOpen)
        XCTAssertFalse(rig.search.isBusy)
        XCTAssertFalse(rig.search.escape(), "没有可收的了")
    }

    func testCancellingANewQuestionGoesBackToTheOldAnswer() async {
        await finish(translate)
        rig.answer = nil
        rig.search.perform(.ask("放得下吗?"))
        XCTAssertTrue(rig.search.isStale)
        rig.search.cancel()
        XCTAssertFalse(rig.search.isStale)
        XCTAssertEqual(rig.search.currentID, ToolDefinition.builtInImageTranslateID)
        XCTAssertEqual(rig.search.answerText, "台灯\n\n价格: 189")
    }

    func testUnreadableAnswerFallsBackToThePage() async {
        rig.answer = "<body><p>完全不一样的页面</p></body>"
        rig.search.timing.unreadable = 0.5
        await finish(translate)
        XCTAssertEqual(rig.search.face, .page)
        XCTAssertTrue(rig.search.webView?.superview === rig.holder)
    }

    /// Google 把句子里的名称放在 display:contents 的 div 里。
    func testANameInsideASentenceStaysInTheLine() async {
        rig.answer = """
        <!doctype html><body><div data-container-id="main-col"><div style="display:contents"><div data-sfc-cp=""><span>这盏名为 </span>\
        <div style="display:contents"><span>Lampada Nona</span></div> 的台灯高 <strong>42 厘米</strong>。</div></div>
        <div data-xid="Gd7Hsc">AI 可能会出错</div></div></body>
        """
        await finish(.ask("多高?"))
        XCTAssertEqual(rig.search.answerText, "这盏名为 Lampada Nona 的台灯高 42 厘米。")
    }

    func testAPictureInTheAnswerShowsThePage() async {
        rig.answer = """
        <!doctype html><body><div data-container-id="main-col"><p>好了</p><canvas width="300" height="200"></canvas></div></body>
        """
        await finish(.tool(ToolDefinition(id: "c", name: "c", target: .image, promptTemplate: "c")))
        XCTAssertEqual(rig.search.face, .page)
    }

    func testHumanCheckIsExplainedAndThePageCanBeShown() async {
        rig.search.loadOverride = { web, _ in
            web.loadHTMLString("<p>unusual traffic</p>", baseURL: URL(string: "https://www.google.com/sorry/index?continue=x")!)
        }
        await finish(translate)
        guard case .error(_, let recoveries) = rig.search.face else { return XCTFail("\(rig.search.face)") }
        XCTAssertEqual(recoveries, [.showPage, .retry])
        rig.search.recover(.showPage)
        XCTAssertEqual(rig.search.face, .page)
        XCTAssertTrue(rig.search.webView?.superview === rig.holder)
    }

    func testClosingTheWindowReturnsThePage() async {
        await finish(translate)
        rig.search.tearDown()
        XCTAssertNil(rig.search.webView)
        XCTAssertFalse(rig.window.contentView!.subviews.contains { $0 is HiddenWebContainer })
    }
}
