import Foundation
import GRDB

/// 词汇表和群组（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 词汇表

    func glossary() throws -> [GlossaryTerm] {
        try pool.read { db in try GlossaryTerm.order(Column("id")).fetchAll(db) }
    }

    /// 转录排词汇用的文字（R124、design §98.2）：这场、同文件夹之前最近 5 场、之前最近 10 场（不算垃圾桶）
    func glossaryContext(_ meetingId: Int64) throws -> GlossaryContext {
        try pool.read { db in
            guard let meeting = try Meeting.fetchOne(db, key: meetingId) else { return GlossaryContext() }
            var context = GlossaryContext(meeting: try Self.glossaryText(db, meeting))
            let before = "deleted_at IS NULL AND id != ? AND (meeting_date < ? OR (meeting_date = ? AND id < ?))"
            let arguments: [any DatabaseValueConvertible] = [meetingId, meeting.meetingDate, meeting.meetingDate, meetingId]
            if let folderId = meeting.folderId {
                context.folder = try Meeting.fetchAll(db, sql: "SELECT * FROM meetings WHERE \(before) AND folder_id = ? ORDER BY meeting_date DESC, id DESC LIMIT 5",
                                                      arguments: StatementArguments(arguments + [folderId])).map { try Self.glossaryText(db, $0) }
            }
            context.recent = try Meeting.fetchAll(db, sql: "SELECT * FROM meetings WHERE \(before) ORDER BY meeting_date DESC, id DESC LIMIT 10",
                                                  arguments: StatementArguments(arguments)).map { try Self.glossaryText(db, $0) }
            return context
        }
    }

    /// 一场会议的标题、参加者、笔记、会议记录、参考文件和画面的字、实时和正式的逐字稿
    private static func glossaryText(_ db: Database, _ meeting: Meeting) throws -> String {
        var parts = [meeting.displayTitle, meeting.participants, meeting.userNotes, meeting.decodedNotes?.plainText ?? ""]
        for pages in try String.fetchAll(db, sql: "SELECT pages FROM documents WHERE meeting_id = ? ORDER BY id", arguments: [meeting.id]) {
            parts += (try? JSONDecoder().decode([String].self, from: Data(pages.utf8))) ?? []
        }
        parts += try String.fetchAll(db, sql: "SELECT text FROM segments WHERE meeting_id = ? ORDER BY kind, seq", arguments: [meeting.id])
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func addTerm(_ term: String) throws {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO glossary (term, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
        }
    }

    func deleteTerm(_ id: Int64) throws {
        _ = try pool.write { db in try GlossaryTerm.deleteOne(db, key: id) }
    }

    /// 一次加好几个（R94.1）：回传实际加进去的个数（已经有的跳过，不分大小写）。
    /// group 不是 nil 时新加的和已经有的词都放进这一组（R126.4、design §100.1）
    @discardableResult
    func addTerms(_ terms: [String], group: Int64? = nil) throws -> Int {
        try pool.write { db in
            var added = 0
            for term in terms {
                let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                try db.execute(sql: "INSERT OR IGNORE INTO glossary (term, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
                added += db.changesCount
                if let group {
                    try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT ?, id FROM glossary WHERE term = ?",
                                   arguments: [group, trimmed])
                }
            }
            return added
        }
    }

    /// 改一个词（R100）：改成已经有的词时合并（删掉这一个，群组关系搬到留下的那个，R126.7）
    func renameTerm(_ id: Int64, to term: String) throws {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try pool.write { db in
            if let other = try Int64.fetchOne(db, sql: "SELECT id FROM glossary WHERE term = ? AND id != ?", arguments: [trimmed, id]) {
                try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT group_id, ? FROM glossary_group_terms WHERE term_id = ? ORDER BY group_id",
                               arguments: [other, id])
                try db.execute(sql: "DELETE FROM glossary WHERE id = ?", arguments: [id])
            } else {
                try db.execute(sql: "UPDATE glossary SET term = ? WHERE id = ?", arguments: [trimmed, id])
            }
        }
    }

    /// 批量删除（R94.3）
    func deleteTerms(_ ids: [Int64]) throws {
        _ = try pool.write { db in try GlossaryTerm.deleteAll(db, keys: ids) }
    }

    // MARK: 词汇表的群组（design §100.1、R126）

    func glossaryGroups() throws -> [GlossaryGroup] {
        try pool.read { db in try GlossaryGroup.order(Column("id")).fetchAll(db) }
    }

    /// 词的 id → 它在的群组 id（照群组 id 排）
    func glossaryMemberships() throws -> [Int64: [Int64]] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT term_id, group_id FROM glossary_group_terms ORDER BY term_id, group_id")
                .reduce(into: [Int64: [Int64]]()) { $0[$1["term_id"], default: []].append($1["group_id"]) }
        }
    }

    /// 转录排序用（design §100.2）：每个词在哪些群组；自己的词照完全相同的字对，公司的词没有群组
    func glossaryGroups(of terms: [String]) throws -> [[Int64]] {
        let ids = Dictionary(try glossary().compactMap { t in t.id.map { (t.term, $0) } }, uniquingKeysWith: { a, _ in a })
        let memberships = try glossaryMemberships()
        return terms.map { ids[$0].flatMap { memberships[$0] } ?? [] }
    }

    /// 同名（不分大小写）的已经有就回传那一个
    @discardableResult
    func createGlossaryGroup(_ name: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try pool.write { db in
            if let id = try Int64.fetchOne(db, sql: "SELECT id FROM glossary_groups WHERE name = ?", arguments: [trimmed]) { return id }
            try db.execute(sql: "INSERT INTO glossary_groups (name, created_at) VALUES (?, ?)", arguments: [trimmed, Clock.now()])
            return db.lastInsertedRowID
        }
    }

    /// 跟别的群组同名（不分大小写）时合并进那一组（同 §92.2 的文件夹），回传留下的 id
    @discardableResult
    func renameGlossaryGroup(_ id: Int64, to name: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return id }
        return try pool.write { db in
            if let other = try Int64.fetchOne(db, sql: "SELECT id FROM glossary_groups WHERE name = ? AND id != ?", arguments: [trimmed, id]) {
                try db.execute(sql: "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) SELECT ?, term_id FROM glossary_group_terms WHERE group_id = ? ORDER BY term_id",
                               arguments: [other, id])
                try db.execute(sql: "DELETE FROM glossary_groups WHERE id = ?", arguments: [id])
                return other
            }
            try db.execute(sql: "UPDATE glossary_groups SET name = ? WHERE id = ?", arguments: [trimmed, id])
            return id
        }
    }

    /// 删掉群组（词不删，关系跟着删）
    func deleteGlossaryGroup(_ id: Int64) throws {
        try pool.write { db in try db.execute(sql: "DELETE FROM glossary_groups WHERE id = ?", arguments: [id]) }
    }

    /// 把词加进（on）或移出一组
    func setGroup(_ groupId: Int64, terms: [Int64], on: Bool) throws {
        try pool.write { db in
            for term in terms {
                try db.execute(sql: on ? "INSERT OR IGNORE INTO glossary_group_terms (group_id, term_id) VALUES (?, ?)"
                                       : "DELETE FROM glossary_group_terms WHERE group_id = ? AND term_id = ?", arguments: [groupId, term])
            }
        }
    }

    /// 词汇表建议（design §17.5、R14.5）：从参加者、改过名字的说话者、接受过的校正、中文会议标题里的英文词找。
    /// 已经在词汇表里、被忽略过的不建议；出现越多次排越前面
    func glossarySuggestions(limit: Int = 12) throws -> [GlossarySuggestion] {
        try pool.read { db in
            var found: [String: (term: String, source: GlossarySuggestion.Source, count: Int)] = [:]
            func add(_ raw: String, _ source: GlossarySuggestion.Source) {
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (2...40).contains(term.count) else { return }
                let key = term.lowercased()
                if let existing = found[key] { found[key]?.count = existing.count + 1 } else { found[key] = (term, source, 1) }
            }
            // 只读用得到的三栏：整笔的 Meeting 带着会议记录的 JSON，清单每次重读都会算一次建议（design §118.1）
            let meetings = try Row.fetchAll(db, sql: "SELECT title, participants, language FROM meetings WHERE deleted_at IS NULL")
                .map { Meeting(title: $0["title"], meetingDate: "", participants: $0["participants"], sourceFilename: "", language: $0["language"]) }
            for meeting in meetings { meeting.participantList.forEach { add($0, .participant) } }
            let names = try String.fetchAll(db, sql: """
                SELECT s.name FROM speakers s JOIN meetings m ON m.id = s.meeting_id WHERE m.deleted_at IS NULL
                """)
            for name in names where !Self.isDefaultSpeakerName(name) { add(name, .speaker) }
            let accepted = try String.fetchAll(db, sql: "SELECT suggestion FROM corrections WHERE status = 'accepted'")
            for term in accepted where term.contains(where: { $0.isASCII && $0.isLetter }) { add(term, .correction) }
            // 中文、日文会议标题里的英文词通常是产品名、项目名；英文会议的标题就不拆了
            let word = #/[A-Za-z][A-Za-z0-9.+\-]{2,}/#
            for meeting in meetings where !meeting.meetingLanguage.profile.spaced {
                for match in meeting.title.matches(of: word) { add(String(match.output), .title) }
            }
            let existing = Set(try String.fetchAll(db, sql: "SELECT term FROM glossary").map { $0.lowercased() })
            let dismissed = Set(try String.fetchAll(db, sql: "SELECT term FROM glossary_dismissed").map { $0.lowercased() })
            return found.filter { !existing.contains($0.key) && !dismissed.contains($0.key) }
                .values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.term < $1.term }
                .prefix(limit).map { GlossarySuggestion(term: $0.term, source: $0.source) }
        }
    }

    func dismissGlossarySuggestion(_ term: String) throws {
        try pool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO glossary_dismissed (term) VALUES (?)", arguments: [term])
        }
    }
}
