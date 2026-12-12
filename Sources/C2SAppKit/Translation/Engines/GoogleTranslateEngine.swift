import Foundation

/// Google 翻译。
/// - 无 key:免费 web 端点 `translate.googleapis.com/translate_a/single?client=gtx&dt=t`
///   (浏览器翻译扩展的通行做法)。文本放 POST 表单体而不是 URL:长文本不撞 URL 上限,
///   选中内容也不会出现在任何 URL 日志里。返回是嵌套数组:`[[[译文段, 原文段, …], …], null, "源语言", …]`。
/// - 有 key:官方 Cloud Translation v2(`X-Goog-Api-Key` 头,key 不进 URL)。
struct GoogleTranslateEngine: HTTPTranslationEngine {
    let kind: TranslationEngineKind = .google
    /// nil / 空 = 走免费端点。
    var apiKey: String?
    var transport: HTTPTransport = URLSessionTransport.shared

    static let freeEndpoint = URL(string: "https://translate.googleapis.com/translate_a/single")!
    static let officialEndpoint = URL(string: "https://translation.googleapis.com/language/translate/v2")!

    var usesOfficialAPI: Bool { !(apiKey ?? "").trimmingCharacters(in: .whitespaces).isEmpty }

    func makeRequest(_ request: TranslationRequest) throws -> URLRequest {
        if usesOfficialAPI {
            var urlRequest = URLRequest(url: Self.officialEndpoint)
            urlRequest.httpMethod = "POST"
            urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue(apiKey!.trimmingCharacters(in: .whitespaces), forHTTPHeaderField: "X-Goog-Api-Key")
            var body: [String: Any] = [
                "q": [request.text],
                "target": LanguageCodes.google(request.target),
                "format": "text",
            ]
            if let source = request.source { body["source"] = LanguageCodes.google(source) }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return urlRequest
        }

        var comps = URLComponents(url: Self.freeEndpoint, resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: request.source.map(LanguageCodes.google) ?? "auto"),
            URLQueryItem(name: "tl", value: LanguageCodes.google(request.target)),
            URLQueryItem(name: "dt", value: "t"),
        ]
        var urlRequest = URLRequest(url: comps.url!)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = Data(("q=" + Self.formEncode(request.text)).utf8)
        return urlRequest
    }

    func parse(data: Data, response: HTTPURLResponse) throws -> TranslationOutput {
        let object = try JSONSerialization.jsonObject(with: data)
        if usesOfficialAPI {
            guard let root = object as? [String: Any],
                  let payload = root["data"] as? [String: Any],
                  let translations = payload["translations"] as? [[String: Any]],
                  let first = translations.first,
                  let text = first["translatedText"] as? String else {
                throw TranslationEngineError.malformedResponse
            }
            guard !text.isEmpty else { throw TranslationEngineError.emptyResult }
            return TranslationOutput(text: text, detectedSource: first["detectedSourceLanguage"] as? String)
        }
        guard let root = object as? [Any], let segments = root.first as? [Any] else {
            throw TranslationEngineError.malformedResponse
        }
        let text = segments
            .compactMap { ($0 as? [Any])?.first as? String }
            .joined()
        guard !text.isEmpty else { throw TranslationEngineError.emptyResult }
        let detected = root.count > 2 ? root[2] as? String : nil
        return TranslationOutput(text: text, detectedSource: detected)
    }

    /// application/x-www-form-urlencoded:只保留 RFC 3986 unreserved,其余一律百分号编码
    /// (`+`、`&`、`=` 必须转义,否则被当成分隔符)。
    static func formEncode(_ string: String) -> String {
        // 注意不能用 .alphanumerics:它含中日韩等非 ASCII 字母,会原样漏进表单体
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }
}
