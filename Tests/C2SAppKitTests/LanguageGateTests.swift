import XCTest
@testable import C2SAppKit

final class LanguageGateTests: XCTestCase {

    // MARK: 命中「需要翻译的语言」→ 翻译到「默认的目标语言」

    func testJapaneseInTranslateListTranslatesToChinese() {
        let decision = LanguageGate.decide(text: "会議は木曜日の午後に変更されました。",
                                           languagesToTranslate: ["en", "ja"],
                                           targetLanguage: "zh-Hans")
        XCTAssertEqual(decision, .translate(source: "ja", target: "zh-Hans"))
        XCTAssertTrue(decision.shouldTranslate)
    }

    func testEnglishInTranslateListTranslatesToChinese() {
        let decision = LanguageGate.decide(text: "The meeting has been moved to Thursday afternoon.",
                                           languagesToTranslate: ["en", "ja"],
                                           targetLanguage: "zh-Hans")
        XCTAssertEqual(decision, .translate(source: "en", target: "zh-Hans"))
    }

    func testTargetLanguageIsChosenExplicitly() {
        let decision = LanguageGate.decide(text: "La réunion a été déplacée à jeudi après-midi.",
                                           languagesToTranslate: ["fr"],
                                           targetLanguage: "en-US")
        XCTAssertEqual(decision, .translate(source: "fr", target: "en"))
    }

    // MARK: 不翻译（已是目标语言 / 不在需要翻译列表中）

    func testUnlistedLanguageIsSearchOnly() {
        let decision = LanguageGate.decide(text: "The quick brown fox jumps over the lazy dog.",
                                           languagesToTranslate: ["ja"],
                                           targetLanguage: "zh-Hans")
        XCTAssertEqual(decision, .searchOnly(detected: "en", reason: .notInTranslateList))
        XCTAssertFalse(decision.shouldTranslate)
    }

    func testEmptyTranslateListNeverAutoTranslates() {
        let decision = LanguageGate.decide(text: "The quick brown fox jumps over the lazy dog.",
                                           languagesToTranslate: [],
                                           targetLanguage: "zh-Hans")
        XCTAssertEqual(decision, .searchOnly(detected: "en", reason: .notInTranslateList))
    }

    func testChineseTextWithChineseTargetIsSameAsTarget() {
        let decision = LanguageGate.decide(text: "今天天气很好，我们去公园散步吧。",
                                           languagesToTranslate: ["en", "ja", "zh-Hans"],
                                           targetLanguage: "zh-Hans")
        XCTAssertEqual(decision, .searchOnly(detected: "zh-Hans", reason: .sameAsTarget))
    }

    /// 简体目标遇到繁体：同基础语言码，不重复翻译。
    func testTraditionalChineseMatchesSimplifiedTargetBase() {
        let detection = LanguageGate.Detection(language: "zh-Hant", confidence: 0.95, hypotheses: ["zh-Hant": 0.95])
        let decision = LanguageGate.decide(text: "今天天氣很好，我們去公園散步吧。",
                                           languagesToTranslate: ["en", "ja"],
                                           targetLanguage: "zh-Hans",
                                           detection: detection)
        XCTAssertEqual(decision, .searchOnly(detected: "zh-Hant", reason: .sameAsTarget))
    }

    // MARK: 边界

    func testNumbersAndURLsAreNotTranslated() {
        XCTAssertEqual(LanguageGate.decide(text: "  12,345.67 %  ",
                                           languagesToTranslate: ["en"], targetLanguage: "zh-Hans"),
                       .searchOnly(detected: nil, reason: .notLinguistic))
        XCTAssertEqual(LanguageGate.decide(text: "https://example.com/path?q=1",
                                           languagesToTranslate: ["en"], targetLanguage: "zh-Hans"),
                       .searchOnly(detected: nil, reason: .notLinguistic))
        XCTAssertEqual(LanguageGate.decide(text: "someone@example.org",
                                           languagesToTranslate: ["en"], targetLanguage: "zh-Hans"),
                       .searchOnly(detected: nil, reason: .notLinguistic))
    }

    func testUndeterminedIsSearchOnly() {
        let detection = LanguageGate.Detection(language: nil, confidence: 0, hypotheses: [:])
        XCTAssertEqual(LanguageGate.decide(text: "xq",
                                           languagesToTranslate: ["de"], targetLanguage: "en",
                                           detection: detection),
                       .searchOnly(detected: nil, reason: .undetermined))
    }

    /// 短词低置信度且候选包含目标语言 → 按目标语言处理，不乱翻。
    func testLowConfidenceWithTargetHypothesisIsSameAsTarget() {
        let detection = LanguageGate.Detection(language: "de", confidence: 0.4,
                                               hypotheses: ["de": 0.4, "en": 0.35, "nl": 0.1])
        XCTAssertEqual(LanguageGate.decide(text: "Hand",
                                           languagesToTranslate: ["de"], targetLanguage: "en",
                                           detection: detection),
                       .searchOnly(detected: "de", reason: .sameAsTarget))
    }

    func testConfidentForeignWordInListTranslates() {
        let detection = LanguageGate.Detection(language: "de", confidence: 0.9, hypotheses: ["de": 0.9, "en": 0.05])
        XCTAssertEqual(LanguageGate.decide(text: "Schmetterling",
                                           languagesToTranslate: ["de"], targetLanguage: "en",
                                           detection: detection),
                       .translate(source: "de", target: "en"))
    }

    func testDefaultsExcludeTargetLanguage() {
        XCTAssertEqual(LanguageGate.defaultTargetLanguage(preferred: ["zh-Hans-CN", "ja-JP", "en-US"]), "zh-Hans")
        XCTAssertEqual(LanguageGate.defaultTargetLanguage(preferred: []), "en")
        let defaultsForChinese = LanguageGate.defaultLanguagesToTranslate(target: "zh-Hans")
        XCTAssertTrue(defaultsForChinese.contains("en"))
        XCTAssertTrue(defaultsForChinese.contains("ja"))
        XCTAssertFalse(defaultsForChinese.contains("zh-Hans"))
    }

    func testResolvedTarget() {
        XCTAssertEqual(LanguageGate.resolvedTarget("zh-Hant-TW"), "zh-Hant")
        XCTAssertEqual(LanguageGate.resolvedTarget("  ", preferred: ["ja-JP"]), "ja")
    }
}
