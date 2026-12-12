import Foundation
import NaturalLanguage

/// 划词「要不要自动翻译」的语言判断（纯逻辑，可单测）。
///
/// 规则：NLLanguageRecognizer 识别选中文字的语言；
/// - 属于「需要翻译的语言」且不是目标语言 → 自动翻译为「默认的目标语言」；
/// - 否则（已是目标语言、不在翻译列表内、或不是自然语言）→ 不自动翻译。
/// 比较只看基础语言码（zh-Hans 与 zh-Hant 视为同语言）。
enum LanguageGate {

    enum SearchOnlyReason: Equatable {
        /// 识别出的语言不在「需要翻译的语言」列表里。
        case notInTranslateList
        /// 识别不出(太短/混杂)。
        case undetermined
        /// 没有字母类文字(纯数字、符号、URL 之类)。
        case notLinguistic
        /// 源语言就是目标语言。
        case sameAsTarget
    }

    enum Decision: Equatable {
        case searchOnly(detected: String?, reason: SearchOnlyReason)
        case translate(source: String, target: String)

        var shouldTranslate: Bool {
            if case .translate = self { return true }
            return false
        }
    }

    struct Detection: Equatable {
        /// 规范化 BCP-47(zh-Hans / zh-Hant / en …);nil = 未识别。
        let language: String?
        let confidence: Double
        /// 前三名候选(规范化代码 → 置信度)。
        let hypotheses: [String: Double]
    }

    /// 只取前 1000 字符识别(足够准,又不拖慢热路径)。
    static func detect(_ text: String) -> Detection {
        let sample = String(text.prefix(1000))
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        var hypotheses: [String: Double] = [:]
        for (lang, p) in recognizer.languageHypotheses(withMaximum: 3) where lang != .undetermined {
            let code = LanguageCodes.normalized(lang.rawValue)
            hypotheses[code, default: 0] += p
        }
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return Detection(language: nil, confidence: 0, hypotheses: hypotheses)
        }
        let code = LanguageCodes.normalized(dominant.rawValue)
        return Detection(language: code, confidence: hypotheses[code] ?? 0, hypotheses: hypotheses)
    }

    /// 是否含「语言文字」:至少一个字母(含 CJK)。纯数字/符号/邮箱 URL 不翻译。
    static func isLinguistic(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count < 200, !trimmed.contains(where: \.isWhitespace),
           trimmed.contains("://") || (trimmed.contains("@") && trimmed.contains(".")) {
            return false // 单个 URL / 邮箱
        }
        return trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    /// - Parameters:
    ///   - languagesToTranslate: 「需要翻译的语言」（白名单，BCP-47）。
    ///   - targetLanguage: 「默认的目标语言」（BCP-47，空时退回系统首选语言）。
    static func decide(text: String,
                       languagesToTranslate: [String],
                       targetLanguage: String,
                       detection: Detection? = nil) -> Decision {
        guard isLinguistic(text) else { return .searchOnly(detected: nil, reason: .notLinguistic) }
        let detection = detection ?? detect(text)
        guard let source = detection.language else {
            return .searchOnly(detected: nil, reason: .undetermined)
        }
        let target = resolvedTarget(targetLanguage)
        let targetBase = LanguageCodes.base(target)
        let sourceBase = LanguageCodes.base(source)
        if sourceBase == targetBase {
            return .searchOnly(detected: source, reason: .sameAsTarget)
        }
        // 短词低置信度且候选里包含目标语言（占比 ≥ 0.2）：按目标语言处理，避免把短词误判成外语乱翻
        if detection.confidence < 0.5,
           detection.hypotheses.contains(where: { LanguageCodes.base($0.key) == targetBase && $0.value >= 0.2 }) {
            return .searchOnly(detected: source, reason: .sameAsTarget)
        }
        let translateBases = Set(languagesToTranslate.map(LanguageCodes.base))
        if translateBases.contains(sourceBase) {
            return .translate(source: source, target: target)
        }
        return .searchOnly(detected: source, reason: .notInTranslateList)
    }

    static func resolvedTarget(_ targetLanguage: String?,
                               preferred: [String] = Locale.preferredLanguages) -> String {
        if let raw = targetLanguage?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
            return LanguageCodes.normalized(raw)
        }
        return defaultTargetLanguage(preferred: preferred)
    }

    /// 「默认的目标语言」= 系统第一首选语言（规范化，默认 en）。
    static func defaultTargetLanguage(preferred: [String] = Locale.preferredLanguages) -> String {
        if let first = preferred.first, !first.trimmingCharacters(in: .whitespaces).isEmpty {
            return LanguageCodes.normalized(first)
        }
        return "en"
    }

    /// 默认「需要翻译的语言」= 常见外语（排除默认目标语言自身）。
    static func defaultLanguagesToTranslate(target: String = defaultTargetLanguage()) -> [String] {
        let targetBase = LanguageCodes.base(target)
        let common = ["en", "ja", "ko", "fr", "de", "es", "zh-Hans"]
        return common.filter { LanguageCodes.base($0) != targetBase }
    }
}
