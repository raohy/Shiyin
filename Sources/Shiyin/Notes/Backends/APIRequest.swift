import Foundation

/// API 整理工具共用的 HTTP 送出与错误处理（design §8.4、§19.1）
@MainActor
enum APIRequest {
    struct Response {
        let status: Int
        let object: [String: Any]
        /// 错误回应里的消息；没有的话是回应开头的原文
        let message: String
    }

    /// 送出请求，HTTP 状态不是 200 时丢出看得懂的错误
    static func send(_ request: URLRequest, provider: String) async throws -> [String: Any] {
        let response = try await fetch(request, provider: provider)
        guard response.status == 200 else { throw error(response, provider: provider) }
        return response.object
    }

    /// 送出请求，不检查 HTTP 状态（OpenAI 兼容 API 要看错误内容决定要不要退回 JSON 模式）。
    /// 网络暂时出错时自动重试一次（design §21.14、R20.5）；服务器忙（429、5xx、529）最多重试 3 次，等得越来越久（R150、design §125.3）。
    /// 取消（Task 被取消）时丢出 CancellationError。session：企业服务器用不跟着转址的那一个（design §36.2、D126）。
    /// busyRetries：服务器忙最多重试几次；公司的服务器、拾音云端只重试一次（它们自己会重试上游的模型，app 再多送会重跑长的整理、多扣用量）
    static func fetch(_ request: URLRequest, provider: String, session: URLSession = .shared,
                      busyRetries maxBusyRetries: Int? = nil) async throws -> Response {
        let busyLimit = min(maxBusyRetries ?? retryDelays.count, retryDelays.count)
        var networkRetried = false
        var busyRetries = 0
        while true {
            let (data, response): (Data, URLResponse)
            do { (data, response) = try await session.data(for: request) }
            catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if !networkRetried, let code = (error as? URLError)?.code, retryableErrors.contains(code) {
                    networkRetried = true
                    log.info("API request retry after network error \((error as NSError).code)")
                    try await Task.sleep(for: .seconds(networkRetryDelay))
                    continue
                }
                throw LLMError.unreachable(String(localized: "连不到 \(provider)：\(error.localizedDescription)"))
            }
            let http = response as? HTTPURLResponse
            let result = parse(data, status: http?.statusCode ?? 0)
            // 429 是帐户没有额度时，等多久都不会好，不重试；服务器自己的错误（有 kind，例如额度用完）是它的答复，也不重试
            if busyRetries < busyLimit, retryableStatuses.contains(result.status), !isNoCredit(result), !hasServerKind(result) {
                // 服务器说要等更久时照它的（最多 60 秒）
                let asked = min(60, Double(http?.value(forHTTPHeaderField: "retry-after") ?? "") ?? 0)
                let wait = max(retryDelays[busyRetries], asked)
                busyRetries += 1
                log.info("API request retry \(busyRetries) after HTTP \(result.status), wait \(Int(wait))s")
                try await Task.sleep(for: .seconds(wait))
                continue
            }
            return result
        }
    }

    enum StreamResult {
        /// 回应是 event-stream，每一行 data 都交给 onData 了
        case streamed
        /// 不是 event-stream（服务器不支持串流，直接回 JSON），或调用的人要自己看的错误（allowErrors）
        case response(Response)
    }

    /// 送出要串流的请求（design §136.2）：HTTP 200 而且是 text/event-stream 时，一行一行把 `data:` 后面的字交给 onData（`[DONE]` 也交）。
    /// 不是 200 时照 fetch 的规则重试，最后丢同样的错误（allowErrors 时回 .response 给调用的人看）；200 但不是 event-stream 时读完、回 .response。
    /// 还没收到任何资料前的网络错误照 fetch 重试一次，收到之后断线丢 unreachable；取消丢 CancellationError。
    /// busyRetries 同 fetch：公司的服务器、拾音云端只重试一次（R150，服务器那边重跑会多扣用量）
    static func stream(_ request: URLRequest, provider: String, session: URLSession = .shared, allowErrors: Bool = false,
                       busyRetries maxBusyRetries: Int? = nil, onData: (String) throws -> Void) async throws -> StreamResult {
        let busyLimit = min(maxBusyRetries ?? retryDelays.count, retryDelays.count)
        var networkRetried = false
        var busyRetries = 0
        while true {
            let bytes: URLSession.AsyncBytes, response: URLResponse
            do { (bytes, response) = try await session.bytes(for: request) }
            catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if !networkRetried, let code = (error as? URLError)?.code, retryableErrors.contains(code) {
                    networkRetried = true
                    log.info("API stream retry after network error \((error as NSError).code)")
                    try await Task.sleep(for: .seconds(networkRetryDelay))
                    continue
                }
                throw LLMError.unreachable(String(localized: "连不到 \(provider)：\(error.localizedDescription)"))
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let eventStream = (http?.value(forHTTPHeaderField: "content-type") ?? "").lowercased().contains("text/event-stream")
            if status == 200 && eventStream {
                do {
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        try onData(payload)
                        // OpenAI 兼容的结束记号：交出去之后就结束，不等连接关掉（服务器、proxy 没关好连接时不会一直等到逾时）
                        if payload == "[DONE]" { break }
                    }
                } catch let error as LLMError {
                    throw error
                } catch {
                    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                    throw LLMError.unreachable(String(localized: "连不到 \(provider)：\(error.localizedDescription)"))
                }
                return .streamed
            }
            // 不是串流：读完整个回应，照 fetch 的规则处理
            var data = Data()
            do { for try await byte in bytes { data.append(byte) } }
            catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw LLMError.unreachable(String(localized: "连不到 \(provider)：\(error.localizedDescription)"))
            }
            let result = parse(data, status: status)
            if busyRetries < busyLimit, retryableStatuses.contains(result.status), !isNoCredit(result), !hasServerKind(result) {
                let asked = min(60, Double(http?.value(forHTTPHeaderField: "retry-after") ?? "") ?? 0)
                let wait = max(retryDelays[busyRetries], asked)
                busyRetries += 1
                log.info("API stream retry \(busyRetries) after HTTP \(result.status), wait \(Int(wait))s")
                try await Task.sleep(for: .seconds(wait))
                continue
            }
            if result.status != 200 && !allowErrors { throw error(result, provider: provider) }
            return .response(result)
        }
    }

    /// 服务器忙时第几次重试前等几秒（R150.1）；测试改成 0
    static var retryDelays: [Double] = [5, 15, 30]
    static var networkRetryDelay: Double = 5
    /// 529：Anthropic 的服务器重载（R150.2）
    private static let retryableStatuses: Set<Int> = [429, 500, 502, 503, 504, 529]
    private static let retryableErrors: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                                              .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]

    private static func parse(_ data: Data, status: Int) -> Response {
        let parsed = try? JSONSerialization.jsonObject(with: data)
        let object = parsed as? [String: Any] ?? [:]
        // Gemini 的 Interactions API 把错误包在数组里：[{"error": {...}}]（design §19.2）
        let errorObject = (object["error"] ?? (parsed as? [[String: Any]])?.first?["error"]) as? [String: Any]
        let message = (errorObject?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
        return Response(status: status, object: object, message: message)
    }

    /// 公司的服务器、拾音云端自己的错误（design §36.2 的 `{"error": {"kind", …}}`）：只看有没有，不做 serverError 的处理
    private static func hasServerKind(_ response: Response) -> Bool {
        (response.object["error"] as? [String: Any])?["kind"] is String
    }

    private static func isNoCredit(_ response: Response) -> Bool {
        let message = response.message.lowercased()
        return response.status == 429 && ["credit", "quota", "billing"].contains { message.contains($0) }
    }

    /// 企业服务器自己的错误（design §36.2 的 `{"error": {"kind", "message"}}`）：只用服务器的消息（R51.6）；
    /// 转送的模型回的错误没有 kind，回传 nil 照一般的写法
    static func serverError(_ response: Response) -> LLMError? {
        guard let error = response.object["error"] as? [String: Any], error["kind"] is String,
              let message = error["message"] as? String, !message.isEmpty else { return nil }
        // 云端的额度用完（design §109.4）：自己组字（用了多少、哪天重算），不是 key 的问题
        if error["kind"] as? String == "quota_exceeded" { return LLMError.quota(EnterpriseServer.Quota.parse(error).text) }
        // 不再是那个工作区的成员（design §109.2）：清掉选的工作区，EnterpriseAPI 收到 rejected 会再送一次
        if error["kind"] as? String == "workspace_forbidden" {
            EnterpriseServer.loginDefaults.removeObject(forKey: CloudService.workspaceKey)
            return LLMError.rejected(message)
        }
        switch response.status {
        case 401, 403: return LLMError.rejected(message)
        case 429: return LLMError.limited(message)
        default: return LLMError.failed(message, cause: .http(response.status))
        }
    }

    static func error(_ response: Response, provider: String) -> LLMError {
        let status = response.status
        // Gemini 的 key 错误是 HTTP 400 加上「API key not valid」
        let keyProblem = status == 401 || (status == 400 && response.message.localizedCaseInsensitiveContains("API key"))
        // 429 有两种：额度用完（等多久都不会好，要加值）、短时间内用太多
        let noCredit = isNoCredit(response)
        let hint = keyProblem ? String(localized: "（API key 错误或已失效）")
            : noCredit ? String(localized: "（帐户没有额度，要到服务的网站加值）")
            : status == 429 ? String(localized: "（超过用量限制，请稍后再试）") : ""
        let message = String(localized: "\(provider) 回传 HTTP \(status)\(hint)：\(response.message)")
        // 设置问题和用量上限分开（design §34.4）：key 错误或没权限要改设置，429 等一下或加值
        if keyProblem || status == 403 { return LLMError.rejected(message) }
        if status == 429 { return LLMError.limited(message) }
        return LLMError.failed(message, cause: .http(status))
    }
}
