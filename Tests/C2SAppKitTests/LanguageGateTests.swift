import XCTest
@testable import C2SAppKit

final class LanguageGateTests: XCTestCase {

    // MARK: 读得懂 → 只搜索

    func testReadLanguageGivesSearchOnly() {
        let decision = LanguageGate.decide(text: "The quick brown fox jumps over the lazy dog.",
                                           readLanguages: ["zh-Hans", "en"], targetOverride: nil)
        XCTAssertEqual(decision, .searchOnly(detected: "en", reason: .readsLanguage))
        XCTAssertFalse(decision.shouldTranslate)
    }

    func testChineseReaderSkipsChinese() {
        let decision = LanguageGate.decide(text: "今天天气很好,我们去公园散步吧。",
                                           readLanguages: ["zh-Hans"], targetOverride: nil)
        XCTAssertEqual(decision, .searchOnly(detected: "zh-Hans", reason: .readsLanguage))
    }

    /// 简体读者读繁体:按语言码比较,不翻译(决策写在 LanguageGate 注释里)。
    func testSimplifiedReaderReadsTraditional() {
        let detection = LanguageGate.Detection(language: "zh-Hant", confidence: 0.95, hypotheses: ["zh-Hant": 0.95])
        let decision = LanguageGate.decide(text: "今天天氣很好,我們去公園散步吧。", readLanguages: ["zh-Hans"],
                                           targetOverride: nil, detection: detection)
        XCTAssertEqual(decision, .searchOnly(detected: "zh-Hant", reason: .readsLanguage))
    }

    // MARK: 读不懂 → 翻译,目标 = 首选语言 / 覆盖值

    func testForeignTextTranslatesToFirstReadLanguage() {
        let decision = LanguageGate.decide(text: "La réunion a été déplacée à jeudi après-midi.",
                                           readLanguages: ["zh-Hans", "en"], targetOverride: nil)
        XCTAssertEqual(decision, .translate(source: "fr", target: "zh-Hans"))
    }

    func testTargetOverrideWins() {
        let decision = LanguageGate.decide(text: "会議は木曜日の午後に変更されました。",
                                           readLanguages: ["zh-Hans"], targetOverride: "en")
        XCTAssertEqual(decision, .translate(source: "ja", target: "en"))
    }

    func testEnglishTextForChineseOnlyReader() {
        let decision = LanguageGate.decide(text: "The meeting has been moved to Thursday afternoon.",
                                           readLanguages: ["zh-Hans"], targetOverride: "")
        XCTAssertEqual(decision, .translate(source: "en", target: "zh-Hans"))
    }

    /// 覆盖目标与源语言相同(读者列表里没有它):不翻。
    func testSameAsTargetIsSearchOnly() {
        let decision = LanguageGate.decide(text: "The meeting has been moved to Thursday afternoon.",
                                           readLanguages: ["ja"], targetOverride: "en-US")
        XCTAssertEqual(decision, .searchOnly(detected: "en", reason: .sameAsTarget))
    }

    // MARK: 边界

    func testNumbersAndURLsAreNotTranslated() {
        XCTAssertEqual(LanguageGate.decide(text: "  12,345.67 %  ", readLanguages: ["zh-Hans"], targetOverride: nil),
                       .searchOnly(detected: nil, reason: .notLinguistic))
        XCTAssertEqual(LanguageGate.decide(text: "https://example.com/path?q=1", readLanguages: ["zh-Hans"],
                                           targetOverride: nil),
                       .searchOnly(detected: nil, reason: .notLinguistic))
        XCTAssertEqual(LanguageGate.decide(text: "someone@example.org", readLanguages: ["zh-Hans"], targetOverride: nil),
                       .searchOnly(detected: nil, reason: .notLinguistic))
    }

    func testUndeterminedIsSearchOnly() {
        let detection = LanguageGate.Detection(language: nil, confidence: 0, hypotheses: [:])
        XCTAssertEqual(LanguageGate.decide(text: "xq", readLanguages: ["en"], targetOverride: nil, detection: detection),
                       .searchOnly(detected: nil, reason: .undetermined))
    }

    /// 短词低置信度:候选里有读者语言且不弱 → 按「能读」处理。
    func testLowConfidenceWithReadableHypothesisIsSearchOnly() {
        let detection = LanguageGate.Detection(language: "de", confidence: 0.4,
                                               hypotheses: ["de": 0.4, "en": 0.35, "nl": 0.1])
        XCTAssertEqual(LanguageGate.decide(text: "Hand", readLanguages: ["zh-Hans", "en"], targetOverride: nil,
                                           detection: detection),
                       .searchOnly(detected: "de", reason: .readsLanguage))
    }

    func testConfidentForeignWordStillTranslates() {
        let detection = LanguageGate.Detection(language: "de", confidence: 0.9, hypotheses: ["de": 0.9, "en": 0.05])
        XCTAssertEqual(LanguageGate.decide(text: "Schmetterling", readLanguages: ["en"], targetOverride: nil,
                                           detection: detection),
                       .translate(source: "de", target: "en"))
    }

    func testDefaultReadLanguagesNormalizeAndDedupe() {
        XCTAssertEqual(LanguageGate.defaultReadLanguages(preferred: ["zh-Hans-CN", "en-CN", "en-US", "zh-Hant-TW"]),
                       ["zh-Hans", "en", "zh-Hant"])
        XCTAssertEqual(LanguageGate.defaultReadLanguages(preferred: []), ["en"])
    }

    func testResolvedTarget() {
        XCTAssertEqual(LanguageGate.resolvedTarget(readLanguages: ["ja", "en"], targetOverride: nil), "ja")
        XCTAssertEqual(LanguageGate.resolvedTarget(readLanguages: ["ja"], targetOverride: "zh-Hant-TW"), "zh-Hant")
        XCTAssertEqual(LanguageGate.resolvedTarget(readLanguages: [], targetOverride: "  "), "en")
    }
}
