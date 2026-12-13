import AppKit
import SwiftUI
import XCTest
@testable import C2SAppKit

/// 划词结果框 + 截图托盘的「状态画廊」:离线(罐装 HTTP 响应,不联网),逐个状态截图 + 计时。
/// 与 LookupLiveHarnessTests 共用开关,默认跳过:
///   RINGGO_LOOKUP_LIVE_DIR=/path/to/screenshots swift test --filter LookupGalleryHarnessTests
/// 截图文件名带 `RINGGO_GALLERY_TAG` 前缀(如 before / after),便于前后对比。
@MainActor
final class LookupGalleryHarnessTests: XCTestCase {

    private var outputDir: URL!
    private var tag = "gallery"
    private var defaultsSuite: String!
    private var settings: SelectionTranslateSettings!
    private var controller: SelectionLookupController!
    private var transport: StubTransport!
    private var report: [String] = []

    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["RINGGO_LOOKUP_LIVE_DIR"] else {
            throw XCTSkip("状态画廊:设置 RINGGO_LOOKUP_LIVE_DIR 才运行")
        }
        tag = ProcessInfo.processInfo.environment["RINGGO_GALLERY_TAG"] ?? "gallery"
        outputDir = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        defaultsSuite = "dev.ringgo.tests.gallery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        settings = SelectionTranslateSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.defaultTargetLanguage = "zh-Hans"
        settings.languagesToTranslate = ["en", "ja"]
        settings.searchCard = .none
        settings.engine = .google
        settings.panelTopLeft = CGPoint(x: 160, y: (NSScreen.main?.visibleFrame.maxY ?? 900) - 40)
        transport = StubTransport()
        settings.transportOverride = transport
        controller = SelectionLookupController(settings: settings)
        controller.panelController.closesOnOutsideClick = false
        controller.onOpenSettings = {}
    }

    override func tearDownWithError() throws {
        controller?.close()
        if let defaultsSuite { UserDefaults().removePersistentDomain(forName: defaultsSuite) }
        if !report.isEmpty, let outputDir {
            let text = report.joined(separator: "\n") + "\n"
            let url = outputDir.appendingPathComponent("\(tag)-timings.txt")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
            print(text)
        }
    }

    // MARK: - 素材

    private let english = """
    The committee postponed the vote until next Thursday because several members \
    wanted more time to review the budget proposal.
    """
    private let chinese = "委员会将投票推迟到下周四，因为几位成员希望有更多时间审阅预算提案。"

    private var longEnglish: String { Array(repeating: english, count: 14).joined(separator: " ") }
    private var longChinese: String { Array(repeating: chinese, count: 14).joined() }

    private func googleFree(_ text: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [[[text, "src", NSNull(), NSNull()]], NSNull(), "en"])
    }

    private func chat(_ text: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": text]]]])
    }

    private func selection(_ text: String, editable: Bool = true) -> SelectedText {
        SelectedText(text: text, origin: .accessibility, element: nil, canSetSelectedText: false,
                     isEditable: editable, app: nil)
    }

    // MARK: - 场景

    func test01_TranslationStates() throws {
        try runInApp {
            // 1 加载中(响应故意拖 10s)
            self.transport.reply = .data(self.googleFree(self.chinese), delay: 10)
            self.controller.present(self.selection(self.english))
            try await self.settle(0.5)
            try self.capturePanel("01-loading")

            // 2 快速返回(80ms,接近 Apple 本机 / 近端网络)→ 记录首字时间
            self.transport.reply = .data(self.googleFree(self.chinese), delay: 0.08)
            let pressed = ContinuousClock.now
            self.controller.present(self.selection(self.english), pressedAt: pressed)
            await self.waitUntil(5) { self.controller.metrics.translationVisible != nil }
            self.record("stub-google-80ms")
            try await self.settle(0.4)
            try self.capturePanel("02-translation")

            // 3 不可编辑来源(无「替换」)
            self.controller.present(self.selection(self.english, editable: false))
            await self.waitUntil(5) { self.controller.metrics.translationVisible != nil }
            try await self.settle(0.3)
            try self.capturePanel("03-translation-readonly")

            // 4 钉住
            self.controller.panelController.isPinned = true
            try await self.settle(0.2)
            try self.capturePanel("04-pinned")
            self.controller.panelController.isPinned = false

            // 5 很长的选区
            self.transport.reply = .data(self.googleFree(self.longChinese), delay: 0.08)
            self.controller.present(self.selection(self.longEnglish))
            await self.waitUntil(5) { self.controller.metrics.translationVisible != nil }
            try await self.settle(0.4)
            try self.capturePanel("05-long-selection")
        }
    }

    func test02_ErrorStates() throws {
        try runInApp {
            // 6 没网
            self.transport.reply = .error(URLError(.notConnectedToInternet), delay: 0.05)
            self.controller.present(self.selection(self.english))
            try await self.settle(0.6)
            try self.capturePanel("06-error-offline")

            // 7 缺 key(DeepL)
            self.settings.engine = .deepl
            self.controller.present(self.selection(self.english))
            try await self.settle(0.6)
            try self.capturePanel("07-error-missing-key")

            // 8 Apple 语言包没下载
            self.controller.engineOverride = { _ in FailingEngine(error: .modelNotInstalled("英语 → 简体中文")) }
            self.settings.engine = .apple
            self.controller.present(self.selection(self.english))
            try await self.settle(0.6)
            try self.capturePanel("08-error-model-missing")
            self.controller.engineOverride = nil
            self.settings.engine = .google
        }
    }

    func test03_OneShotTools() throws {
        try runInApp {
            self.settings.llmBaseURL = "http://localhost:11434/v1"
            self.settings.llmModel = "qwen2.5:7b"
            self.transport.reply = .data(self.googleFree(self.chinese), delay: 0.05)
            self.controller.present(self.selection(self.english))
            await self.waitUntil(5) { self.controller.metrics.translationVisible != nil }

            // 9 一次性工具加载中
            self.transport.reply = .data(self.chat("x"), delay: 10)
            self.controller.selectTool(id: "builtin.text.explain")
            try await self.settle(0.5)
            try self.capturePanel("09-tool-loading")

            // 10 解释结果
            let explanation = """
            意思是:委员会把表决推迟到了下周四。原因是几位委员想多花点时间看预算案。

            • postpone the vote:推迟表决
            • budget proposal:预算提案
            """
            self.transport.reply = .data(self.chat(explanation), delay: 0.3)
            let started = ContinuousClock.now
            self.controller.selectTool(id: "builtin.text.summarize")
            self.controller.selectTool(id: "builtin.text.explain")
            await self.waitUntil(5) { (self.controller.panelController.cardViews[.translation]?.body as? LookupTextBody)?.text != nil }
            self.report.append("[stub-llm-300ms] tool switch → text \(SelectionLookupController.ms(ContinuousClock.now - started))")
            try await self.settle(0.4)
            try self.capturePanel("10-tool-explain")

            // 11 工具出错(本地模型没开)
            self.transport.reply = .error(URLError(.cannotConnectToHost), delay: 0.05)
            self.controller.selectTool(id: "builtin.text.polish")
            try await self.settle(0.6)
            try self.capturePanel("11-tool-error")

            // 12 切回翻译(缓存,瞬显)
            self.controller.selectTool(id: "builtin.text.translate")
            try await self.settle(0.3)
            try self.capturePanel("12-back-to-translation")
        }
    }

    func test04_Tray() throws {
        try runInApp {
            let appSettings = SettingsStore()
            let tray = QuickAccessTray(settings: appSettings)
            let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let items = (0..<3).map { i in self.makeTrayItem(seed: i) }
            for item in items { tray.add(item, on: screen) }
            try await self.settle(0.8)
            try self.captureWindow(self.trayPanel(), "20-tray-stack")
            tray.removeAll()
            try await self.settle(0.3)
            // 悬停态:最新一张(最上层)按悬停渲染
            let hoverItems = (0..<3).map { i in self.makeTrayItem(seed: i) }
            tray.previewHoverID = hoverItems.last?.id
            for item in hoverItems { tray.add(item, on: screen) }
            tray.panelHovered = true
            tray.hoveredCardID = hoverItems.last?.id
            try await self.settle(0.8)
            try self.captureWindow(self.trayPanel(), "21-tray-hover")
            tray.removeAll()

            // 钉图
            let manager = PinManager(settings: appSettings)
            let image = self.makeShotImage(seed: 4, size: CGSize(width: 560, height: 360))
            manager.pin(image: image, pointSize: CGSize(width: 280, height: 180),
                        origin: CGRect(x: 420, y: 300, width: 280, height: 180), item: nil)
            try await self.settle(0.6)
            if let pin = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.borderless) && $0.level == .floating }) {
                try self.captureWindow(pin, "22-pin")
                pin.close()
            }
        }
    }

    /// 设置 › 划词与翻译:三种引擎各截一张(共享 store,截完还原)。
    func test05_SettingsEngines() throws {
        try runInApp {
            let store = SelectionTranslateSettings.shared
            let original = store.engine
            defer { store.engine = original }
            let appSettings = SettingsStore()
            let coordinator = AppCoordinator(settings: appSettings)
            for kind in [TranslationEngineKind.google, .llm] {
                store.engine = kind
                let view = Form { SelectionTranslateSettingsContent() }
                    .formStyle(.grouped)
                    .environmentObject(appSettings)
                    .environmentObject(coordinator)
                    .frame(width: 560, height: 1180)
                let window = NSWindow(contentRect: NSRect(x: 200, y: 60, width: 560, height: 1180),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: view)
                window.orderFrontRegardless()
                try await self.settle(1.0)
                try self.captureWindow(window, "30-settings-\(kind.rawValue)")
                window.orderOut(nil)
            }
        }
    }

    // MARK: - 工具

    private func trayPanel() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.level.rawValue == NSWindow.Level.screenSaver.rawValue + 1 }
    }

    private func makeTrayItem(seed: Int) -> TrayShotItem {
        let image = makeShotImage(seed: seed, size: CGSize(width: 960, height: seed == 1 ? 1400 : 600))
        return TrayShotItem(thumbnail: image, pointSize: CGSize(width: image.width / 2, height: image.height / 2),
                            data: Data([1, 2, 3]), ext: "png", fileURL: nil)
    }

    /// 假截图:浅色窗口 + 几行灰条 + 一块彩色图。
    private func makeShotImage(seed: Int, size: CGSize) -> CGImage {
        let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(CGColor(gray: 0.88, alpha: 1))
        ctx.fill(CGRect(x: 0, y: size.height - 56, width: size.width, height: 56))
        let hues: [(CGFloat, CGFloat, CGFloat)] = [(0.26, 0.52, 0.96), (0.92, 0.26, 0.21), (0.2, 0.66, 0.33), (0.98, 0.74, 0.02), (0.5, 0.4, 0.9)]
        let c = hues[seed % hues.count]
        ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
        ctx.fill(CGRect(x: 40, y: size.height - 300, width: size.width * 0.4, height: 200))
        ctx.setFillColor(CGColor(gray: 0.7, alpha: 1))
        var y = size.height - 360
        while y > 40 {
            ctx.fill(CGRect(x: 40, y: y, width: size.width * (0.5 + 0.4 * CGFloat((Int(y) / 30) % 2)), height: 14))
            y -= 34
        }
        return ctx.makeImage()!
    }

    private func runInApp(_ scenario: @escaping @MainActor () async throws -> Void) throws {
        var failure: Error?
        Task { @MainActor in
            do { try await scenario() } catch { failure = error }
            NSApp.stop(nil)
            NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                               timestamp: 0, windowNumber: 0, context: nil,
                                               subtype: 0, data1: 0, data2: 0)!, atStart: true)
        }
        NSApp.run()
        if let failure { throw failure }
    }

    private func record(_ label: String) {
        let m = controller.metrics
        func f(_ d: Duration?) -> String { d.map(SelectionLookupController.ms) ?? "—" }
        report.append("[\(label)] panel shown \(f(m.panelShown)) · translation visible \(f(m.translationVisible)) · engine \(f(m.engineDuration))")
    }

    private func waitUntil(_ seconds: Double, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func capturePanel(_ name: String) throws {
        try captureWindow(controller.panelController.panel, name)
    }

    private func captureWindow(_ window: NSWindow?, _ name: String) throws {
        guard let window else { XCTFail("no window for \(name)"); return }
        let url = outputDir.appendingPathComponent("\(tag)-\(name).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "screencapture \(name)")
    }
}

/// 罐装 HTTP 响应(可延时 / 可抛错)。
final class StubTransport: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case data(Data, delay: Double)
        case error(Error, delay: Double)
    }
    var reply: Reply = .error(URLError(.notConnectedToInternet), delay: 0)

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let reply = self.reply
        switch reply {
        case .data(let data, let delay):
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        case .error(let error, let delay):
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            throw error
        }
    }
}

struct FailingEngine: TranslationEngine {
    let kind: TranslationEngineKind = .apple
    let error: TranslationEngineError
    func translate(_ request: TranslationRequest) async throws -> TranslationOutput { throw error }
}
