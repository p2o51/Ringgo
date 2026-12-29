import AppKit
import SwiftUI
import Translation
import WebKit
import XCTest
import C2SCore
@testable import C2SAppKit

/// 划词浮窗的实机验证 + 截图 + 计时(联网、会弹窗、会短暂操作 TextEdit)。
/// 默认跳过;设置环境变量才跑:
///   RINGGO_LOOKUP_LIVE_DIR=/path/to/screenshots swift test --filter LookupLiveHarnessTests
/// 只验证不需要 key 的部分:Apple 本机翻译、Google 免费端点、AI 模式页面。
/// 会问 Google 的场景请单独跑、少跑;出现人机验证就停下,不要绕。
@MainActor
final class LookupLiveHarnessTests: XCTestCase {

    private var outputDir: URL!
    private var defaultsSuite: String!
    private var settings: SelectionTranslateSettings!
    private var controller: SelectionLookupController!
    private var report: [String] = []

    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["RINGGO_LOOKUP_LIVE_DIR"] else {
            throw XCTSkip("实机验证:设置 RINGGO_LOOKUP_LIVE_DIR 才运行")
        }
        outputDir = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        defaultsSuite = "dev.ringgo.tests.live.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        settings = SelectionTranslateSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.defaultTargetLanguage = "zh-Hans"
        settings.languagesToTranslate = ["en", "ja"]
        settings.panelTopLeft = CGPoint(x: 160, y: (NSScreen.main?.visibleFrame.maxY ?? 900) - 40)
        controller = SelectionLookupController(settings: settings)
        controller.panelController.closesOnOutsideClick = false
    }

    override func tearDownWithError() throws {
        controller?.close()
        if let defaultsSuite { UserDefaults().removePersistentDomain(forName: defaultsSuite) }
        if !report.isEmpty, let outputDir {
            let text = report.joined(separator: "\n") + "\n"
            let url = outputDir.appendingPathComponent("timings-\(name.replacingOccurrences(of: " ", with: "_")).txt")
            try? text.write(to: url, atomically: true, encoding: .utf8)
            print(text)
        }
    }

    // MARK: - 场景

    private let english = """
    The committee postponed the vote until next Thursday because several members \
    wanted more time to review the budget proposal.
    """

    func test1_TranslationPlusSearch_GoogleFree() throws {
        try runInApp { try await self.test1_TranslationPlusSearch_GoogleFreeBody() }
    }

    private func test1_TranslationPlusSearch_GoogleFreeBody() async throws {
        settings.engine = .google
        settings.searchCard = .googleSearch // AI 模式匿名高频访问会触发人机验证,截图场景只在 test3 用一次
        let pressed = ContinuousClock.now
        controller.present(selection(english), pressedAt: pressed)
        await waitUntil(15) { self.controller.metrics.translationVisible != nil }
        await waitUntil(15) { self.controller.metrics.searchFirstPaint != nil }
        XCTAssertNotNil(controller.metrics.translationVisible, "Google 免费端点应返回译文")
        record("google-free")
        try await settle(4)
        try capture("1-translation-plus-search.png")

        // 折叠翻译卡
        controller.panelController.toggleCollapse(.translation)
        try await settle(0.6)
        try capture("3a-collapsed-translation-card.png")
        controller.panelController.toggleCollapse(.translation)
        // 折叠搜索卡 → 窗口收缩
        controller.panelController.toggleCollapse(.search)
        try await settle(0.6)
        try capture("3b-collapsed-search-card-window-shrinks.png")
        controller.panelController.toggleCollapse(.search)
        // 双击翻译卡 = 填满
        controller.panelController.toggleFill(.translation)
        try await settle(0.6)
        try capture("3c-translation-card-filled.png")
    }

    func test2_SearchOnly() throws {
        try runInApp { try await self.test2_SearchOnlyBody() }
    }

    private func test2_SearchOnlyBody() async throws {
        settings.searchCard = .googleSearch
        let pressed = ContinuousClock.now
        controller.present(selection("圆周率的前十位是多少"), pressedAt: pressed)
        await waitUntil(15) { self.controller.metrics.searchFirstPaint != nil }
        XCTAssertEqual(controller.decision, .searchOnly(detected: "zh-Hans", reason: .sameAsTarget))
        record("search-only")
        try await settle(2.5)
        try capture("2-search-only.png")
    }

    func test3_OneShotExplainCard() throws {
        try runInApp { try await self.test3_OneShotExplainCardBody() }
    }

    private func test3_OneShotExplainCardBody() async throws {
        settings.engine = .google
        settings.searchCard = .none
        let pressed = ContinuousClock.now
        controller.present(selection(english), pressedAt: pressed)
        controller.selectTool(id: "builtin.text.explain")
        await waitUntil(20) { self.controller.metrics.aiTranslationRevealed != nil }
        record("one-shot-explain")
        try await settle(4)
        try capture("4-one-shot-explain.png")
        if let web = (controller.panelController.cardViews[.translation]?.body as? LookupWebBody)?.webView {
            let isolated = try await web.evaluateJavaScript(
                "document.querySelectorAll('[data-c2s-hide]').length + '/' + (document.querySelector('[data-container-id=\"main-col\"]') ? 'found' : 'missing')") as? String
            report.append("ai-mode isolation: hidden-siblings/answer = \(isolated ?? "nil")")
        }
    }

    func test4_AppleOnDevice() throws {
        try runInApp { try await self.test4_AppleOnDeviceBody() }
    }

    private func test4_AppleOnDeviceBody() async throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("macOS 15+") }
        let status = await LanguageAvailability().status(from: Locale.Language(identifier: "en"),
                                                         to: Locale.Language(identifier: "zh-Hans"))
        report.append("apple en→zh-Hans availability: \(status)")
        settings.engine = .apple
        settings.searchCard = .googleSearch
        let pressed = ContinuousClock.now
        controller.present(selection(english), pressedAt: pressed)
        await waitUntil(15) { self.controller.metrics.translationVisible != nil }
        await waitUntil(15) { self.controller.metrics.searchFirstPaint != nil }
        record("apple")
        try await settle(3)
        try capture("5-apple-on-device-translation.png")
        if status == .installed {
            XCTAssertNotNil(controller.metrics.translationVisible, "模型已装,应出译文")
        }
    }

    /// 端到端:真实 App(TextEdit)里选中文字 → AX 读 → 出浮窗;再验证 ⌘C 兜底与剪贴板还原。
    func test5_RealSelectionInTextEdit() throws {
        try runInApp { try await self.test5_RealSelectionInTextEditBody() }
    }

    private func test5_RealSelectionInTextEditBody() async throws {
        guard SelectionReader.isAccessibilityTrusted else { throw XCTSkip("测试进程没有辅助功能权限") }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty else {
            throw XCTSkip("TextEdit 已在运行(可能是用户的文档),不去动它")
        }
        let doc = outputDir.appendingPathComponent("lookup-sample.txt")
        try english.write(to: doc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: doc) }
        let textEdit = try await openAndSelectAll(doc)
        defer { textEdit?.terminate() }

        // AX 路径
        let reader = SelectionReader()
        var t0 = ContinuousClock.now
        let viaAX = await reader.read(allowCopyFallback: false)
        let axTime = ContinuousClock.now - t0
        XCTAssertEqual(viaAX?.origin, .accessibility)
        XCTAssertEqual(viaAX?.text.trimmingCharacters(in: .whitespacesAndNewlines), english)
        XCTAssertEqual(viaAX?.isEditable, true, "TextEdit 正文可编辑 → 提供「替换」")
        report.append("AX read (TextEdit): \(SelectionLookupController.ms(axTime))")

        // ⌘C 兜底路径 + 剪贴板原样还原(用户剪贴板先备份,测完无论如何写回)
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit" else {
            throw XCTSkip("TextEdit 不在前台了")
        }
        let general = NSPasteboard.general
        let userBackup = PasteboardSnapshot.capture(general)
        defer { userBackup.restore(to: general) }
        let marker = NSPasteboardItem()
        marker.setString("ringgo-clipboard-sentinel", forType: .string)
        marker.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("dev.ringgo.tests.sentinel"))
        general.clearContents()
        general.writeObjects([marker])
        let before = PasteboardSnapshot.capture(general)
        t0 = ContinuousClock.now
        let copied = await reader.readViaCopy()
        let copyTime = ContinuousClock.now - t0
        XCTAssertEqual(copied?.trimmingCharacters(in: .whitespacesAndNewlines), english)
        XCTAssertEqual(PasteboardSnapshot.capture(general), before, "⌘C 兜底后剪贴板逐字节还原")
        report.append("⌘C fallback read (TextEdit): \(SelectionLookupController.ms(copyTime))")

        // 端到端:模拟「按下热键」= 现在,走 AX 读 + 出浮窗 + 译文 + 首帧
        settings.engine = .google
        settings.searchCard = .googleSearch
        let pressed = ContinuousClock.now
        controller.lookUp(pressedAt: pressed) { XCTFail("有选区,不应回退圈选") }
        await waitUntil(15) { self.controller.metrics.translationVisible != nil }
        await waitUntil(15) { self.controller.metrics.searchFirstPaint != nil }
        record("e2e TextEdit + google-free")
        XCTAssertNotNil(controller.metrics.selectionRead)
        try await settle(3)
        try capture("6-e2e-from-textedit.png")
    }

    /// 设置页内容截图(Form 宿主 + 环境对象,与 TEMP 设置钩子 / 正式 Tab 的托管方式一致)。
    func test6_SettingsPane() throws {
        try runInApp { try await self.test6_SettingsPaneBody() }
    }

    private func test6_SettingsPaneBody() async throws {
        let appSettings = SettingsStore()
        let coordinator = AppCoordinator(settings: appSettings)
        let view = Form { SelectionTranslateSettingsContent() }
            .formStyle(.grouped)
            .environmentObject(appSettings)
            .environmentObject(coordinator)
            .frame(width: 560, height: 980)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 100, width: 560, height: 980),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        try await settle(1.0)
        let url = outputDir.appendingPathComponent("7-settings-pane.png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        window.orderOut(nil)
    }

    // MARK: Google AI 模式翻译

    private static let word = "lighthouse"
    private static let sentence = "The baker closed the shop early because the oven had stopped working."
    private static let paragraph = """
    Every morning the ferry leaves the small harbour at seven. Most of the passengers are students, and a few carry \
    baskets of vegetables for the market on the other side.

    Last winter the engine broke down twice, so the council bought a second boat. It is slower, but it has a warm \
    cabin and enough space for bicycles. People complained about the colour at first; now nobody seems to mind.
    """

    /// 词 / 句 / 段各 3 次:按下 → 首字、按下 → 完整译文(不含读选区),与 Apple 本机翻译对照。9 次提问。
    func test7_AIModeTimings() throws {
        try runInApp {
            WarmWebViewPool.shared.warmUp() // 与 App 启动时一样
            try await self.settle(2)
            let samples = [("word", Self.word), ("sentence", Self.sentence), ("paragraph", Self.paragraph)]
            for engine in [TranslationEngineKind.apple, .googleAIMode] {
                self.settings.engine = engine
                for (label, text) in samples {
                    for round in 1...3 {
                        self.controller.present(self.selection(text))
                        await self.waitUntil(30) { self.controller.metrics.translationVisible != nil || self.failureMessage != nil }
                        if let failure = self.failureMessage {
                            self.report.append("[\(engine.rawValue) \(label) #\(round)] FAILED: \(failure)")
                            if engine == .apple { break } // 没装语言包就没有对照,不替用户下载
                            XCTFail(failure)
                            return // 人机验证等:停,不再问
                        }
                        let m = self.controller.metrics
                        self.report.append("[\(engine.rawValue) \(label) #\(round)] first \(SelectionLookupController.ms(m.firstText!)) · complete \(SelectionLookupController.ms(m.translationVisible!))")
                        if round == 3 {
                            self.report.append(self.resultBody?.text ?? "—")
                            if engine == .googleAIMode {
                                try await self.settle(0.4)
                                try await self.captureLightAndDark("ai-\(label)")
                            }
                        }
                        try await self.settle(engine == .googleAIMode ? 5 : 0.3)
                    }
                }
            }
        }
    }

    /// 单次提问:`RINGGO_LOOKUP_TEXT` 指定文件里的文字(自编的中性文字),`RINGGO_LOOKUP_MODEL` 可指定档位。
    func test8_AIModeSingle() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RINGGO_LOOKUP_TEXT"] else { throw XCTSkip("设置 RINGGO_LOOKUP_TEXT 才运行") }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        try runInApp {
            WarmWebViewPool.shared.warmUp()
            try await self.settle(2)
            self.settings.engine = .googleAIMode
            self.settings.defaultTargetLanguage = env["RINGGO_LOOKUP_TARGET"] ?? "zh-Hans"
            self.settings.languagesToTranslate = ["en", "ja", "zh-Hans"].filter { $0 != self.settings.defaultTargetLanguage }
            if let model = env["RINGGO_LOOKUP_MODEL"].flatMap(AIModeModel.init(rawValue:)) {
                let suite = UserDefaults(suiteName: self.defaultsSuite)!
                let tools = ToolsStore(defaults: suite)
                tools.setModel(model, for: ToolDefinition.builtInTextTranslateID)
                self.controller.toolsStore = tools
            }
            self.controller.present(self.selection(text))
            await self.waitUntil(75) { self.controller.metrics.translationVisible != nil || self.failureMessage != nil }
            let m = self.controller.metrics
            func f(_ d: Duration?) -> String { d.map(SelectionLookupController.ms) ?? "—" }
            self.report.append("[ai-mode single, \(text.count) chars] first \(f(m.firstText)) · complete \(f(m.translationVisible)) · \(self.failureMessage ?? "ok")")
            self.report.append(self.resultBody?.text ?? "—")
            try await self.settle(0.4)
            try await self.captureLightAndDark(env["RINGGO_LOOKUP_NAME"] ?? "ai-single")
        }
    }

    private var resultBody: LookupTextBody? {
        controller.panelController.cardViews[.translation]?.body as? LookupTextBody
    }

    private var failureMessage: String? {
        if case .message(let message, _) = resultBody?.state { return message }
        return nil
    }

    private func captureLightAndDark(_ name: String) async throws {
        defer { NSApp.appearance = nil }
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            try await settle(0.4)
            try capture("\(name)-\(suffix).png")
        }
    }

    // MARK: - 工具

    /// 只清测试进程(xctest)自己的 WebKit 存储里 google 相关记录(与 Ringgo.app 的存储互不相干):
    /// 匿名会话被打上「异常流量」标记后,后续请求会一直落到人机验证页。
    private static var clearedGoogleData = false
    private func clearTestProcessGoogleData() async {
        guard !Self.clearedGoogleData else { return }
        Self.clearedGoogleData = true
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let google = records.filter { $0.displayName.contains("google") }
        await store.removeData(ofTypes: types, for: google)
    }

    /// WKWebView 的渲染更新(requestAnimationFrame / 首帧)靠真正的 NSApp 事件循环驱动;
    /// XCTest 默认不跑 NSApp.run(),网页会一直空白 → 场景放进 NSApp.run() 里执行。
    private func runInApp(_ scenario: @escaping @MainActor () async throws -> Void) throws {
        var failure: Error?
        Task { @MainActor in
            await self.clearTestProcessGoogleData()
            do { try await scenario() } catch { failure = error }
            NSApp.stop(nil)
            NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                               timestamp: 0, windowNumber: 0, context: nil,
                                               subtype: 0, data1: 0, data2: 0)!, atStart: true)
        }
        NSApp.run()
        if let failure { throw failure }
    }

    private func selection(_ text: String) -> SelectedText {
        SelectedText(text: text, origin: .accessibility, element: nil, canSetSelectedText: false,
                     isEditable: true, app: nil)
    }

    private func record(_ label: String) {
        let m = controller.metrics
        func f(_ d: Duration?) -> String { d.map(SelectionLookupController.ms) ?? "—" }
        report.append("[\(label)] selection read \(f(m.selectionRead)) · panel shown \(f(m.panelShown)) · "
                      + "first text \(f(m.firstText)) · translation visible \(f(m.translationVisible)) · AI translation revealed \(f(m.aiTranslationRevealed)) · "
                      + "search first paint \(f(m.searchFirstPaint)) · engine \(f(m.engineDuration))")
    }

    private func waitUntil(_ seconds: Double, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func capture(_ file: String) throws {
        let panel = controller.panelController.panel
        let url = outputDir.appendingPathComponent(file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(panel.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "screencapture \(file)")
    }

    private func openAndSelectAll(_ doc: URL) async throws -> NSRunningApplication? {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let textEditURL = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let app = try await NSWorkspace.shared.open([doc], withApplicationAt: textEditURL, configuration: config)
        try await settle(1.5)
        app.activate()
        try await settle(0.4)
        // 只在 TextEdit 真的在前台时才发按键,绝不把 ⌘A/⌘C 发给用户的其他 App
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.TextEdit" else {
            app.terminate()
            throw XCTSkip("TextEdit 没能成为前台 App")
        }
        // ⌘A 全选(直接发给 TextEdit)
        SelectionReader.postKeyStroke(keyCode: 0, flags: .maskCommand) // kVK_ANSI_A
        try await settle(0.4)
        return app
    }
}
