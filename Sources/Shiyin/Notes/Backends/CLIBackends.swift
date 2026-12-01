import Foundation
import os

// claude / codex CLI（沿用第二版，design §8.4）。
// 工作目录是一个空的暂存文件夹：不会读到任何项目的 CLAUDE.md，用完就删

struct ClaudeCLI: LLMBackend {
    let model: String
    var thinkingEffort: ThinkingEffort = .auto

    static func buildArguments(system: String, schema: String, model: String, thinkingEffort: ThinkingEffort,
                               streaming: Bool = false) -> [String] {
        // 不能加 --bare：--bare 不读 OAuth 登录信息
        var args = ["-p"] + (streaming ? ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"] : ["--output-format", "json"])
            + ["--tools", "", "--no-session-persistence", "--strict-mcp-config", "--system-prompt", system, "--json-schema", schema]
        if !model.isEmpty { args += ["--model", model] }
        if thinkingEffort != .auto { args += ["--effort", thinkingEffort.rawValue] }
        return args
    }

    func generateJSON(system: String, prompt: String, format: LLMClient.OutputFormat, images: [LLMImage],
                      onStart: (Subprocess) -> Void) async throws -> Data {
        guard let exe = Paths.findTool("claude") else { throw LLMError.notInstalled("claude") }
        let dir = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let streaming = !images.isEmpty
        let args = Self.buildArguments(system: system, schema: format.schema, model: model,
                                       thinkingEffort: thinkingEffort, streaming: streaming)
        let process = Subprocess(exe, args, directory: dir)
        onStart(process)
        let input = streaming ? try Self.streamMessage(prompt, images: images) : Data(prompt.utf8)
        let result = try await process.run(input: input, timeout: LLMClient.timeout)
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
            let message = detail.isEmpty ? String(localized: "codex 没有回传结果（结束代码 \(result.status)）") : detail
            // 桌面版附的 codex 出错：建议另外装 CLI（R55.4）
            if let app = tool.desktopApp {
                throw LLMError.failed(message + "\n" + String(localized: "这是 \(app) 附的 codex，也可以另外安装 Codex CLI（npm install -g @openai/codex）再试。"),
                                      cause: .cli(result))
            }
            throw LLMError.failed(message, cause: .cli(result))
        }
        return data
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
