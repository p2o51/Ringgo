import Foundation
import NaturalLanguage

/// 划词「要不要翻译」的语言闸门(纯逻辑,可单测)。
///
/// 规则(UX 方案第 3 条):NLLanguageRecognizer 识别选中文字的语言;
/// 属于「我能读的语言」→ 不出翻译卡,只出搜索卡;否则 → 翻译卡 + 搜索卡。
/// 目标语言 = 设置里的覆盖值,否则「我能读的语言」第一项。
/// 比较只看语言码(zh-Hans 与 zh-Hant 视为同一种语言:读简体的人一般也读得懂繁体)。
enum LanguageGate {

    enum SearchOnlyReason: Equatable {
        /// 识别出的语言用户能读。
        case readsLanguage
        /// 识别不出(太短/混杂)。宁可不翻,搜索卡照样能帮上忙。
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
    ///   - readLanguages: 「我能读的语言」(BCP-47,顺序 = 优先级)。
    ///   - targetOverride: 设置里指定的目标语言(nil/空 = 用 readLanguages 第一项)。
    static func decide(text: String,
                       readLanguages: [String],
                       targetOverride: String?,
                       detection: Detection? = nil) -> Decision {
        guard isLinguistic(text) else { return .searchOnly(detected: nil, reason: .notLinguistic) }
        let detection = detection ?? detect(text)
        guard let source = detection.language else {
            return .searchOnly(detected: nil, reason: .undetermined)
        }
        let readBases = Set(readLanguages.map(LanguageCodes.base))
        if readBases.contains(LanguageCodes.base(source)) {
            return .searchOnly(detected: source, reason: .readsLanguage)
        }
        // 低置信度(短词常见):候选里有用户能读的语言且不弱 → 按「能读」处理,别乱翻
        if detection.confidence < 0.5,
           detection.hypotheses.contains(where: { readBases.contains(LanguageCodes.base($0.key)) && $0.value >= 0.2 }) {
            return .searchOnly(detected: source, reason: .readsLanguage)
        }
        let target = resolvedTarget(readLanguages: readLanguages, targetOverride: targetOverride)
        if LanguageCodes.base(target) == LanguageCodes.base(source) {
            return .searchOnly(detected: source, reason: .sameAsTarget)
        }
        return .translate(source: source, target: target)
    }

    static func resolvedTarget(readLanguages: [String], targetOverride: String?) -> String {
        if let override = targetOverride?.trimmingCharacters(in: .whitespaces), !override.isEmpty {
            return LanguageCodes.normalized(override)
        }
        return readLanguages.first.map(LanguageCodes.normalized) ?? "en"
    }

    /// 默认「我能读的语言」= 系统偏好语言(规范化、去重)。
    static func defaultReadLanguages(preferred: [String] = Locale.preferredLanguages) -> [String] {
        var result: [String] = []
        for raw in preferred {
            let code = LanguageCodes.normalized(raw)
            if !result.contains(code) { result.append(code) }
        }
        return result.isEmpty ? ["en"] : result
    }
}
