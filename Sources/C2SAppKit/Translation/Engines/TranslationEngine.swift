import Foundation

// MARK: - 划词翻译引擎抽象(⌥S 划词卡片用;与圈选覆盖层的整屏翻译 TranslationController 互不影响)
//
// 设计参考了开源扩展「陪读蛙 / Read Frog」(GPL-3.0)各 provider 的调用方式:
// Google 走 translate_a/single?client=gtx 免 key 端点、LLM 走 OpenAI 兼容 chat/completions
// 并剥掉 <think> 推理段。只借鉴思路,代码按各家官方 API 文档独立实现,未复制其源码。

/// 用户可选的翻译引擎（均输出纯文本一次性结果，不显示网页）。
public enum TranslationEngineKind: String, CaseIterable, Identifiable, Sendable {
    /// Google AI 模式（默认）：在看不见的网页里问，只取译文。
    case googleAIMode
    /// Apple 本机 Translation 框架(离线;macOS 15+)。
    case apple
    /// Google 翻译:无 key 走免费 web 端点;填了 key 走官方 Cloud Translation v2。
    case google
    /// DeepL(需 key;`:fx` 结尾 = Free 端点)。
    case deepl
    /// OpenAI 兼容的大模型接口(base URL + key + model + 可编辑指令)。
    case llm

    public var id: String { rawValue }

    /// 是否产出纯文本。
    public var producesText: Bool { true }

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
        case .googleAIMode: return L10n.t("lookup.engine.ai_mode", "Google AI 模式")
        case .apple: return L10n.t("lookup.engine.apple", "Apple 本机翻译")
        case .google: return L10n.t("lookup.engine.google", "Google 翻译")
        case .deepl: return "DeepL"
        case .llm: return L10n.t("lookup.engine.llm", "大模型（OpenAI 兼容）")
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
    /// 译文下面的一行说明(如没写完);nil = 没有要说的。
    var note: String? = nil
}

protocol TranslationEngine: Sendable {
    var kind: TranslationEngineKind { get }
    func translate(_ request: TranslationRequest) async throws -> TranslationOutput
}

/// 边写边给的引擎(AI 模式)。`onPartial` 每次给「到目前为止的全部译文」。
protocol StreamingTranslationEngine: TranslationEngine {
    @MainActor
    func translate(_ request: TranslationRequest,
                   onPartial: @escaping @MainActor (String) -> Void) async throws -> TranslationOutput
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
    /// Google 的「异常流量」人机验证页。
    case humanCheck
    /// Google 要先同意条款 / 登录。
    case consentNeeded
    /// AI 模式页面打开了,但没有译文。
    case aiModeUnavailable

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let kind):
            return L10n.f("lookup.err.missing_key", "还没填 %@ 的 API Key。", kind.displayName)
        case .missingConfiguration(let what):
            return L10n.f("lookup.err.missing_config", "翻译设置里还缺「%@」。", what)
        case .http(let status, let message):
            let detail = message.map { "\n\($0)" } ?? ""
            switch status {
            case 401, 403:
                return L10n.t("lookup.err.auth", "API Key 不对，或者没有使用权限。") + detail
            case 429, 456:
                return L10n.t("lookup.err.quota", "请求太频繁，或额度用完了。") + detail
            default:
                return L10n.f("lookup.err.http", "服务出错了（HTTP %d）。", status) + detail
            }
        case .malformedResponse:
            return L10n.t("lookup.err.malformed", "服务返回的内容读不出来。")
        case .emptyResult:
            return L10n.t("lookup.err.empty", "服务没有返回结果。")
        case .modelNotInstalled(let desc):
            return L10n.f("lookup.err.model_missing", "还没下载「%@」的语言包。", desc)
        case .unsupported(let desc):
            return L10n.f("lookup.err.unsupported", "本机翻译不支持「%@」。", desc)
        case .humanCheck:
            return L10n.t("lookup.err.human_check", "Google 想确认你不是机器人。")
        case .consentNeeded:
            return L10n.t("lookup.err.consent", "Google 要你先在它的页面上确认一下。")
        case .aiModeUnavailable:
            return L10n.t("lookup.err.ai_mode", "Google AI 模式没有给出译文。")
        }
    }

    /// 去设置里改才能好(缺 key、缺配置、key 无效)。
    var needsSettings: Bool {
        switch self {
        case .missingAPIKey, .missingConfiguration: return true
        case .http(let status, _): return status == 401 || status == 403
        default: return false
        }
    }

    /// 任意错误 → 一句人话(网络错误不再显示「NSURLErrorDomain 错误 -1009」)。
    static func userMessage(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return L10n.t("lookup.err.offline", "没有网络连接。")
            case .timedOut:
                return L10n.t("lookup.err.timeout", "等太久没有回应，稍后再试。")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return L10n.t("lookup.err.unreachable", "连不上服务器。检查一下网络或接口地址。")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                return L10n.t("lookup.err.tls", "安全连接失败。检查一下网络或代理。")
            default:
                return L10n.f("lookup.err.network", "网络出错了（%d）。", urlError.code.rawValue)
            }
        }
        if let engineError = error as? TranslationEngineError, let text = engineError.errorDescription {
            return text
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    static func needsSettings(_ error: Error) -> Bool {
        (error as? TranslationEngineError)?.needsSettings ?? false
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
