import Foundation

/// Anthropic API（design §8.4）：强制调用一个 tool，input_schema 就是要的格式
struct AnthropicAPI: LLMBackend {
    let model: String

    private var base: String { LLMClient.apiBase(.anthropic, "https://api.anthropic.com") }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        let request = try makeRequest(system: system, prompt: prompt, format: format, images: images, stream: false)
        return try Self.toolInput(try await APIRequest.send(request, provider: "Anthropic"))
    }

    /// 一般回应里工具输入的 JSON（一般和串流退回一般回应时共用）
    static func toolInput(_ object: [String: Any]) throws -> Data {
        guard let content = object["content"] as? [[String: Any]],
              let input = content.first(where: { $0["type"] as? String == "tool_use" })?["input"] else {
            throw LLMError.badOutput(String(localized: "回应里没有会议记录（stop_reason：\(object["stop_reason"] as? String ?? String(localized: "未知"))）"))
        }
        return try JSONSerialization.data(withJSONObject: input)
    }

    /// 边产生边显示（design §136.2）：stream 的事件里，工具输入的 JSON 一小段一小段在 input_json_delta
    func streamJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                    onStart: (Subprocess) -> Void, onPartial: @escaping @Sendable (String) -> Void) async throws -> Data {
        let request = try makeRequest(system: system, prompt: prompt, format: format, images: images, stream: true)
        var text = "", stopReason: String?
        let result = try await APIRequest.stream(request, provider: "Anthropic") { line in
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
            switch event["type"] as? String {
            case "content_block_start":
                if (event["content_block"] as? [String: Any])?["type"] as? String == "tool_use" { text = "" }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "input_json_delta",
                   let more = delta["partial_json"] as? String, !more.isEmpty {
                    text += more
                    onPartial(text)
                }
            case "message_delta":
                stopReason = (event["delta"] as? [String: Any])?["stop_reason"] as? String ?? stopReason
            case "error":
                let error = event["error"] as? [String: Any]
                let message = error?["message"] as? String ?? line
                throw LLMError.failed(String(localized: "Anthropic 回传错误：\(message)"),
                                      cause: error?["type"] as? String == "overloaded_error" ? .http529 : .httpOther)
            default:
                break
            }
        }
        // 不是串流（不会发生在 Anthropic；保险起见照一般的回应读）
        if case .response(let response) = result { return try Self.toolInput(response.object) }
        if stopReason == "max_tokens" { throw LLMError.failed(String(localized: "回应不完整（可能超过长度上限）"), cause: .incomplete) }
        guard !text.isEmpty, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any] else {
            throw LLMError.badOutput(String(localized: "回应里没有会议记录（stop_reason：\(stopReason ?? String(localized: "未知"))）"))
        }
        return Data(text.utf8)
    }

    private func makeRequest(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage], stream: Bool) throws -> URLRequest {
        guard let key = try Keychain.read("anthropic"), !key.isEmpty else { throw LLMError.missingKey("Anthropic") }
        let schema = try JSONSerialization.jsonObject(with: Data(format.schema.utf8))
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 16_000,
            "system": system,
            "messages": [["role": "user", "content": images.isEmpty ? prompt as Any : Self.content(prompt, images: images)]],
            "tools": [["name": format.toolName, "description": format.toolDescription, "input_schema": schema]],
            "tool_choice": ["type": "tool", "name": format.toolName],
        ]
        if stream { body["stream"] = true }
        var request = URLRequest(url: URL(string: base + "/v1/messages")!, timeoutInterval: LLMClient.timeout)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// 提示词，再来每张画面的说明和图片（design §83.5）
    static func content(_ prompt: String, images: [LLMImage]) -> [[String: Any]] {
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            content.append(["type": "text", "text": image.label])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.jpeg.base64EncodedString()]])
        }
        return content
    }

    func listModels() async -> [String] {
        guard let key = Keychain.get("anthropic") else { return [] }
        var request = URLRequest(url: URL(string: base + "/v1/models?limit=100")!)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }
    }
}
