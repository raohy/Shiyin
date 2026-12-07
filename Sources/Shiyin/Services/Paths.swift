import Foundation

/// 拾音所有文件的位置（design §3）。资料一律放 SHIYIN_HOME，不放项目文件夹。
enum Paths {
    static let home: URL = {
        if let custom = ProcessInfo.processInfo.environment["SHIYIN_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        #if DEBUG
        // 测试用的复本可以把文件夹写在 Info.plist（ShiyinDebugHome）：app 内更新替换完是用 open 重新打开的，不带环境变量，
        // 不这样的话测试装好的那一份会开到正式的资料（design §112.3 的验证）
        if let fixed = Bundle.main.object(forInfoDictionaryKey: "ShiyinDebugHome") as? String, !fixed.isEmpty {
            return URL(fileURLWithPath: fixed, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shiyin", isDirectory: true)
    }()

    static var modelsDir: URL { home.appendingPathComponent("models", isDirectory: true) }
    static var backupsDir: URL { home.appendingPathComponent("backups", isDirectory: true) }
    /// 第二版留下的 Python 环境与 mlx 模型，第三版用不到（R10.5）
    static var legacyItems: [URL] {
        [home.appendingPathComponent("venv", isDirectory: true),
         home.appendingPathComponent("models/breeze-asr-25", isDirectory: true)]
    }
    static var audioDir: URL { home.appendingPathComponent("audio", isDirectory: true) }
    static var recordingDir: URL { audioDir.appendingPathComponent("recording", isDirectory: true) }
    /// 编辑会议前的录音，留 30 天（design §81.3）
    static var editsAudioDir: URL { audioDir.appendingPathComponent("edits", isDirectory: true) }
    static var database: URL { home.appendingPathComponent("shiyin.sqlite") }
    /// 会议的参考文档的源文件（design §39.1）
    static var documentsDir: URL { home.appendingPathComponent("documents", isDirectory: true) }
    /// 会议页逐字稿的翻译（design §106.6、D222）：<会议 id>-<目标语言>.json
    static var translationsDir: URL { home.appendingPathComponent("translations", isDirectory: true) }
    static var tmpDir: URL { home.appendingPathComponent("tmp", isDirectory: true) }
    static var logsDir: URL { home.appendingPathComponent("logs", isDirectory: true) }

    /// 从 Finder 开的 app 只有系统 PATH，外部工具一律在这些目录找
    static let toolDirectories: [String] = [
        "/opt/homebrew/bin", "/usr/local/bin",
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"),
        (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/antigravity/bin"),
    ]

    /// 找到的外部工具（design §37.1）
    struct ToolLocation: Equatable {
        let url: URL
        /// 接在子程序 PATH 前面的文件夹（桌面版附的 codex 的 codex-path，有 rg）
        let extraPath: [String]
        /// 桌面版附的 codex：app 的名称和位置；用户自己装的 CLI 是 nil
        let desktopApp: String?
        let appURL: URL?

        /// 子程序用的环境变量
        var environment: [String: String] { Paths.subprocessEnvironment(prependPath: extraPath) }
    }

    static func findTool(_ name: String) -> URL? { locateTool(name)?.url }

    /// 先找用户自己装的（toolDirectories），codex 找不到时再找 Codex 桌面版附的（R55.1）
    static func locateTool(_ name: String) -> ToolLocation? {
        #if DEBUG
        // -debugNoCLI YES：当成没有安装 claude、codex、agy（包括桌面版附的），在装了 CLI 的电脑上测（design §19.6）
        if ["claude", "codex", "agy"].contains(name) && UserDefaults.standard.bool(forKey: "debugNoCLI") { return nil }
        // -debugToolDirectory <文件夹>：先找这个文件夹，用假的 claude、codex 测（design §40.3）
        if let debugDir = UserDefaults.standard.string(forKey: "debugToolDirectory"), !debugDir.isEmpty {
            let path = (debugDir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) {
                return ToolLocation(url: URL(fileURLWithPath: path), extraPath: [], desktopApp: nil, appURL: nil)
            }
        }
        // -debugOnlyDesktopCLI YES：不看用户自己装的，只找桌面版附的（design §37.4）
        let skipInstalled = UserDefaults.standard.bool(forKey: "debugOnlyDesktopCLI")
        #else
        let skipInstalled = false
        #endif
        if !skipInstalled {
            for dir in toolDirectories {
                let path = (dir as NSString).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: path) {
                    return ToolLocation(url: URL(fileURLWithPath: path), extraPath: [], desktopApp: nil, appURL: nil)
                }
            }
        }
        if name == "codex", let codex = DesktopApps.codex() {
            return ToolLocation(url: codex.executable, extraPath: codex.pathDir.map { [$0.path] } ?? [],
                                desktopApp: codex.name, appURL: codex.app)
        }
        return nil
    }

    /// 子程序用的环境变量：补上工具目录到 PATH
    static func subprocessEnvironment(extra: [String: String] = [:], prependPath: [String] = []) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let current = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (prependPath + toolDirectories + [current]).joined(separator: ":")
        env.merge(extra) { _, new in new }
        return env
    }

    static func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [home, audioDir, recordingDir, tmpDir, logsDir, modelsDir, backupsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
    }

    /// 在 tmp/ 底下创建一个用完即删的文件夹
    static func makeTempDirectory() throws -> URL {
        let dir = tmpDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
