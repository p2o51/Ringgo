import AppKit
import XCTest
@testable import C2SAppKit

// MARK: - 剪贴板快照:⌘C 兜底 / 粘贴替换「借用」剪贴板后必须原样还原

final class PasteboardSnapshotTests: XCTestCase {

    private var pasteboard: NSPasteboard!

    override func setUp() {
        super.setUp()
        // 私有命名剪贴板:不碰用户的 general 剪贴板
        pasteboard = NSPasteboard(name: NSPasteboard.Name("dev.ringgo.tests.\(UUID().uuidString)"))
        pasteboard.clearContents()
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        pasteboard = nil
        super.tearDown()
    }

    func testRoundTripPreservesAllItemsAndTypes() {
        let rich = NSPasteboardItem()
        rich.setString("plain", forType: .string)
        rich.setData(Data("{\\rtf1 rich}".utf8), forType: .rtf)
        rich.setData(Data([0x00, 0xFF, 0x10]), forType: NSPasteboard.PasteboardType("com.example.custom"))
        let second = NSPasteboardItem()
        second.setString("https://example.com", forType: .URL)
        second.setString("second", forType: .string)
        XCTAssertTrue(pasteboard.writeObjects([rich, second]))

        let snapshot = PasteboardSnapshot.capture(pasteboard)
        XCTAssertEqual(snapshot.items.count, 2)

        // 模拟 ⌘C 覆盖剪贴板
        pasteboard.clearContents()
        pasteboard.setString("selected text", forType: .string)

        snapshot.restore(to: pasteboard)
        let items = pasteboard.pasteboardItems ?? []
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].string(forType: .string), "plain")
        XCTAssertEqual(items[0].data(forType: .rtf), Data("{\\rtf1 rich}".utf8))
        XCTAssertEqual(items[0].data(forType: NSPasteboard.PasteboardType("com.example.custom")), Data([0x00, 0xFF, 0x10]))
        XCTAssertEqual(items[1].string(forType: .URL), "https://example.com")
        XCTAssertEqual(items[1].string(forType: .string), "second")
        XCTAssertEqual(PasteboardSnapshot.capture(pasteboard), snapshot, "再次快照与原快照逐字节相同")
    }

    func testEmptyPasteboardRestoresToEmpty() {
        let snapshot = PasteboardSnapshot.capture(pasteboard)
        XCTAssertTrue(snapshot.isEmpty)
        pasteboard.setString("borrowed", forType: .string)
        snapshot.restore(to: pasteboard)
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertTrue((pasteboard.pasteboardItems ?? []).isEmpty)
    }

    func testTransientWriteIsMarkedAndBumpsChangeCount() {
        let before = pasteboard.changeCount
        let after = PasteboardSnapshot.writeTransientString("译文", to: pasteboard)
        XCTAssertGreaterThan(after, before)
        XCTAssertEqual(pasteboard.string(forType: .string), "译文")
        let types = pasteboard.pasteboardItems?.first?.types ?? []
        XCTAssertTrue(types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")))
    }
}

// MARK: - 「一张半」卡片布局

final class LookupCardLayoutTests: XCTestCase {

    private let metrics = LookupCardLayout.Metrics()

    private func makeLayout(translation sizing: LookupCardLayout.Sizing = .fitContent,
                            content: CGFloat = 60, base: CGFloat = 600) -> LookupCardLayout {
        var layout = LookupCardLayout(cards: [.init(id: .translation, sizing: sizing),
                                              .init(id: .search, sizing: .fill)],
                                      baseHeight: base)
        layout.setContentHeight(content, for: .translation)
        return layout
    }

    private var chrome: CGFloat { metrics.padding * 2 + metrics.gap }

    func testShortCardFitsContentAndLongCardTakesRest() {
        let layout = makeLayout()
        XCTAssertEqual(layout.windowHeight, 600)
        XCTAssertEqual(layout.heights[0], metrics.titleHeight + 60)
        XCTAssertEqual(layout.heights[1], 600 - chrome - (metrics.titleHeight + 60))
        XCTAssertEqual(layout.heights.reduce(0, +) + chrome, layout.windowHeight)
        let slots = layout.slots
        XCTAssertEqual(slots[0].minY, metrics.padding)
        XCTAssertEqual(slots[1].minY, metrics.padding + layout.heights[0] + metrics.gap)
    }

    func testShortCardIsCappedAtHalf() {
        let layout = makeLayout(content: 2000)
        XCTAssertEqual(layout.heights[0], 300, "超长译文封顶半高,卡内滚动")
        XCTAssertEqual(layout.heights[1], 600 - chrome - 300)
    }

    func testAITranslationCardIsFixedHalf() {
        let layout = makeLayout(translation: .fixedFraction(0.5), content: 0)
        let available = 600 - chrome
        XCTAssertEqual(layout.heights[0], (available * 0.5).rounded())
        XCTAssertEqual(layout.heights[1], available - (available * 0.5).rounded())
    }

    func testCollapseShortCardGivesRoomToLongCard() {
        var layout = makeLayout()
        layout.toggleCollapse(.translation)
        XCTAssertTrue(layout.card(.translation)!.isCollapsed)
        XCTAssertEqual(layout.heights[0], metrics.titleHeight)
        XCTAssertEqual(layout.heights[1], 600 - chrome - metrics.titleHeight)
        layout.toggleCollapse(.translation)
        XCTAssertFalse(layout.card(.translation)!.isCollapsed)
        XCTAssertEqual(layout.heights[0], metrics.titleHeight + 60)
    }

    func testCollapsingLongCardShrinksWindow() {
        var layout = makeLayout()
        layout.toggleCollapse(.search)
        XCTAssertEqual(layout.windowHeight, chrome + metrics.titleHeight + 60 + metrics.titleHeight,
                       "没有展开的长卡 → 窗口收缩到内容高度")
        XCTAssertEqual(layout.heights, [metrics.titleHeight + 60, metrics.titleHeight])
        layout.toggleCollapse(.search)
        XCTAssertEqual(layout.windowHeight, 600, "长卡展开 → 恢复基准高度")
    }

    func testDoubleClickFillsAndCollapsesOthers() {
        var layout = makeLayout()
        layout.toggleFill(.translation)
        XCTAssertEqual(layout.filledID, .translation)
        XCTAssertFalse(layout.card(.translation)!.isCollapsed)
        XCTAssertTrue(layout.card(.search)!.isCollapsed)
        XCTAssertEqual(layout.windowHeight, 600)
        XCTAssertEqual(layout.heights, [600 - chrome - metrics.titleHeight, metrics.titleHeight],
                       "填满的短卡突破半高上限")

        // 双击另一张 = 换它填满
        layout.toggleFill(.search)
        XCTAssertEqual(layout.filledID, .search)
        XCTAssertTrue(layout.card(.translation)!.isCollapsed)
        XCTAssertEqual(layout.heights, [metrics.titleHeight, 600 - chrome - metrics.titleHeight])

        // 再双击同一张 = 还原
        layout.toggleFill(.search)
        XCTAssertNil(layout.filledID)
        XCTAssertFalse(layout.cards.contains(where: \.isCollapsed))
    }

    /// 双击 = 先收到一次单击(折叠)再收到双击:最终状态与第一下无关。
    func testClickThenDoubleClickSequenceIsDeterministic() {
        var layout = makeLayout()
        layout.toggleCollapse(.translation)
        layout.toggleFill(.translation)
        XCTAssertEqual(layout.filledID, .translation)
        XCTAssertFalse(layout.card(.translation)!.isCollapsed)
        XCTAssertTrue(layout.card(.search)!.isCollapsed)
    }

    func testSingleClickLeavesFillMode() {
        var layout = makeLayout()
        layout.toggleFill(.translation)
        layout.toggleCollapse(.search) // 展开被折叠的搜索卡
        XCTAssertNil(layout.filledID)
        XCTAssertFalse(layout.card(.search)!.isCollapsed)
        XCTAssertEqual(layout.windowHeight, 600)
    }

    func testSearchOnlyFillsWindow() {
        let layout = LookupCardLayout(cards: [.init(id: .search, sizing: .fill)], baseHeight: 520)
        XCTAssertEqual(layout.heights, [520 - metrics.padding * 2])
    }

    func testLongCardKeepsMinimumBody() {
        var layout = makeLayout(content: 2000, base: 240)
        layout.setContentHeight(2000, for: .translation)
        XCTAssertGreaterThanOrEqual(layout.heights[1], metrics.titleHeight + metrics.minFillBody)
    }
}

// MARK: - 浮窗键盘与位置

@MainActor
final class LookupPanelTests: XCTestCase {

    private func key(_ chars: String, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode)!
    }

    func testKeyCommands() {
        XCTAssertEqual(LookupPanel.command(for: key("\u{1b}", keyCode: 53, flags: [])), .close)
        XCTAssertEqual(LookupPanel.command(for: key("p", keyCode: 35, flags: .command)), .togglePin)
        XCTAssertEqual(LookupPanel.command(for: key("w", keyCode: 13, flags: .command)), .close)
        XCTAssertEqual(LookupPanel.command(for: key("c", keyCode: 8, flags: .command)), .copy)
        XCTAssertNil(LookupPanel.command(for: key("c", keyCode: 8, flags: [.command, .shift])))
        XCTAssertNil(LookupPanel.command(for: key("p", keyCode: 35, flags: [])))
        XCTAssertEqual(LookupPanel.command(for: key("c", keyCode: 8, flags: [.command, .capsLock])), .copy,
                       "大写锁定不影响")
        XCTAssertEqual(LookupPanel.command(for: key("\r", keyCode: 36, flags: .command)), .replace)
        XCTAssertNil(LookupPanel.command(for: key("\r", keyCode: 36, flags: [])), "单按回车不替换")
        XCTAssertEqual(LookupPanel.command(for: key("1", keyCode: 18, flags: .command)), .tool(0))
        XCTAssertEqual(LookupPanel.command(for: key("&", keyCode: 18, flags: .command)), .tool(0), "按键位,法语布局也行")
        XCTAssertEqual(LookupPanel.command(for: key("9", keyCode: 25, flags: .command)), .tool(8))
    }

    func testPlacementNearMouseStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let size = CGSize(width: 420, height: 600)
        // 鼠标在左上:窗口出现在右下方
        var p = LookupPanelController.placement(mouse: CGPoint(x: 100, y: 800), size: size, visibleFrame: screen)
        XCTAssertEqual(p, CGPoint(x: 116, y: 784))
        // 鼠标贴右边:翻到左侧
        p = LookupPanelController.placement(mouse: CGPoint(x: 1400, y: 800), size: size, visibleFrame: screen)
        XCTAssertEqual(p.x, 1400 - 16 - 420)
        // 鼠标在底部:翻到上方,并夹进屏幕
        p = LookupPanelController.placement(mouse: CGPoint(x: 100, y: 100), size: size, visibleFrame: screen)
        XCTAssertLessThanOrEqual(p.y, screen.maxY)
        XCTAssertGreaterThanOrEqual(p.y - size.height, screen.minY)
    }
}

// MARK: - 设置存取(独立 UserDefaults 套件 + 内存钥匙串替身)

@MainActor
final class SelectionTranslateSettingsTests: XCTestCase {

    func testDefaultsPersistenceAndTriggerConfig() throws {
        let suite = "dev.ringgo.tests.lookup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore()

        let settings = SelectionTranslateSettings(defaults: defaults, secrets: secrets)
        XCTAssertTrue(settings.hotkeyEnabled)
        XCTAssertEqual(settings.hotkeyKeyCode, 1)
        XCTAssertEqual(settings.hotkeyModifiers, 2048, "默认 ⌥S")
        XCTAssertTrue(settings.copyFallbackEnabled, "⌘C 兜底默认开")

        settings.engine = .deepl
        settings.languagesToTranslate = ["ja", "en"]
        settings.defaultTargetLanguage = "zh-Hans"
        settings.copyFallbackEnabled = false
        settings.setAPIKey("  deepl-key:fx ", for: .deepl)

        XCTAssertNil(defaults.string(forKey: "c2s.lookup.deeplKey"))
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("c2s.lookup.") {
            XCTAssertFalse("\(value)".contains("deepl-key"), "key 绝不进 UserDefaults(\(key))")
        }
        XCTAssertEqual(secrets.secret(for: "deepl"), "deepl-key:fx")

        let reloaded = SelectionTranslateSettings(defaults: defaults, secrets: secrets)
        XCTAssertEqual(reloaded.engine, .deepl)
        XCTAssertEqual(reloaded.languagesToTranslate, ["ja", "en"])
        XCTAssertFalse(reloaded.copyFallbackEnabled)
        XCTAssertEqual(reloaded.targetLanguage, "zh-Hans")
        XCTAssertEqual(reloaded.apiKey(for: .deepl), "deepl-key:fx")

        var config = TriggerConfig()
        XCTAssertFalse(config.selectionEnabled)
        reloaded.apply(to: &config)
        XCTAssertTrue(config.selectionEnabled)
        XCTAssertEqual(config.selectionKeyCode, 1)
        XCTAssertEqual(config.selectionCarbonModifiers, 2048)

        let engine = try XCTUnwrap(reloaded.makeNetworkEngine(kind: .deepl) as? DeepLEngine)
        XCTAssertEqual(engine.apiKey, "deepl-key:fx")
        XCTAssertNil(reloaded.makeNetworkEngine(kind: .apple))
    }

    func testKeychainRoundTrip() throws {
        let store = KeychainSecretStore(service: "dev.ringgo.tests.\(UUID().uuidString)")
        defer { store.setSecret(nil, for: "unit") }
        guard store.setSecret("value-1", for: "unit") else {
            throw XCTSkip("钥匙串不可写(CI / 锁定的钥匙串)")
        }
        XCTAssertEqual(store.secret(for: "unit"), "value-1")
        XCTAssertTrue(store.setSecret("value-2", for: "unit"), "已存在 → 更新")
        XCTAssertEqual(store.secret(for: "unit"), "value-2")
        XCTAssertTrue(store.setSecret("", for: "unit"), "空串 = 删除")
        XCTAssertNil(store.secret(for: "unit"))
    }
}

final class LookupCardLayoutSoloTests: XCTestCase {
    func testSoloShortCardMayGrowToBaseHeight() {
        let metrics = LookupCardLayout.Metrics()
        var layout = LookupCardLayout(cards: [.init(id: .translation, sizing: .fitContent)], baseHeight: 600)
        layout.setContentHeight(2000, for: .translation)
        XCTAssertEqual(layout.windowHeight, 600, "独占窗口的长译文用满基准高度,不封顶半高")
        XCTAssertEqual(layout.heights[0], 600 - metrics.padding * 2)
        layout.setContentHeight(40, for: .translation)
        XCTAssertEqual(layout.windowHeight, metrics.padding * 2 + metrics.titleHeight + 40, "短译文贴合内容")
    }
}
