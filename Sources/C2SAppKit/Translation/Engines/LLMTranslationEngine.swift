import Foundation

/// OpenAI 兼容 chat/completions(OpenAI、DeepSeek、OpenRouter、Ollama、LM Studio…):
/// - base URL 可填到 `/v1` 也可填完整 `/chat/completions`,都能拼对;
/// - key 可空(本地 Ollama / LM Studio 不需要);有 key 走 `Authorization: Bearer`;
/// - prompt 模板可编辑,`{text}` / `{target_language}` 占位;模板漏了 `{text}` 就把原文追加在末尾;
/// - 推理模型会把思考过程包在 `<think>…</think>` 里输出,只取其后的正文。
struct LLMTranslationEngine: HTTPTranslationEngine {
    let kind: TranslationEngineKind = .llm
    var baseURL: String
    var apiKey: String
    var model: String
    var promptTemplate: String
    var transport: HTTPTransport = URLSessionTransport.shared

    static let defaultBaseURL = "https://api.openai.com/v1"
    static let defaultModel = "gpt-4o-mini"
    static let defaultPrompt = """
    Translate the following text into {target_language}. Keep the original meaning, tone and formatting \
    (line breaks, lists, code, numbers, names). Output only the translation, with no explanations, \
    notes or quotation marks.

    {text}
    """

    static func chatCompletionsURL(base: String) -> URL? {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { trimmed = defaultBaseURL }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.hasSuffix("/chat/completions") { trimmed += "/chat/completions" }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    static func renderPrompt(template: String, text: String, targetLanguage: String) -> String {
        let base = template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultPrompt : template
        var prompt = base.replacingOccurrences(of: "{target_language}", with: targetLanguage)
        if prompt.contains("{text}") {
            prompt = prompt.replacingOccurrences(of: "{text}", with: text)
        } else {
            prompt += "\n\n" + text
        }
        return prompt
    }

    func makeRequest(_ request: TranslationRequest) throws -> URLRequest {
        let prompt = Self.renderPrompt(template: promptTemplate, text: request.text,
                                       targetLanguage: LanguageCodes.englishName(request.target))
        return try makePromptRequest(prompt: prompt)
    }

    /// 执行任意已展开的一次性指令（供「解释 / 总结 / 润色 / 自定义指令」复用于同一干净结果框）。
    func makePromptRequest(prompt: String) throws -> URLRequest {
        guard let url = Self.chatCompletionsURL(base: baseURL) else {
            throw TranslationEngineError.missingConfiguration("Base URL")
        }
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else { throw TranslationEngineError.missingConfiguration("Model") }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 60 // 大模型首 token 可能较慢
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = [
            "model": modelName,
            "messages": [["role": "user", "content": prompt]],
            "temperature": 0.2,
            "stream": false,
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    func runOneShotPrompt(_ prompt: String) async throws -> String {
        let urlRequest = try makePromptRequest(prompt: prompt)
        let (data, response) = try await transport.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw TranslationEngineError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TranslationEngineError.http(status: http.statusCode,
                                              message: HTTPErrorMessage.extract(from: data))
        }
        return try parse(data: data, response: http).text
    }

    func parse(data: Data, response: HTTPURLResponse) throws -> TranslationOutput {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw TranslationEngineError.malformedResponse
        }
        let raw: String
        if let content = message["content"] as? String {
            raw = content
        } else if let parts = message["content"] as? [[String: Any]] {
            // 部分兼容实现返回内容分段数组
            raw = parts.compactMap { $0["text"] as? String }.joined()
        } else {
            throw TranslationEngineError.malformedResponse
        }
        let text = Self.stripReasoning(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranslationEngineError.emptyResult }
        return TranslationOutput(text: text, detectedSource: nil)
    }

    /// 去掉推理模型的 `<think>…</think>`(只有开标签没闭合 = 还在想,视为没有正文)。
    static func stripReasoning(_ text: String) -> String {
        if let close = text.range(of: "</think>") {
            return String(text[close.upperBound...])
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<think>") { return "" }
        return text
    }
}
