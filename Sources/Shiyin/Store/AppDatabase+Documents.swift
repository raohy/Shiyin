import Foundation
import GRDB

/// 重点、参考文件、会议中的画面（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 重点与笔记

    // MARK: 参考文件（design §39.1、R61）

    func document(_ id: Int64) throws -> MeetingDocument? {
        try pool.read { db in try MeetingDocument.fetchOne(db, key: id) }
    }

    /// 一般的参考文件（不含会议中的画面，design §83.1）
    func documents(_ meetingId: Int64) throws -> [MeetingDocument] {
        try pool.read { db in
            try MeetingDocument.filter(Column("meeting_id") == meetingId && Column("at") == nil).order(Column("id")).fetchAll(db)
        }
    }

    // MARK: 会议中的画面（design §83.1、R109）

    /// 照时间排，同一个时间照加入的顺序
    func screens(_ meetingId: Int64) throws -> [MeetingDocument] {
        try pool.read { db in
            try MeetingDocument.filter(Column("meeting_id") == meetingId && Column("at") != nil)
                .order(Column("at"), Column("id")).fetchAll(db)
        }
    }

    /// 先插入、再用 id 填 file（documents/<id>/screen.jpg）；文字识别之后用 setScreenText 补上。
    /// 画面上的名称照时间现算（「画面 12:34」），时间改了文件名不用跟着改
    func addScreen(_ meetingId: Int64, at: Double) throws -> MeetingDocument {
        try pool.write { db in
            var screen = MeetingDocument(meetingId: meetingId, name: MeetingDocument.screenFileName, kind: DocumentKind.image.rawValue,
                                         pages: MeetingDocument.encodePages([]), ocr: true, at: max(0, at))
            try screen.insert(db)
            screen.file = "\(screen.id!)/\(MeetingDocument.screenFileName)"
            try screen.update(db)
            return screen
        }
    }

    /// 识别出的文字：写回 pages、更新搜索索引
    func setScreenText(_ id: Int64, text: String) throws {
        try pool.write { db in
            guard var screen = try MeetingDocument.fetchOne(db, key: id) else { return }
            screen.pages = MeetingDocument.encodePages(text.isEmpty ? [] : [text])
            try screen.update(db)
            try Self.indexScreen(db, screen)
        }
    }

    func setScreenTime(_ id: Int64, at: Double) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE documents SET at = ? WHERE id = ? AND at IS NOT NULL", arguments: [max(0, at), id])
        }
    }

    /// 先插入、再用 id 填 file（documents/<id>/<文件名>），同一个交易
    func addDocument(_ meetingId: Int64, name: String, kind: DocumentKind, pages: [String], ocr: Bool) throws -> MeetingDocument {
        try pool.write { db in
            var document = MeetingDocument(meetingId: meetingId, name: name, kind: kind.rawValue,
                                           pages: MeetingDocument.encodePages(pages), ocr: ocr)
            try document.insert(db)
            document.file = "\(document.id!)/\(name)"
            try document.update(db)
            return document
        }
    }

    /// 删掉一份文件，连同源文件；回传删掉的那笔
    @discardableResult
    func deleteDocument(_ id: Int64) throws -> MeetingDocument? {
        let document = try pool.write { db -> MeetingDocument? in
            guard let document = try MeetingDocument.fetchOne(db, key: id) else { return nil }
            _ = try MeetingDocument.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [Self.screenRowidBase + id])
            return document
        }
        if let document { removeDocumentFile(document.file) }
        return document
    }

    /// 只删数据库里的那一列（连搜索索引），源文件由调用的人在交易成功之后删（云端记录的套用，design §117.3）
    func deleteDocumentRow(_ id: Int64) throws -> MeetingDocument? {
        try pool.write { db -> MeetingDocument? in
            guard let document = try MeetingDocument.fetchOne(db, key: id) else { return nil }
            _ = try MeetingDocument.deleteOne(db, key: id)
            try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [Self.screenRowidBase + id])
            return document
        }
    }

    /// 源文件放在 documents/<id>/ 底下，整个文件夹删掉。标准答案的暂存数据库不碰文件（documentsRoot 是 nil）
    func removeDocumentFile(_ file: String) {
        guard let documentsRoot, let folder = file.split(separator: "/").first, Int64(folder) != nil else { return }
        try? FileManager.default.removeItem(at: documentsRoot.appendingPathComponent(String(folder), isDirectory: true))
    }

    func bookmarks(_ meetingId: Int64) throws -> [Bookmark] {
        try pool.read { db in try Bookmark.filter(Column("meeting_id") == meetingId).order(Column("time")).fetchAll(db) }
    }

    func addBookmark(_ meetingId: Int64, time: Double, label: String = "") throws {
        try pool.write { db in
            var bookmark = Bookmark(meetingId: meetingId, time: time, label: label)
            try bookmark.insert(db)
        }
    }

    func renameBookmark(_ id: Int64, label: String) throws {
        try pool.write { db in try db.execute(sql: "UPDATE bookmarks SET label = ? WHERE id = ?", arguments: [label, id]) }
    }

    func deleteBookmark(_ id: Int64) throws {
        _ = try pool.write { db in try Bookmark.deleteOne(db, key: id) }
    }

    func updateUserNotes(_ meetingId: Int64, _ text: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET user_notes = ?, updated_at = ? WHERE id = ?",
                           arguments: [text, Clock.now(), meetingId])
            try Self.index(db, meetingId: meetingId, kind: .userNotes, ref: 0, text: text)
        }
    }
}
