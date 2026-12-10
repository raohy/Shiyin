import CryptoKit
import Foundation
import notify

/// AI 工具可以做的事（design §133.1、R158）：只能读取（默认）、可以修改、可以修改和删除
enum MCPAccess: String, CaseIterable, Sendable {
    case read, edit, delete

    /// 设置的值；没有值、不认得的值都是只能读取
    init(setting: String?) { self = MCPAccess(rawValue: setting ?? "") ?? .read }

    static let editTools = ["update_meeting_notes", "update_meeting_info", "rename_speaker", "replace_text"]
    static let deleteTools = ["delete_meeting"]

    /// 这个工具要的权限
    static func required(for tool: String) -> MCPAccess {
        deleteTools.contains(tool) ? .delete : editTools.contains(tool) ? .edit : .read
    }

    private var level: Int {
        switch self {
        case .read: 0
        case .edit: 1
        case .delete: 2
        }
    }

    func allows(_ tool: String) -> Bool { level >= Self.required(for: tool).level }

    /// 权限不够时回给 AI 的原因：请用户到设置的哪里改（中英文的选项名称都写）
    static func denied(_ tool: String) -> String {
        let place = "under \"AI 工具可以做的事 / What AI tools can do\" in Shiyin › Settings › AI Tools (AI 工具)."  // l10n-skip
        return required(for: tool) == .delete
            ? "Shiyin doesn't let AI tools delete meetings. To delete meetings, ask the user to choose \"可以修改和删除 / Can edit and delete\" " + place  // l10n-skip
            : "Shiyin only lets AI tools read meetings. To change meetings, ask the user to choose \"可以修改 / Can edit\" " + place  // l10n-skip
    }
}

/// AI 工具改了数据库，通知开着的拾音重新加载（design §133.4）。Darwin 通知的名字带着文件夹的代号：
/// 只通知用同一个 SHIYIN_HOME 的拾音（DEBUG 版用暂存文件夹时不会收到用户的）
enum MCPChangeNotice {
    /// SHIYIN_HOME 完整路径的 SHA-256 前 12 个十六进位（Windows 同）
    static func code(_ home: String) -> String {
        SHA256.hash(data: Data(home.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    static var name: String { "com.weiwei.shiyin.changed." + code(Paths.home.standardizedFileURL.path) }

    static func post() { notify_post(name) }

    /// app 启动时注册一次，收到就在主线程叫 handler
    @MainActor static func observe(_ handler: @escaping @MainActor () -> Void) {
        var token: Int32 = 0
        notify_register_dispatch(name, &token, .main) { _ in MainActor.assumeIsolated { handler() } }
    }
}
