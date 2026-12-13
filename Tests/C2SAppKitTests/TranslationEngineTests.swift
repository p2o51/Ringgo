import XCTest
@testable import C2SAppKit

/// 各翻译引擎的请求构造与响应解析(罐装 JSON,不走网络)。
final class TranslationEngineTests: XCTestCase {

    private let enToZh = TranslationRequest(text: "Hello & welcome = 1+1", source: "en", target: "zh-Hans")
    private let ok = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200,
                                     httpVersion: nil, headerFields: nil)!

    private func json(_ data: Data?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    // MARK: - 语言代码

    func testLanguageCodeMapping() {
        XCTAssertEqual(LanguageCodes.google("zh-Hans"), "zh-CN")
        XCTAssertEqual(LanguageCodes.google("zh-Hant-TW"), "zh-TW")
        XCTAssertEqual(LanguageCodes.google("zh-HK"), "zh-TW")
        XCTAssertEqual(LanguageCodes.google("en-GB"), "en")
        XCTAssertEqual(LanguageCodes.deeplTarget("en"), "EN-US")
        XCTAssertEqual(LanguageCodes.deeplTarget("en-GB"), "EN-GB")
        XCTAssertEqual(LanguageCodes.deeplTarget("pt"), "PT-BR")
        XCTAssertEqual(LanguageCodes.deeplTarget("pt-PT"), "PT-PT")
        XCTAssertEqual(LanguageCodes.deeplTarget("zh-Hans"), "ZH-HANS")
        XCTAssertEqual(LanguageCodes.deeplTarget("zh-Hant"), "ZH-HANT")
        XCTAssertEqual(LanguageCodes.deeplTarget("ja"), "JA")
        XCTAssertEqual(LanguageCodes.deeplSource("zh-Hant"), "ZH")
        XCTAssertEqual(LanguageCodes.normalized("zh-Hans-CN"), "zh-Hans")
        XCTAssertEqual(LanguageCodes.normalized("zh-TW"), "zh-Hant")
        XCTAssertEqual(LanguageCodes.normalized("ja-JP"), "ja")
        XCTAssertTrue(LanguageCodes.englishName("zh-Hans").contains("Chinese"))
        XCTAssertEqual(LanguageCodes.englishName("ja"), "Japanese")
    }

    // MARK: - Google 免费端点

    func testGoogleFreeRequest() throws {
        let engine = GoogleTranslateEngine(apiKey: nil)
        let request = try engine.makeRequest(enToZh)
        XCTAssertEqual(request.httpMethod, "POST")
        let comps = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.host, "translate.googleapis.com")
        XCTAssertEqual(comps.path, "/translate_a/single")
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items, ["client": "gtx", "sl": "en", "tl": "zh-CN", "dt": "t"])
        XCTAssertNil(items["q"], "原文不进 URL")
        let body = String(data: try XCTUnwrap(request.httpBody), encoding: .utf8)
        XCTAssertEqual(body, "q=Hello%20%26%20welcome%20%3D%201%2B1")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-Api-Key"))
    }

    func testGoogleFreeAutoDetectAndCJKEncoding() throws {
        let engine = GoogleTranslateEngine(apiKey: "  ")
        let request = try engine.makeRequest(TranslationRequest(text: "你好", source: nil, target: "en"))
        XCTAssertTrue(request.url!.absoluteString.contains("sl=auto"))
        XCTAssertEqual(String(data: request.httpBody!, encoding: .utf8), "q=%E4%BD%A0%E5%A5%BD",
                       "非 ASCII 必须百分号编码")
    }

    func testGoogleFreeParse() throws {
        // 2026-12 实测返回结构(截断)
        let canned = #"[[["你好世界。","Hello world. ",null,null,10],["你好吗？\n","How are you?\n",null,null,10],["第二行。","Second line.",null,null,3]],null,"en",null,null,null,0.98,[],[["en"],null,[0.98],["en"]]]"#
        let output = try GoogleTranslateEngine(apiKey: nil).parse(data: Data(canned.utf8), response: ok)
        XCTAssertEqual(output, TranslationOutput(text: "你好世界。你好吗？\n第二行。", detectedSource: "en"))
    }

    func testGoogleFreeParseRejectsGarbage() {
        let engine = GoogleTranslateEngine(apiKey: nil)
        XCTAssertThrowsError(try engine.parse(data: Data(#"{"a":1}"#.utf8), response: ok)) {
            XCTAssertEqual($0 as? TranslationEngineError, .malformedResponse)
        }
        XCTAssertThrowsError(try engine.parse(data: Data(#"[[],null,"en"]"#.utf8), response: ok)) {
            XCTAssertEqual($0 as? TranslationEngineError, .emptyResult)
        }
    }

    // MARK: - Google 官方 API

    func testGoogleOfficialRequest() throws {
        let engine = GoogleTranslateEngine(apiKey: "test-google-key")
        let request = try engine.makeRequest(enToZh)
        XCTAssertEqual(request.url?.absoluteString, "https://translation.googleapis.com/language/translate/v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Api-Key"), "test-google-key")
        XCTAssertFalse(request.url!.absoluteString.contains("key"), "key 不进 URL")
        let body = try json(request.httpBody)
        XCTAssertEqual(body["q"] as? [String], [enToZh.text])
        XCTAssertEqual(body["target"] as? String, "zh-CN")
        XCTAssertEqual(body["source"] as? String, "en")
        XCTAssertEqual(body["format"] as? String, "text")
    }

    func testGoogleOfficialParse() throws {
        let canned = #"{"data":{"translations":[{"translatedText":"你好,欢迎","detectedSourceLanguage":"en"}]}}"#
        let output = try GoogleTranslateEngine(apiKey: "k").parse(data: Data(canned.utf8), response: ok)
        XCTAssertEqual(output, TranslationOutput(text: "你好,欢迎", detectedSource: "en"))
    }

    // MARK: - DeepL

    func testDeepLEndpointByKeySuffix() {
        XCTAssertEqual(DeepLEngine.endpoint(forKey: "abc-123:fx"), DeepLEngine.freeEndpoint)
        XCTAssertEqual(DeepLEngine.endpoint(forKey: " abc-123:fx \n".trimmingCharacters(in: .newlines)), DeepLEngine.freeEndpoint)
        XCTAssertEqual(DeepLEngine.endpoint(forKey: "abc-123"), DeepLEngine.proEndpoint)
        XCTAssertEqual(DeepLEngine.freeEndpoint.host, "api-free.deepl.com")
        XCTAssertEqual(DeepLEngine.proEndpoint.host, "api.deepl.com")
    }

    func testDeepLRequest() throws {
        let request = try DeepLEngine(apiKey: "secret:fx").makeRequest(enToZh)
        XCTAssertEqual(request.url, DeepLEngine.freeEndpoint)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "DeepL-Auth-Key secret:fx")
        let body = try json(request.httpBody)
        XCTAssertEqual(body["text"] as? [String], [enToZh.text])
        XCTAssertEqual(body["target_lang"] as? String, "ZH-HANS")
        XCTAssertEqual(body["source_lang"] as? String, "EN")
    }

    func testDeepLRequiresKey() {
        XCTAssertThrowsError(try DeepLEngine(apiKey: " ").makeRequest(enToZh)) {
            XCTAssertEqual($0 as? TranslationEngineError, .missingAPIKey(.deepl))
        }
    }

    func testDeepLParse() throws {
        let canned = #"{"translations":[{"detected_source_language":"EN","text":"你好,欢迎"}]}"#
        let output = try DeepLEngine(apiKey: "k").parse(data: Data(canned.utf8), response: ok)
        XCTAssertEqual(output, TranslationOutput(text: "你好,欢迎", detectedSource: "EN"))
    }

    func testDeepLQuotaErrorThroughTransport() async {
        let transport = CannedTransport(status: 456, body: #"{"message":"Quota exceeded"}"#)
        let engine = DeepLEngine(apiKey: "k:fx", transport: transport)
        do {
            _ = try await engine.translate(enToZh)
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? TranslationEngineError, .http(status: 456, message: "Quota exceeded"))
            XCTAssertFalse((error as? LocalizedError)?.errorDescription?.contains("k:fx") ?? true, "错误信息不回显 key")
        }
        XCTAssertEqual(transport.lastRequest?.url, DeepLEngine.freeEndpoint)
    }

    // MARK: - LLM(OpenAI 兼容)

    func testLLMURLNormalization() {
        XCTAssertEqual(LLMTranslationEngine.chatCompletionsURL(base: "https://api.openai.com/v1")?.absoluteString,
                       "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(LLMTranslationEngine.chatCompletionsURL(base: "https://api.deepseek.com/v1/")?.absoluteString,
                       "https://api.deepseek.com/v1/chat/completions")
        XCTAssertEqual(LLMTranslationEngine.chatCompletionsURL(base: "http://localhost:11434/v1/chat/completions")?.absoluteString,
                       "http://localhost:11434/v1/chat/completions")
        XCTAssertEqual(LLMTranslationEngine.chatCompletionsURL(base: "")?.absoluteString,
                       "https://api.openai.com/v1/chat/completions")
        XCTAssertNil(LLMTranslationEngine.chatCompletionsURL(base: "ftp://x"))
        XCTAssertNil(LLMTranslationEngine.chatCompletionsURL(base: "not a url"))
    }

    func testLLMPromptRendering() {
        XCTAssertEqual(LLMTranslationEngine.renderPrompt(template: "To {target_language}: {text}", text: "hi",
                                                         targetLanguage: "Japanese"),
                       "To Japanese: hi")
        XCTAssertEqual(LLMTranslationEngine.renderPrompt(template: "Translate into {target_language}.", text: "hi",
                                                         targetLanguage: "Japanese"),
                       "Translate into Japanese.\n\nhi", "模板漏了 {text} → 原文追加在末尾")
        XCTAssertTrue(LLMTranslationEngine.renderPrompt(template: "  ", text: "hi", targetLanguage: "Japanese")
            .hasSuffix("hi"), "空模板退回默认模板")
    }

    func testLLMRequest() throws {
        let engine = LLMTranslationEngine(baseURL: "https://api.example.com/v1", apiKey: "sk-test",
                                          model: "gpt-test", promptTemplate: "Into {target_language}:\n{text}")
        let request = try engine.makeRequest(TranslationRequest(text: "Bonjour", source: "fr", target: "ja"))
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let body = try json(request.httpBody)
        XCTAssertEqual(body["model"] as? String, "gpt-test")
        XCTAssertEqual(body["stream"] as? Bool, false)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "user", "content": "Into Japanese:\nBonjour"]])
    }

    func testLLMRequestWithoutKeyOmitsAuthorization() throws {
        let engine = LLMTranslationEngine(baseURL: "http://localhost:11434/v1", apiKey: "",
                                          model: "qwen", promptTemplate: LLMTranslationEngine.defaultPrompt)
        let request = try engine.makeRequest(enToZh)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testLLMRequiresModel() {
        let engine = LLMTranslationEngine(baseURL: "", apiKey: "k", model: " ", promptTemplate: "")
        XCTAssertThrowsError(try engine.makeRequest(enToZh)) {
            XCTAssertEqual($0 as? TranslationEngineError, .missingConfiguration("Model"))
        }
    }

    func testLLMParse() throws {
        let engine = LLMTranslationEngine(baseURL: "", apiKey: "", model: "m", promptTemplate: "")
        let plain = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"  你好,欢迎\n"}}]}"#
        XCTAssertEqual(try engine.parse(data: Data(plain.utf8), response: ok).text, "你好,欢迎")
        let reasoning = #"{"choices":[{"message":{"content":"<think>用户要翻译…</think>\n你好"}}]}"#
        XCTAssertEqual(try engine.parse(data: Data(reasoning.utf8), response: ok).text, "你好")
        let parts = #"{"choices":[{"message":{"content":[{"type":"text","text":"你"},{"type":"text","text":"好"}]}}]}"#
        XCTAssertEqual(try engine.parse(data: Data(parts.utf8), response: ok).text, "你好")
        let thinkingOnly = #"{"choices":[{"message":{"content":"<think>还在想"}}]}"#
        XCTAssertThrowsError(try engine.parse(data: Data(thinkingOnly.utf8), response: ok)) {
            XCTAssertEqual($0 as? TranslationEngineError, .emptyResult)
        }
    }

    func testLLMErrorMessageExtraction() async {
        let transport = CannedTransport(status: 401, body: #"{"error":{"message":"Incorrect API key provided","type":"invalid_request_error"}}"#)
        let engine = LLMTranslationEngine(baseURL: "", apiKey: "sk-x", model: "m", promptTemplate: "", transport: transport)
        do {
            _ = try await engine.translate(enToZh)
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? TranslationEngineError, .http(status: 401, message: "Incorrect API key provided"))
        }
    }

    func testSuccessfulRoundTripThroughTransport() async throws {
        let transport = CannedTransport(status: 200, body: #"[[["早上好","Good morning",null,null,3]],null,"en"]"#)
        let engine = GoogleTranslateEngine(apiKey: nil, transport: transport)
        let output = try await engine.translate(TranslationRequest(text: "Good morning", source: nil, target: "zh-Hans"))
        XCTAssertEqual(output.text, "早上好")
        XCTAssertEqual(transport.lastRequest?.url?.host, "translate.googleapis.com")
    }

    func testHTMLErrorBodyIsNotEchoed() {
        XCTAssertNil(HTTPErrorMessage.extract(from: Data("<html><body>502</body></html>".utf8)))
        XCTAssertEqual(HTTPErrorMessage.extract(from: Data("Too many requests".utf8)), "Too many requests")
    }
}

/// 罐装响应的传输层替身(记录最后一次请求)。
final class CannedTransport: HTTPTransport, @unchecked Sendable {
    let status: Int
    let body: Data
    private(set) var lastRequest: URLRequest?

    init(status: Int, body: String) {
        self.status = status
        self.body = Data(body.utf8)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}

final class TranslationErrorMessageTests: XCTestCase {
    func testNetworkErrorsReadLikePeople() {
        let offline = TranslationEngineError.userMessage(for: URLError(.notConnectedToInternet))
        XCTAssertFalse(offline.contains("NSURLErrorDomain"))
        XCTAssertFalse(offline.contains("-1009"))
        XCTAssertNotEqual(offline, TranslationEngineError.userMessage(for: URLError(.cannotConnectToHost)))
        XCTAssertFalse(TranslationEngineError.userMessage(for: URLError(.timedOut)).contains("NSURLErrorDomain"))
    }

    func testSettingsErrorsOfferSettings() {
        XCTAssertTrue(TranslationEngineError.needsSettings(TranslationEngineError.missingAPIKey(.deepl)))
        XCTAssertTrue(TranslationEngineError.needsSettings(TranslationEngineError.http(status: 401, message: nil)))
        XCTAssertFalse(TranslationEngineError.needsSettings(TranslationEngineError.http(status: 500, message: nil)))
        XCTAssertFalse(TranslationEngineError.needsSettings(URLError(.notConnectedToInternet)))
    }
}
