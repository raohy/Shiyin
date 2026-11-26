import Foundation

/// Gemini API（design §19.2、D23）：Interactions API；store: false，不让 Google 保存会议内容
struct GeminiAPI: LLMBackend {
    let model: String
    var thinkingEffort: ThinkingEffort = .auto

    private var base: String { LLMClient.apiBase(.gemini, "https://generativelanguage.googleapis.com") }

    static func requestBody(model: String, system: String, prompt: String, format: LLMClient.OutputFormat,
                            thinkingEffort: ThinkingEffort, images: [LLMImage] = []) throws -> [String: Any] {
        let schema = try JSONSerialization.jsonObject(with: Data(format.schema.utf8))
        var body: [String: Any] = [
            "model": model,
            "system_instruction": system,
            "input": images.isEmpty ? prompt as Any : Self.input(prompt, images: images),
            "response_format": ["type": "text", "mime_type": "application/json", "schema": schema],
            "store": false,
        ]
        if thinkingEffort != .auto {
            body["generation_config"] = ["thinking_level": thinkingEffort.rawValue]
        }
        return body
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let key = try Keychain.read("gemini"), !key.isEmpty else { throw LLMError.missingKey("Gemini") }
        let body = try Self.requestBody(model: model, system: system, prompt: prompt, format: format,
                                        thinkingEffort: thinkingEffort, images: images)
        var request = URLRequest(url: URL(string: base + "/v1beta/interactions")!, timeoutInterval: LLMClient.timeout)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let object = try await APIRequest.send(request, provider: "Gemini")
        let status = object["status"] as? String ?? String(localized: "未知")
        switch status {
        case "completed": break
        case "incomplete": throw LLMError.failed(String(localized: "回应不完整（可能超过长度上限）"), cause: .incomplete)
        default: throw LLMError.failed(String(localized: "Gemini 没有完成整理（status：\(status)）"))
        }
        // steps 里还有思考过程（thought），只取模型的输出
        let text = (object["steps"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "model_output" }
            .flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        guard !text.isEmpty else { throw LLMError.badOutput(String(localized: "回应里没有文字（status：\(status)）")) }
        return Data(text.utf8)
    }

    func listModels() async -> [String] {
        guard let key = Keychain.get("gemini") else { return [] }
        var request = URLRequest(url: URL(string: base + "/v1beta/models?pageSize=1000")!)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["models"] as? [[String: Any]] else { return [] }
        // 只留能整理文字的 Gemini 模型（design §19.2）：图片、语音、机器人等模型也支持 generateContent，要再依名称排除
        let excluded = ["embedding", "tts", "image", "live", "audio", "banana", "robotics", "computer-use", "transcribe",
                        "customtools", "omni"]
        return list.filter { ($0["supportedGenerationMethods"] as? [String] ?? []).contains("generateContent") }
            .compactMap { $0["name"] as? String }
            .filter { $0.hasPrefix("models/gemini-") }
            .map { String($0.dropFirst("models/".count)) }
            .filter { name in !excluded.contains { name.contains($0) } }
    }

    /// 提示词，再来每张画面的说明和图片（design §83.5）
    static func input(_ prompt: String, images: [LLMImage]) -> [[String: Any]] {
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            content.append(["type": "text", "text": image.label])
            content.append(["type": "image", "data": image.jpeg.base64EncodedString(), "mime_type": "image/jpeg"])
        }
        return content
    }
}
