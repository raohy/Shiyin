import Foundation
import os

// claude / codex CLI（沿用第二版，design §8.4）。
// 工作目录是一个空的暂存文件夹：不会读到任何项目的 CLAUDE.md，用完就删

struct ClaudeCLI: LLMBackend {
    let model: String
    var thinkingEffort: ThinkingEffort = .auto

    static func buildArguments(system: String, schema: String, model: String, thinkingEffort: ThinkingEffort,
                               streaming: Bool = false) -> [String] {
        arguments(system: system, schema: schema, model: model, streamInput: streaming, partial: false,
                  effort: thinkingEffort == .auto ? nil : thinkingEffort.rawValue)
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        try await runWaitingAware(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: nil)
    }

    func streamJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                    onStart: (Subprocess) -> Void, onPartial: @escaping @Sendable (String) -> Void) async throws -> Data {
        try await runWaitingAware(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
    }

    /// 这种整理工具怎么加快（design §136.2）：用户在等（LLMUse.userWaiting）时用 Claude Code 自己那层的 --effort low，
    /// 跟模型无关（模型照设置，值怎么对应到模型由 Claude Code 决定；不支持的值它只会警告、照默认）。用户自己的设置可能是最高的思考强度
    ///（2026-12-15 用户的 Opus xhigh 一题 4 分钟还没出字）。错误提到 effort（旧版不认得这个参数）时拿掉再试一次
    nonisolated static let waitingEffort = "low"

    /// 用户指定的档位优先，仅在默认档下对交互式请求加速。
    func resolvedEffort(userWaiting: Bool) -> String? {
        if thinkingEffort != .auto { return thinkingEffort.rawValue }
        return userWaiting ? Self.waitingEffort : nil
    }

    private func runWaitingAware(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                                 onStart: (Subprocess) -> Void, onPartial: (@Sendable (String) -> Void)?) async throws -> Data {
        guard let effort = resolvedEffort(userWaiting: LLMUse.current?.userWaiting == true) else {
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
        }
        do {
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial,
                                 effort: effort)
        } catch let error as LLMError where Self.mentionsEffort(error) {
            log.info("claude rejected --effort, retrying without it")
            return try await run(system: system, prompt: prompt, format: format, images: images, onStart: onStart, onPartial: onPartial)
        }
    }

    /// 旧版不认得这个参数（「error: unknown option '--effort'」这类）：拿掉再试一次的判断，跟值、模型无关。
    /// 只看到 effort 不算：值不支持时的警告（「Unknown --effort value … using the default effort」）也会出现在错误的尾巴，
    /// 别的原因失败时不能因为它把整题再跑一次
    nonisolated static func mentionsEffort(_ error: LLMError) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("effort") && (message.contains("unknown option") || message.contains("unrecognized"))
    }

    private func run(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                     onStart: (Subprocess) -> Void, onPartial: (@Sendable (String) -> Void)?, effort: String? = nil) async throws -> Data {
        guard let exe = Paths.findTool("claude") else { throw LLMError.notInstalled("claude") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 不能加 --bare：--bare 不读 OAuth 登录信息。有画面的图片时（design §83.5）改用 stream-json：
        // stdin 一行用户消息（提示词、每张的说明和图片），最后一行一样是 result（structured_output）。
        // 边产生边显示（design §136.2）：输出用 stream-json 加 --include-partial-messages，一半的 JSON 在 input_json_delta 里
        let streamInput = !images.isEmpty
        let args = Self.arguments(system: system, schema: format.schema, model: model, streamInput: streamInput,
                                  partial: onPartial != nil, effort: effort)
        let process = Subprocess(exe, args, directory: dir)
        onStart(process)
        let input = streamInput ? try Self.streamMessage(prompt, images: images) : Data(prompt.utf8)
        let partial = OSAllocatedUnfairLock(initialState: "")
        let result = try await process.run(input: input, timeout: LLMClient.timeout, onLine: onPartial.map { onPartial in
            { line in
                guard let delta = Self.partialDelta(line) else { return }
                let text = partial.withLock { text -> String in
                    if case .text(let more) = delta { text += more } else { text = "" }
                    return text
                }
                if !text.isEmpty { onPartial(text) }
            }
        })
        let text = String(decoding: result.stdout, as: UTF8.self)
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            let detail = result.stderrTail(500)
            if LLMError.isLoginProblem(detail + text) { throw LLMError.notLoggedIn("claude") }
            if LLMError.isLimitProblem(detail + text) { throw LLMError.cliLimited(.claude, output: detail + "\n" + text) }
            throw LLMError.failed(detail.isEmpty ? String(localized: "claude 没有回传结果（结束代码 \(result.status)）") : detail,
                                  cause: .cli(result))
        }
        if (object["is_error"] as? Bool) == true || object["structured_output"] == nil {
            let message = (object["result"] as? String) ?? result.stderrTail(500)
            if LLMError.isLoginProblem(message) { throw LLMError.notLoggedIn("claude") }
            if LLMError.isLimitProblem(message) { throw LLMError.cliLimited(.claude, output: message) }
            throw LLMError.failed(String(message.prefix(500)), cause: .cliError)
        }
        return try JSONSerialization.data(withJSONObject: object["structured_output"]!)
    }

    /// claude -p 的参数：有图片时输入用 stream-json；边产生边显示（partial）或有图片时输出用 stream-json；effort 是用户在等时加的
    nonisolated static func arguments(system: String, schema: String, model: String, streamInput: Bool, partial: Bool, effort: String?) -> [String] {
        var args = ["-p"] + (streamInput ? ["--input-format", "stream-json"] : [])
            + (streamInput || partial ? ["--output-format", "stream-json", "--verbose"] : ["--output-format", "json"])
            + (partial ? ["--include-partial-messages"] : [])
            + ["--tools", "", "--no-session-persistence", "--strict-mcp-config", "--system-prompt", system, "--json-schema", schema]
        if !model.isEmpty { args += ["--model", model] }
        if let effort { args += ["--effort", effort] }
        return args
    }

    enum PartialDelta: Equatable {
        /// 结构化输出（模型调用 StructuredOutput 工具）重新开始：重试时会再开一个
        case reset
        case text(String)
    }

    /// stream-json 的一行（--include-partial-messages，design §136.2）：工具输入的一小段 JSON；其他的行是 nil
    nonisolated static func partialDelta(_ line: String) -> PartialDelta? {
        guard line.contains("\"stream_event\""),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              object["type"] as? String == "stream_event", let event = object["event"] as? [String: Any] else { return nil }
        switch event["type"] as? String {
        case "content_block_start":
            return (event["content_block"] as? [String: Any])?["type"] as? String == "tool_use" ? .reset : nil
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "input_json_delta",
                  let text = delta["partial_json"] as? String, !text.isEmpty else { return nil }
            return .text(text)
        default:
            return nil
        }
    }

    /// stream-json 的一行用户消息：提示词，再来每张画面的说明和图片
    static func streamMessage(_ prompt: String, images: [LLMImage]) throws -> Data {
        var content: [[String: Any]] = [["type": "text", "text": prompt]]
        for image in images {
            content.append(["type": "text", "text": image.label])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.jpeg.base64EncodedString()]])
        }
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        return try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8)
    }

    func listModels() async -> [String] { [] }
}

struct CodexCLI: LLMBackend {
    let model: String
    var thinkingEffort: ThinkingEffort = .auto

    static func buildArguments(schemaPath: String, outputPath: String, model: String,
                               thinkingEffort: ThinkingEffort) -> [String] {
        var args = ["exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "--color", "never",
                    "--output-schema", schemaPath, "-o", outputPath]
        if !model.isEmpty { args += ["-m", model] }
        if thinkingEffort != .auto { args += ["-c", "model_reasoning_effort=\(thinkingEffort.rawValue)"] }
        args.append("-")
        return args
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let tool = Paths.locateTool("codex") else { throw LLMError.notInstalled("codex") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let schemaFile = dir.appendingPathComponent("schema.json")
        let output = dir.appendingPathComponent("out.json")
        try format.schema.write(to: schemaFile, atomically: true, encoding: .utf8)
        var args = Self.buildArguments(schemaPath: schemaFile.path, outputPath: output.path,
                                       model: model, thinkingEffort: thinkingEffort)
        args.removeLast() // 图片选项要放在 stdin 的 "-" 之前
        var attached = ""
        for (index, image) in images.enumerated() {
            let file = dir.appendingPathComponent("screen-\(index + 1).jpg")
            try image.jpeg.write(to: file)
            args += ["--image", file.path]
            attached += "\n[\(index + 1)] \(image.label)"
        }
        args.append("-")
        let process = Subprocess(tool.url, args, environment: tool.environment, directory: dir)
        onStart(process)
        // Codex 没有独立的系统提示词参数，放在用户提示词前面
        let result = try await process.run(input: Data((system + "\n\n" + prompt + (attached.isEmpty ? "" : "\n" + attached)).utf8),
                                           timeout: LLMClient.timeout)
        guard result.succeeded, let data = try? Data(contentsOf: output), !data.isEmpty else {
            let detail = result.stderrTail(500)
            if LLMError.isLoginProblem(detail) { throw LLMError.notLoggedIn("codex") }
            if LLMError.isLimitProblem(detail) { throw LLMError.cliLimited(.codex, output: detail) }
            // codex 把提示词（含逐字稿）照抄在 stderr 前面：有「ERROR:」开头的行就只给这些（GitHub #60）
            let errors = Self.errorLines(result.stderrTail(8000))
            if let unsupported = Self.unsupportedModel(errors ?? detail) {
                throw LLMError.notConfigured(Self.unsupportedModelAdvice(unsupported, chosen: !model.isEmpty))
            }
            let message = errors ?? (detail.isEmpty ? String(localized: "codex 没有回传结果（结束代码 \(result.status)）") : detail)
            // 桌面版附的 codex 出错：建议另外装 CLI（R55.4）
            if let app = tool.desktopApp {
                throw LLMError.failed(message + "\n" + String(localized: "这是 \(app) 附的 codex，也可以另外安装 Codex CLI（npm install -g @openai/codex）再试。"),
                                      cause: .cli(result))
            }
            throw LLMError.failed(message, cause: .cli(result))
        }
        return data
    }

    /// stderr 里「ERROR:」开头的行（一样的只留一行，同 Windows）；没有就是 nil
    nonisolated static func errorLines(_ stderr: String) -> String? {
        var seen = Set<String>()
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("ERROR:") && seen.insert($0).inserted }
        return lines.isEmpty ? nil : String(lines.joined(separator: "\n").prefix(500))
    }

    /// ChatGPT 账号登录的 Codex 不能用的模型：「The 'gpt-6.3-astra' model is not supported when using Codex with a ChatGPT account.」（GitHub #60）
    nonisolated static func unsupportedModel(_ text: String) -> String? {
        text.firstMatch(of: #/The '([^'\n]{1,80})' model is not supported when using Codex with a ChatGPT account/#).map { String($0.1) }
    }

    /// 说怎么办：没填模型时用的是 Codex 自己的默认（设置档里的 model），要填一个账号能用的
    nonisolated static func unsupportedModelAdvice(_ model: String, chosen: Bool) -> String {
        chosen
            ? String(localized: "模型 \(model) 不能用 ChatGPT 账号登录的 Codex 使用。请到设置 → 整理工具换一个模型（在终端执行 codex、输入「/model」可以看到能用的），或留空用默认。")
            : String(localized: "Codex 默认的模型 \(model) 不能用 ChatGPT 账号登录使用。请到设置 → 整理工具的「模型」填一个账号能用的模型（在终端执行 codex、输入「/model」可以看到）。")
    }

    func listModels() async -> [String] { [] }
}

/// Antigravity CLI（agy，design §F53）：非交互模式使用 --print=<prompt> 和 --json-schema
struct AgyCLI: LLMBackend {
    struct ModelOption: Equatable, Identifiable, Sendable {
        let id: String
        let displayName: String
        let efforts: [ThinkingEffort]
    }

    @MainActor static var cachedModelOptions: [ModelOption] = []

    private static let effortSuffixes: [(suffix: String, labelSuffix: String, effort: ThinkingEffort)] = [
        ("-xhigh", " (XHigh)", .xhigh),
        ("-medium", " (Medium)", .medium),
        ("-high", " (High)", .high),
        ("-low", " (Low)", .low),
        ("-max", " (Max)", .max),
    ]
    // 长提示词走 stdin，避免命令行长度限制和临时文件读取权限冲突。
    private static let maxInlinePromptBytes = 100_000
    private static let sessionSettings = #"{"toolPermission":"strict","agentMode":"","permissions":{"deny":["read_file(*)","write_file(*)","command(*)","unsandboxed(*)","read_url(*)","execute_url(*)","download_url(*)","mcp(*)"]}}"#

    let model: String
    var thinkingEffort: ThinkingEffort = .auto

    static func resolvedModelAndEffort(model: String, effort: ThinkingEffort) -> (model: String, effort: ThinkingEffort) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard effort != .auto, !trimmed.isEmpty else { return (trimmed, effort) }
        let lower = trimmed.lowercased()
        for item in effortSuffixes where lower.hasSuffix(item.suffix) {
            return (String(trimmed.dropLast(item.suffix.count)), effort)
        }
        return (trimmed, effort)
    }

    static func buildArguments(schemaPath: String, model: String, thinkingEffort: ThinkingEffort,
                               promptArgument: String) -> [String] {
        var args = ["--output-format", "json", "--disable-slash-commands", "--json-schema", schemaPath]
        let (resolvedModel, resolvedEffort) = resolvedModelAndEffort(model: model, effort: thinkingEffort)
        if !resolvedModel.isEmpty { args += ["--model", resolvedModel] }
        if resolvedEffort != .auto { args += ["--effort", resolvedEffort.rawValue] }
        args.append("--print=\(promptArgument)")
        return args
    }

    static func parseModels(_ rawOutput: String) -> [ModelOption] {
        struct Entry {
            var id: String
            var displayName: String
            var efforts: [ThinkingEffort]
        }

        var entries: [Entry] = []
        var indexById: [String: Int] = [:]

        for rawLine in rawOutput.split(whereSeparator: \.isNewline) {
            let afterCR = rawLine.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? ""
            let cleaned = afterCR
                .replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if ["Error:", "error:", "Fetching ", "Usage:"].contains(where: { cleaned.hasPrefix($0) }) { continue }

            let parts = cleaned.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard let first = parts.first else { continue }
            let rawId = String(first)
            guard let head = rawId.first, head.isASCII, head.isLetter || head.isNumber,
                  rawId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._:/".contains($0)) }),
                  !rawId.hasSuffix(":") else { continue }
            let rawName = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : rawId

            let lowerId = rawId.lowercased()
            var baseId = rawId
            var cleanName = rawName.isEmpty ? rawId : rawName
            var matchedEffort: ThinkingEffort?

            for item in effortSuffixes where lowerId.hasSuffix(item.suffix) {
                baseId = String(rawId.dropLast(item.suffix.count))
                matchedEffort = item.effort
                if cleanName.lowercased().hasSuffix(item.labelSuffix.lowercased()) {
                    cleanName = String(cleanName.dropLast(item.labelSuffix.count)).trimmingCharacters(in: .whitespaces)
                }
                if cleanName.isEmpty { cleanName = baseId }
                break
            }

            if let existing = indexById[baseId] {
                if let matchedEffort, !entries[existing].efforts.contains(matchedEffort) {
                    entries[existing].efforts.append(matchedEffort)
                }
            } else {
                indexById[baseId] = entries.count
                entries.append(Entry(id: baseId, displayName: cleanName, efforts: matchedEffort.map { [$0] } ?? []))
            }
        }

        let order = Dictionary(uniqueKeysWithValues: ThinkingEffort.orderedLevels.enumerated().map { ($1, $0) })
        return entries.map { entry in
            let sortedEfforts = entry.efforts.sorted { (order[$0] ?? Int.max) < (order[$1] ?? Int.max) }
            return ModelOption(id: entry.id, displayName: entry.displayName, efforts: sortedEfforts)
        }
    }

    static func parseJSONOutput(stdout: Data, stderrTail: String, result: SubprocessResult) throws -> Data {
        let text = String(decoding: stdout, as: UTF8.self)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let parsedObject: [String: Any]? = {
            if let data = trimmed.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
            if let line = text.split(whereSeparator: \.isNewline)
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .last(where: { $0.hasPrefix("{") }),
               let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                return obj
            }
            return nil
        }()

        guard let parsedObject else {
            let combined = stderrTail + "\n" + text
            if LLMError.isLoginProblem(combined) { throw LLMError.notLoggedIn("agy") }
            if LLMError.isLimitProblem(combined) { throw LLMError.cliLimited(.agy, output: combined) }
            throw LLMError.failed(stderrTail.isEmpty ? String(localized: "agy 没有回传结果（结束代码 \(result.status)）") : stderrTail,
                                  cause: .cli(result))
        }

        let object = (parsedObject["event"] as? String) == "result"
            ? (parsedObject["result"] as? [String: Any] ?? parsedObject) : parsedObject
        let isErrorStatus = (object["status"] as? String)?.uppercased() == "ERROR"
        let errorText = (object["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isErrorStatus || !errorText.isEmpty {
            let responseText = (object["response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = !errorText.isEmpty ? errorText : (!responseText.isEmpty ? responseText : stderrTail)
            if LLMError.isLoginProblem(message) { throw LLMError.notLoggedIn("agy") }
            if LLMError.isLimitProblem(message) { throw LLMError.cliLimited(.agy, output: message) }
            throw LLMError.failed(String(message.prefix(500)), cause: .cliError)
        }

        if let structured = object["structured_output"], !(structured is NSNull),
           JSONSerialization.isValidJSONObject(structured) {
            return try JSONSerialization.data(withJSONObject: structured)
        }

        if let response = object["response"] as? String, !response.isEmpty {
            let extracted = OpenAICompatibleAPI.extractJSON(response)
            if let data = extracted.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return data
            }
        }

        let fallbackMessage = stderrTail.isEmpty ? String(localized: "agy 回传内容不含结构化结果") : stderrTail
        throw LLMError.failed(String(fallbackMessage.prefix(500)), cause: .cliError)
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage] = [],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let tool = Paths.locateTool("agy") else { throw LLMError.notInstalled("agy") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let workspace = dir.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let schemaFile = dir.appendingPathComponent("schema.json")
        let settingsFile = dir.appendingPathComponent("settings.json")
        try format.schema.write(to: schemaFile, atomically: true, encoding: .utf8)
        try Self.sessionSettings.write(to: settingsFile, atomically: true, encoding: .utf8)

        let combined = system + "\n\n" + prompt
        var args: [String]
        var input: Data?
        if combined.utf8.count <= Self.maxInlinePromptBytes {
            args = Self.buildArguments(schemaPath: schemaFile.path, model: model,
                                      thinkingEffort: thinkingEffort, promptArgument: combined)
        } else {
            args = ["--input-format", "stream-json", "--output-format", "stream-json",
                    "--disable-slash-commands", "--json-schema", schemaFile.path]
            let selected = Self.resolvedModelAndEffort(model: model, effort: thinkingEffort)
            if !selected.model.isEmpty { args += ["--model", selected.model] }
            if selected.effort != .auto { args += ["--effort", selected.effort.rawValue] }
            let text = combined + "\n\nRespond with only a JSON object that matches this JSON schema, with no other text:\n" + format.schema
            input = try JSONSerialization.data(withJSONObject: ["event": "user", "message": ["content": text]]) + Data("\n".utf8)
        }
        if let printIndex = args.firstIndex(where: { $0.hasPrefix("--print=") }) {
            args.insert(contentsOf: ["--settings", settingsFile.path], at: printIndex)
        } else {
            args += ["--settings", settingsFile.path]
        }
        let process = Subprocess(tool.url, args, environment: tool.environment, directory: workspace)
        onStart(process)
        let conversation = OSAllocatedUnfairLock<String?>(initialState: nil)
        defer { if let id = conversation.withLock({ $0 }) { Self.removeConversation(id) } }
        let result = try await process.run(input: input, timeout: LLMClient.timeout, onLine: { line in
            guard let id = Self.conversationID(in: line) else { return }
            conversation.withLock { if $0 == nil { $0 = id } }
        })
        return try Self.parseJSONOutput(stdout: result.stdout, stderrTail: result.stderrTail(500), result: result)
    }

    nonisolated static func conversationID(in line: String) -> String? {
        guard line.contains("conversation_id"),
              let match = line.firstMatch(of: #/"conversation_id"\s*:\s*"([0-9A-Fa-f-]{36})"/#),
              UUID(uuidString: String(match.1)) != nil else { return nil }
        return String(match.1)
    }

    static func removeConversation(_ id: String, root: URL? = nil) {
        guard UUID(uuidString: id) != nil else { return }
        let directory = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("conversations/\(id).db"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("brain/\(id)", isDirectory: true))
    }

    @MainActor
    static func fetchModelOptions() async -> [ModelOption] {
        guard let tool = Paths.locateTool("agy") else { return [] }
        let process = Subprocess(tool.url, ["models"], environment: tool.environment,
                                 directory: FileManager.default.temporaryDirectory)
        guard let result = try? await process.run(timeout: 30), result.succeeded else { return [] }
        let parsed = parseModels(String(decoding: result.stdout, as: UTF8.self))
        if !parsed.isEmpty { cachedModelOptions = parsed }
        return parsed
    }

    func listModels() async -> [String] {
        await Self.fetchModelOptions().map(\.id)
    }
}
