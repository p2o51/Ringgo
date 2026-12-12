import Foundation

/// DeepL API v2(官方文档 developers.deepl.com):
/// - key 以 `:fx` 结尾 = DeepL API Free → `api-free.deepl.com`;否则 Pro → `api.deepl.com`;
/// - 鉴权走 `Authorization: DeepL-Auth-Key <key>` 头(DeepL 已弃用 form 里的 auth_key);
/// - JSON 体:`{"text": [...], "target_lang": "ZH-HANS", "source_lang"?: "EN"}`;
/// - 456 = 额度用完,403 = key 无效。
struct DeepLEngine: HTTPTranslationEngine {
    let kind: TranslationEngineKind = .deepl
    var apiKey: String
    var transport: HTTPTransport = URLSessionTransport.shared

    static let freeEndpoint = URL(string: "https://api-free.deepl.com/v2/translate")!
    static let proEndpoint = URL(string: "https://api.deepl.com/v2/translate")!

    static func endpoint(forKey key: String) -> URL {
        key.trimmingCharacters(in: .whitespaces).hasSuffix(":fx") ? freeEndpoint : proEndpoint
    }

    func makeRequest(_ request: TranslationRequest) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranslationEngineError.missingAPIKey(.deepl) }
        var urlRequest = URLRequest(url: Self.endpoint(forKey: key))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "text": [request.text],
            "target_lang": LanguageCodes.deeplTarget(request.target),
        ]
        if let source = request.source { body["source_lang"] = LanguageCodes.deeplSource(source) }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    func parse(data: Data, response: HTTPURLResponse) throws -> TranslationOutput {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let translations = root["translations"] as? [[String: Any]],
              let first = translations.first,
              let text = first["text"] as? String else {
            throw TranslationEngineError.malformedResponse
        }
        guard !text.isEmpty else { throw TranslationEngineError.emptyResult }
        return TranslationOutput(text: text, detectedSource: first["detected_source_language"] as? String)
    }
}
