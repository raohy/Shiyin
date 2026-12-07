import Foundation
import GRDB

/// 分享会议（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 分享会议（design §99.3、R125）：名单、链接、期限以服务器为准，这里只记「这场分享过」

    func recordShare(_ meetingId: Int64, server: String, shareId: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO meeting_shares (meeting_id, server, share_id, created_at) VALUES (?, ?, ?, ?)",
                           arguments: [meetingId, server, shareId, Clock.now()])
        }
    }

    /// 这场在这台服务器分享过的（新的在前）
    func shareIds(_ meetingId: Int64, server: String) throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT share_id FROM meeting_shares WHERE meeting_id = ? AND server = ? ORDER BY created_at DESC, rowid DESC",
                                arguments: [meetingId, server])
        }
    }

    func forgetShare(server: String, shareId: String) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM meeting_shares WHERE server = ? AND share_id = ?", arguments: [server, shareId]) }
    }

    /// 导入的分享是谁分享的（显示用）
    /// 从这个分享导入、还不在垃圾桶里的会议（再导入时问要不要取代，R125.5）
    func meetingsFromShare(_ shareId: String) throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM meetings WHERE shared_id = ? AND deleted_at IS NULL ORDER BY id", arguments: [shareId])
        }
    }
}
