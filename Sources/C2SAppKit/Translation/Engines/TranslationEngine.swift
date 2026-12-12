import Foundation

// MARK: - 划词翻译引擎抽象(⌥S 划词卡片用;与圈选覆盖层的整屏翻译 TranslationController 互不影响)
//
// 设计参考了开源扩展「陪读蛙 / Read Frog」(GPL-3.0)各 provider 的调用方式:
// Google 走 translate_a/single?client=gtx 免 key 端点、LLM 走 OpenAI 兼容 chat/completions
// 并剥掉 <think> 推理段。只借鉴思路,代码按各家官方 API 文档独立实现,未复制其源码。

/// 用户可选的翻译引擎。
public enum TranslationEngineKind: String, CaseIterable, Identifiable, Sendable {
    /// Apple 本机 Translation 框架(离线;macOS 15+)。
    case apple
    /// Google 翻译:无 key 走免费 web 端点;填了 key 走官方 Cloud Translation v2。
    case google
    /// DeepL(需 key;`:fx` 结尾 = Free 端点)。
    case deepl
    /// OpenAI 兼容的大模型接口(base URL + key + model + 可编辑 prompt)。
    case llm
    /// Google AI 模式:不出纯文本,而是顶部一张只显示回答的 AI 模式网页卡。
    case googleAIMode

    public var id: String { rawValue }

    /// 是否产出纯文本(AI 模式出网页卡)。
    public var producesText: Bool { self != .googleAIMode }

    /// 需要/可选 API key 的引擎在钥匙串里的账户名。
    var keychainAccount: String? {
        switch self {
        case .google: return "google"
        case .deepl: return "deepl"
        case .llm: return "llm"
        case .apple, .googleAIMode: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .apple: return L10n.t("lookup.engine.apple", "Apple 本机翻译")
        case .google: return L10n.t("lookup.engine.google", "Google 翻译")
        case .deepl: return "DeepL"
        case .llm: return L10n.t("lookup.engine.llm", "大模型(OpenAI 兼容)")
        case .googleAIMode: return L10n.t("lookup.engine.ai_mode", "Google AI 模式")
        }
    }
}

/// 一次翻译请求。语言一律 BCP-47(如 "zh-Hans" / "en" / "ja"),由各引擎自行映射成自家代码。
struct TranslationRequest: Sendable, Equatable {
    let text: String
    /// nil = 让引擎自动检测。
    let source: String?
    let target: String
}

struct TranslationOutput: Sendable, Equatable {
    let text: String
    /// 引擎回报的源语言(各家代码原样,仅展示用)。
    let detectedSource: String?
}

protocol TranslationEngine: Sendable {
    var kind: TranslationEngineKind { get }
    func translate(_ request: TranslationRequest) async throws -> TranslationOutput
}

enum TranslationEngineError: LocalizedError, Equatable {
    case missingAPIKey(TranslationEngineKind)
    case missingConfiguration(String)
    case http(status: Int, message: String?)
    case malformedResponse
    case emptyResult
    /// Apple:语言对受支持但模型未下载(desc 如「英语 → 日语」)。
    case modelNotInstalled(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let kind):
            return L10n.f("lookup.err.missing_key", "%@ 需要 API Key,请到「设置 → 划词与翻译」填写。", kind.displayName)
        case .missingConfiguration(let what):
            return L10n.f("lookup.err.missing_config", "翻译引擎缺少配置:%@", what)
        case .http(let status, let message):
            let detail = message.map { ": \($0)" } ?? ""
            switch status {
            case 401, 403:
                return L10n.t("lookup.err.auth", "API Key 无效或没有权限") + detail
            case 429, 456:
                return L10n.t("lookup.err.quota", "请求过多或额度已用完") + detail
            default:
                return L10n.f("lookup.err.http", "翻译服务返回错误(HTTP %d)", status) + detail
            }
        case .malformedResponse:
            return L10n.t("lookup.err.malformed", "无法解析翻译服务的返回结果")
        case .emptyResult:
            return L10n.t("lookup.err.empty", "翻译服务没有返回译文")
        case .modelNotInstalled(let desc):
            return L10n.f("lookup.err.model_missing", "需要先下载 %@ 的翻译模型", desc)
        case .unsupported(let desc):
            return L10n.f("lookup.err.unsupported", "暂不支持 %@ 的翻译", desc)
        }
    }
}

// MARK: - HTTP 引擎公共骨架:请求构造与响应解析都是纯函数,单测用罐装 JSON 验证,不走网络

protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// 生产实现:ephemeral 会话(不落盘缓存、不存 cookie;key 只在请求头里)。
struct URLSessionTransport: HTTPTransport {
    static let shared = URLSessionTransport()
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

protocol HTTPTranslationEngine: TranslationEngine {
    var transport: HTTPTransport { get }
    func makeRequest(_ request: TranslationRequest) throws -> URLRequest
    func parse(data: Data, response: HTTPURLResponse) throws -> TranslationOutput
}

extension HTTPTranslationEngine {
    func translate(_ request: TranslationRequest) async throws -> TranslationOutput {
        let urlRequest = try makeRequest(request)
        let (data, response) = try await transport.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw TranslationEngineError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TranslationEngineError.http(status: http.statusCode,
                                              message: HTTPErrorMessage.extract(from: data))
        }
        return try parse(data: data, response: http)
    }
}

/// 从各家错误体里抠出一句人话(绝不回显请求头/key)。
enum HTTPErrorMessage {
    static func extract(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data.prefix(200), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // HTML 错误页没有可读价值
            guard let text, !text.isEmpty, !text.hasPrefix("<") else { return nil }
            return text
        }
        // OpenAI / Google: {"error": {"message": "..."}};DeepL: {"message": "..."}
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            return message
        }
        if let error = object["error"] as? String { return error }
        if let message = object["message"] as? String { return message }
        return nil
    }
}

// MARK: - 语言代码映射

enum LanguageCodes {
    /// "zh-Hans-CN" → "zh","en-US" → "en"。
    static func base(_ code: String) -> String {
        let lang = Locale.Language(identifier: code)
        return lang.languageCode?.identifier.lowercased()
            ?? String(code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(code)).lowercased()
    }

    /// 中文是否繁体(脚本 Hant 或地区台港澳)。
    static func isTraditionalChinese(_ code: String) -> Bool {
        let lang = Locale.Language(identifier: code)
        if let script = lang.script?.identifier { return script == "Hant" }
        if let region = lang.region?.identifier { return ["TW", "HK", "MO"].contains(region) }
        return false
    }

    /// 规范化成本应用内部用的 BCP-47:中文保留脚本(zh-Hans/zh-Hant),其余只留语言码。
    static func normalized(_ code: String) -> String {
        let b = base(code)
        if b == "zh" { return isTraditionalChinese(code) ? "zh-Hant" : "zh-Hans" }
        return b
    }

    /// Google 翻译代码:zh-CN / zh-TW,其余用语言码(he/iw 等 Google 两种都认)。
    static func google(_ code: String) -> String {
        let b = base(code)
        if b == "zh" { return isTraditionalChinese(code) ? "zh-TW" : "zh-CN" }
        return b
    }

    /// DeepL 目标语言:EN/PT 必须带变体,中文区分 HANS/HANT。
    static func deeplTarget(_ code: String) -> String {
        let b = base(code)
        let region = Locale.Language(identifier: code).region?.identifier.uppercased()
        switch b {
        case "en": return region == "GB" ? "EN-GB" : "EN-US"
        case "pt": return region == "PT" ? "PT-PT" : "PT-BR"
        case "zh": return isTraditionalChinese(code) ? "ZH-HANT" : "ZH-HANS"
        default: return b.uppercased()
        }
    }

    /// DeepL 源语言只收语言码(无变体)。
    static func deeplSource(_ code: String) -> String { base(code).uppercased() }

    /// 给大模型 prompt 用的英文语言名(「Chinese, Simplified」之类,模型都认得)。
    static func englishName(_ code: String) -> String {
        let english = Locale(identifier: "en")
        return english.localizedString(forIdentifier: normalized(code))
            ?? english.localizedString(forLanguageCode: base(code))
            ?? code
    }

    /// 当前界面语言下的语言名(卡片标题、prompt 包装用)。
    static func localizedName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: normalized(code))
            ?? Locale.current.localizedString(forLanguageCode: base(code))
            ?? code
    }
}
