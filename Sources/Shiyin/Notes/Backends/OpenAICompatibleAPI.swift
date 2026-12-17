import Foundation

/// OpenAI 兼容 API（design §19.3、D24）：Groq、OpenRouter、Ollama、LM Studio 等。
/// 用 Chat Completions；模型不支持 json_schema 时退回 JSON 模式
struct OpenAICompatibleAPI: LLMBackend {
    static let baseURLKey = "openaiCompatibleBaseURL"
    /// 设置页「常用」菜单
    static let presets: [(name: String, url: String)] = [
        ("Groq", "https://api.groq.com/openai/v1"),
        ("OpenRouter", "https://openrouter.ai/api/v1"),
        ("Ollama", "http://localhost:11434/v1"),
        ("LM Studio", "http://localhost:1234/v1"),
    ]

    let model: String
    let baseURL: String
    /// 企业服务器（design §36.3）：key 换成登录拿到的 access token、模型可以留空（服务器用公司设置的默认模型）、错误消息里的名称
    var key: (@MainActor () async throws -> String?)? = nil
    var requiresModel = true
    var name: String? = nil
    /// 企业服务器自己挡下的（额度、暂停、格式）只显示服务器的消息（R51.6）
    var plainServerErrors = false
    /// 拾音云端：连接、服务器的问题用中性的说法（R164、design §109.8）；公司的服务器照旧
    private var cloudNeutral: Bool { plainServerErrors && EnterpriseServer.isCloud }
    /// 企业服务器用不跟着转址的连接（design §36.2、D126）
    var session: URLSession = .shared
    /// 每次送出时另外带的标头（拾音云端的工作区，design §109.2）
    var extraHeaders: (@MainActor () -> [String: String])? = nil

    /// 设置里的网址；DEBUG 建置可以用 llmurl 取代
    @MainActor
    static var savedBaseURL: String {
        LLMClient.apiBase(.openaiCompatible, UserDefaults.standard.string(forKey: baseURLKey) ?? "")
    }

    /// 整理过的网址：只接受 http、https；去掉结尾的「/」和用户多贴的「/chat/completions」
    static func normalized(_ text: String) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/chat/completions") { s.removeLast("/chat/completions".count) }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        return url
    }

    /// 主机是这台 Mac：内容不会离开电脑（隐私说明用，design §19.3）
    static func isLocal(_ url: URL) -> Bool {
        let host = (url.host(percentEncoded: false) ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return ["localhost", "127.0.0.1", "::1"].contains(host)
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        try await run(system: system, prompt: prompt, format: format, images: images, onPartial: nil)
    }

    /// 边产生边显示（design §136.2）：带 stream，回应是 event-stream 时 choices[0].delta.content 接起来；
    /// 服务器不支持串流、直接回 JSON 时照一般的回应读。企业服务器（EnterpriseAPI）在服务器的 info 说支持时才用（R161.9）
    func streamJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                    onStart: (Subprocess) -> Void, onPartial: @escaping @Sendable (String) -> Void) async throws -> Data {
        try await run(system: system, prompt: prompt, format: format, images: images, onPartial: onPartial)
    }

    private func run(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                     onPartial: (@Sendable (String) -> Void)?) async throws -> Data {
        guard !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.notConfigured(String(localized: "还没有填 OpenAI 兼容 API 的网址，请到设置 → 整理工具填写"))
        }
        guard let base = Self.normalized(baseURL) else {
            throw LLMError.notConfigured(String(localized: "OpenAI 兼容 API 的网址不对，要以 http:// 或 https:// 开头"))
        }
        guard !model.isEmpty || !requiresModel else {
            throw LLMError.notConfigured(String(localized: "还没有填 OpenAI 兼容 API 的模型名称，请到设置 → 整理工具填写"))
        }
        let provider = name ?? base.host(percentEncoded: false) ?? "OpenAI 兼容 API"   // l10n-skip
        let schema = try JSONSerialization.jsonObject(with: Data(format.schema.utf8))
        let strict: [String: Any] = ["type": "json_schema",
                                     "json_schema": ["name": format.toolName, "schema": schema, "strict": true]]
        var completion = try await complete(base, provider: provider, system: system, prompt: prompt, images: images, responseFormat: strict,
                                            onPartial: onPartial)
        if case .response(let rejected) = completion, Self.rejectsSchema(rejected) {
            // 模型不支持 json_schema：改用 JSON 模式，schema 放进系统提示词（D24）
            let fallback = system + "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n"  // l10n-skip
                + format.schema
            completion = try await complete(base, provider: provider, system: fallback, prompt: prompt, images: images,
                                            responseFormat: ["type": "json_object"], onPartial: onPartial)
        }
        let response: APIRequest.Response
        switch completion {
        case .response(let r): response = r
        case .streamed(let text, let finish):
            if finish == "length" { throw LLMError.failed(String(localized: "回应不完整（可能超过长度上限）"), cause: .incomplete) }
            guard !text.isEmpty else {
                throw LLMError.badOutput(String(localized: "回应里没有文字（status：\(finish ?? String(localized: "未知"))）"))
            }
            let json = Self.extractJSON(text)
            guard (try? JSONSerialization.jsonObject(with: Data(json.utf8))) is [String: Any] else {
                throw LLMError.badOutput(String(localized: "回应不是 JSON。") + (cloudNeutral ? "" : LLMProvider.openaiCompatible.badOutputHint))
            }
            return Data(json.utf8)
        }
        guard response.status == 200 else {
            // 服务器带 kind 的消息照用（拾音云端那边也是中性的说法）
            if plainServerErrors, let error = APIRequest.serverError(response) { throw error }
            // 拾音云端没有 kind 的错误（经过的代理、Cloudflare 回的）：中性的说法，不带 HTTP 代码和原文（R164）。
            // 401 是登录失效（EnterpriseAPI 换 token 再送）；403 没有 kind 是代理挡下的，不是账号的问题
            if cloudNeutral {
                log.info("cloud llm request failed: HTTP \(response.status, privacy: .public)")
                switch response.status {
                case 401: throw LLMError.rejected(EnterpriseServer.Failure.loginExpired.text(cloud: true))
                case 429: throw LLMError.limited(EnterpriseServer.cloudBusy)
                default: throw LLMError.failed(EnterpriseServer.cloudFallback(response.status), cause: .http(response.status))
                }
            }
            throw APIRequest.error(response, provider: provider)
        }
        let choice = (response.object["choices"] as? [[String: Any]])?.first
        let finish = choice?["finish_reason"] as? String
        if finish == "length" { throw LLMError.failed(String(localized: "回应不完整（可能超过长度上限）"), cause: .incomplete) }
        guard let text = (choice?["message"] as? [String: Any])?["content"] as? String, !text.isEmpty else {
            throw LLMError.badOutput(String(localized: "回应里没有文字（status：\(finish ?? String(localized: "未知"))）"))
        }
        let json = Self.extractJSON(text)
        guard (try? JSONSerialization.jsonObject(with: Data(json.utf8))) is [String: Any] else {
            throw LLMError.badOutput(String(localized: "回应不是 JSON。") + (cloudNeutral ? "" : LLMProvider.openaiCompatible.badOutputHint))
        }
        return Data(json.utf8)
    }

    func listModels() async -> [String] {
        guard let base = Self.normalized(baseURL) else { return [] }
        var request = URLRequest(url: base.appendingPathComponent("models"), timeoutInterval: 15)
        // 有存 key 却读不到（macOS 没允许）时不送出：不带 key 送出只会换来看不懂的错误（design §22.1）
        let key: String?
        do { key = try await currentKey() } catch { return [] }
        if let key, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, _) = try? await session.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    private enum Completion {
        case response(APIRequest.Response)
        /// event-stream 接起来的内容和最后的 finish_reason
        case streamed(String, finish: String?)
    }

    private func complete(_ base: URL, provider: String, system: String, prompt: String, images: [LLMImage],
                          responseFormat: [String: Any], onPartial: (@Sendable (String) -> Void)?) async throws -> Completion {
        // 会议中的画面（design §83.5）：提示词，再来每张的说明和图片（data URL）
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            content.append(["type": "text", "text": image.label])
            content.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + image.jpeg.base64EncodedString()]])
        }
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": images.isEmpty ? prompt as Any : content]],
            "response_format": responseFormat,
        ]
        if onPartial != nil { body["stream"] = true }
        var request = URLRequest(url: base.appendingPathComponent("chat/completions"), timeoutInterval: LLMClient.timeout)
        request.httpMethod = "POST"
        if let key = try await currentKey(), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if self.key != nil { EnterpriseServer.addLanguage(&request) }
        if let extraHeaders { for (name, value) in await extraHeaders() { request.setValue(value, forHTTPHeaderField: name) } }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            guard let onPartial else {
                return .response(try await APIRequest.fetch(request, provider: provider, session: session, busyRetries: plainServerErrors ? 1 : nil))
            }
            return try await stream(request, provider: provider, onPartial: onPartial)
        } catch LLMError.unreachable(let detail) where cloudNeutral {
            // 拾音云端连不上：中性的说法，系统的错误只进 log（R164）
            log.info("cloud llm request unreachable: \(detail, privacy: .public)")
            throw LLMError.unreachable(EnterpriseServer.cloudBusy)
        }
    }

    private func stream(_ request: URLRequest, provider: String, onPartial: @escaping @Sendable (String) -> Void) async throws -> Completion {
        var text = "", finish: String?
        let result = try await APIRequest.stream(request, provider: provider, session: session, allowErrors: true,
                                                 busyRetries: plainServerErrors ? 1 : nil) { line in
            guard line != "[DONE]", let chunk = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
            if let error = chunk["error"] as? [String: Any] {
                // 公司的服务器、拾音云端自己的错误（有 kind，design §36.2）：只显示服务器的消息（R51.6）
                if plainServerErrors, error["kind"] is String, let message = error["message"] as? String, !message.isEmpty {
                    throw LLMError.failed(message, cause: .httpOther)
                }
                // 拾音云端没有 kind 的错误事件：中性的说法（R164）
                if cloudNeutral { throw LLMError.failed(EnterpriseServer.cloudBusy, cause: .httpOther) }
                throw LLMError.failed(String(localized: "\(provider) 回传错误：\(error["message"] as? String ?? line)"), cause: .httpOther)
            }
            guard let choice = (chunk["choices"] as? [[String: Any]])?.first else { return }
            if let more = (choice["delta"] as? [String: Any])?["content"] as? String, !more.isEmpty {
                text += more
                onPartial(text)
            }
            if let reason = choice["finish_reason"] as? String { finish = reason }
        }
        switch result {
        case .streamed: return .streamed(text, finish: finish)
        case .response(let response): return .response(response)
        }
    }

    private func currentKey() async throws -> String? {
        if let key { return try await key() }
        return try Keychain.read("openaiCompatible")
    }

    /// 400／422 而且错误消息提到 response_format、json_schema 或 schema：模型不支持 JSON schema
    static func rejectsSchema(_ response: APIRequest.Response) -> Bool {
        guard response.status == 400 || response.status == 422 else { return false }
        let message = response.message.lowercased()
        return ["response_format", "json_schema", "schema"].contains { message.contains($0) }
    }

    /// 模型在 JSON 前后加了说明或 ```json 围栏时，取第一个「{」到最后一个「}」
    static func extractJSON(_ text: String) -> String {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return text }
        return String(text[start...end])
    }
}
