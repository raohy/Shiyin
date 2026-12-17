import Foundation
import GRDB

/// 会议记录和版本、模板（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 会议记录

    /// 写入新的会议记录，旧的那一版存进 notes_versions（R6.7）
    /// 会议记录怎么来的，决定草稿状态和要不要留版本（design §21.3）
    enum NotesSource {
        case edit        // 手动编辑、取代、略过待确认、导入：草稿被改过就标成 2（改过的草稿）
        case draft       // 用实时逐字稿整理的草稿：notes_draft = 1，不留版本
        case generated   // 正式整理：取代没改过的草稿不留版本；取代改过的草稿留一版（原因「草稿（改过）」）
        case revised     // 校稿：在草稿上校稿，结果仍然是草稿（2）
    }

    /// 回传是否取代了用户改过的草稿（画面要提示，design §21.3）
    @discardableResult
    func saveNotes(_ meetingId: Int64, notes: MeetingNotes, by provider: String?, reason: String, source: NotesSource = .edit,
                   template: String? = nil) throws -> Bool {
        try pool.write { db in try Self.saveNotes(db, meetingId, notes: notes, by: provider, reason: reason, source: source, template: template) }
    }

    /// template：整理、草稿用的模板（design §89），记在会议上；旧的那一版带着它原本的模板存进版本记录
    @discardableResult
    static func saveNotes(_ db: Database, _ meetingId: Int64, notes: MeetingNotes, by provider: String?, reason: String,
                                  source: NotesSource = .edit, template: String? = nil) throws -> Bool {
        guard var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
        let wasDraft = m.notesDraft
        var keepVersion = true
        var versionReason = reason
        switch source {
        case .edit: if wasDraft != 0 { m.notesDraft = 2 }
        case .draft:
            keepVersion = false
            m.notesDraft = 1
        case .generated:
            if wasDraft == 1 { keepVersion = false }
            if wasDraft == 2 { versionReason = String(localized: "草稿（改过）") }
            m.notesDraft = 0
        case .revised: if wasDraft != 0 { m.notesDraft = 2 }
        }
        if keepVersion, let old = m.notes {
            var version = NotesVersion(meetingId: meetingId, notes: old, reason: versionReason, templateId: m.notesTemplate)
            try version.insert(db)
        }
        if source == .generated || source == .draft { m.notesTemplate = template }
        m.notes = notes.jsonString()
        if let provider { m.notesBy = provider }
        if !m.titleLocked && !notes.title.trimmingCharacters(in: .whitespaces).isEmpty {
            m.title = notes.title.trimmingCharacters(in: .whitespaces)
        }
        m.updatedAt = Clock.now()
        try m.update(db)
        try index(db, meetingId: meetingId, kind: .notes, ref: 0, text: notes.plainText)
        try index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
        return source == .generated && wasDraft == 2
    }

    /// 版本记录（R115、design §89）：目前的在最前面，再来由新到旧。
    /// notes_versions 的一列是「被换掉的那一版」，reason、created_at 是换掉它的那次存档，
    /// 所以每一版怎么来的、什么时候，看比它旧的那一列；最旧的一版不知道（nil）
    func notesHistory(_ meetingId: Int64) throws -> [NotesHistoryEntry] {
        try pool.read { db in
            guard let meeting = try Meeting.fetchOne(db, key: meetingId), let current = meeting.decodedNotes else { return [] }
            let rows = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db)
            var entries: [NotesHistoryEntry] = []
            for (k, row) in rows.enumerated() {
                guard let notes = try? JSONDecoder().decode(MeetingNotes.self, from: Data(row.notes.utf8)) else { continue }
                entries.append(NotesHistoryEntry(versionId: row.id, notes: notes, templateId: row.templateId,
                                                 origin: k > 0 ? rows[k - 1].reason : nil, time: k > 0 ? rows[k - 1].createdAt : nil))
            }
            entries.append(NotesHistoryEntry(versionId: nil, notes: current, templateId: meeting.notesTemplate,
                                             origin: rows.last?.reason, time: rows.last?.createdAt))
            return entries.reversed()
        }
    }

    /// 改用以前的某一版（R115.3）：目前的存成一版（原因「改用以前的版本」），那一版变成目前的记录（不删，可以再换回来）；
    /// 会议的模板换成那一版的模板（模板还在的话）。回传是否换了
    @discardableResult
    func useNotesVersion(_ meetingId: Int64, versionId: Int64) throws -> Bool {
        try pool.write { db in
            guard let version = try NotesVersion.fetchOne(db, key: versionId), version.meetingId == meetingId,
                  var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
            if let old = m.notes {
                var archived = NotesVersion(meetingId: meetingId, notes: old, reason: String(localized: "改用以前的版本"), templateId: m.notesTemplate)
                try archived.insert(db)
            }
            m.notes = version.notes
            m.notesTemplate = version.templateId
            m.notesDraft = 0
            if let template = version.templateId, try TemplateRecord.fetchOne(db, key: template) != nil { m.templateId = template }
            if !m.titleLocked, let title = m.decodedNotes?.title.trimmingCharacters(in: .whitespaces), !title.isEmpty { m.title = title }
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: meetingId, kind: .notes, ref: 0, text: m.decodedNotes?.plainText ?? "")
            try Self.index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
            return true
        }
    }

    /// 已经问过的待确认题目（design §88）：版本记录（旧到新）和目前记录的题目，去掉前后空白、去重复，最多最近的 60 题
    func askedReviewQuestions(_ meetingId: Int64) throws -> [String] {
        try pool.read { db in
            let versions = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db)
            let current = try Meeting.fetchOne(db, key: meetingId)?.decodedNotes
            var seen = Set<String>()
            var asked: [String] = []
            for notes in versions.compactMap({ try? JSONDecoder().decode(MeetingNotes.self, from: Data($0.notes.utf8)) }) + [current].compactMap({ $0 }) {
                for item in notes.reviewItems {
                    let question = item.question.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !question.isEmpty, seen.insert(MeetingNotes.questionKey(question)).inserted { asked.append(question) }
                }
            }
            return Array(asked.suffix(60))
        }
    }

    /// 复原上一版：成功回传 true
    func undoNotes(_ meetingId: Int64) throws -> Bool {
        try pool.write { db in try Self.undoNotes(db, meetingId) }
    }

    static func undoNotes(_ db: Database, _ meetingId: Int64) throws -> Bool {
        guard let version = try NotesVersion.filter(Column("meeting_id") == meetingId).order(Column("id").desc).fetchOne(db),
              var m = try Meeting.fetchOne(db, key: meetingId) else { return false }
        m.notes = version.notes
        m.notesTemplate = version.templateId
        m.notesDraft = 0   // 复原的是之前的某一版，不再当草稿自动更新
        if !m.titleLocked, let title = m.decodedNotes?.title, !title.isEmpty { m.title = title }
        m.updatedAt = Clock.now()
        try m.update(db)
        _ = try version.delete(db)
        try index(db, meetingId: meetingId, kind: .notes, ref: 0, text: m.decodedNotes?.plainText ?? "")
        try index(db, meetingId: meetingId, kind: .title, ref: 0, text: m.displayTitle)
        return true
    }

    /// 取代前先算会改到几处（R160.11、design §135.4）：比对同 replace，逐字稿看这场所有的段落（实时逐字稿的也会被改）
    func countOccurrences(_ meetingId: Int64, find: String) throws -> ReplaceResult {
        guard !find.isEmpty else { return ReplaceResult(segmentsChanged: 0, notesChanged: false) }
        return try pool.read { db in
            let segments = try Segment.filter(Column("meeting_id") == meetingId).fetchAll(db).count { $0.text.contains(find) }
            // 换成一定不一样的字：replacing 有比对到就会变
            let notes = try Meeting.fetchOne(db, key: meetingId)?.decodedNotes.map { $0.replacing(find, with: find + "\u{1}") != $0 } ?? false
            return ReplaceResult(segmentsChanged: segments, notesChanged: notes)
        }
    }

    /// 这场逐字稿每一段的字（「一起改逐字稿」的候选在内存里数，规则同 countOccurrences 的段数，R163）
    func segmentTexts(_ meetingId: Int64) throws -> [String] {
        try pool.read { db in try String.fetchAll(db, sql: "SELECT text FROM segments WHERE meeting_id = ?", arguments: [meetingId]) }
    }

    /// 全文取代：逐字稿＋会议记录（沿用第二版）
    func replace(_ meetingId: Int64, find: String, with replacement: String) throws -> ReplaceResult {
        try pool.write { db in
            var changed = 0
            for var s in try Segment.filter(Column("meeting_id") == meetingId).fetchAll(db) where s.text.contains(find) {
                s.text = s.text.replacingOccurrences(of: find, with: replacement)
                try s.update(db)
                try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [s.text, s.id])
                changed += 1
            }
            var notesChanged = false
            if let m = try Meeting.fetchOne(db, key: meetingId), let notes = m.decodedNotes {
                let updated = notes.replacing(find, with: replacement)
                if updated != notes {
                    try Self.saveNotes(db, meetingId, notes: updated, by: nil, reason: String(localized: "取代「\(find)」→「\(replacement)」"))
                    notesChanged = true
                }
            }
            return ReplaceResult(segmentsChanged: changed, notesChanged: notesChanged)
        }
    }

    /// 只略过、不需要 LLM 的待确认题目：直接从会议记录移除
    func dismissReviewItems(_ meetingId: Int64, indexes: Set<Int>) throws {
        try resolveReviewItems(meetingId, confirmed: [], dismissed: indexes)
    }

    /// 确认（是非题回答「是」）和略过的题目直接从记录移除（R41.4、design §31.3），留一个版本；两种都没有就不动
    func resolveReviewItems(_ meetingId: Int64, confirmed: Set<Int>, dismissed: Set<Int>) throws {
        let indexes = confirmed.union(dismissed)
        guard !indexes.isEmpty else { return }
        let reason = dismissed.isEmpty ? String(localized: "确认待确认")
            : confirmed.isEmpty ? String(localized: "略过待确认") : String(localized: "确认、略过待确认")
        try pool.write { db in
            guard let m = try Meeting.fetchOne(db, key: meetingId), var notes = m.decodedNotes else { return }
            notes.reviewItems = notes.reviewItems.enumerated().filter { !indexes.contains($0.offset) }.map(\.element)
            try Self.saveNotes(db, meetingId, notes: notes, by: nil, reason: reason)
        }
    }

    // MARK: 模板

    /// 内置模板依固定顺序（一般会议在最前面），自订模板接在后面依名称排序
    func templates() throws -> [TemplateRecord] {
        let order = BuiltinTemplates.all.map(\.id)
        return try pool.read { db in try TemplateRecord.fetchAll(db) }.sorted { a, b in
            switch (order.firstIndex(of: a.id), order.firstIndex(of: b.id)) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name < b.name
            }
        }
    }

    func saveTemplate(_ template: TemplateRecord) throws {
        try pool.write { db in
            var t = template
            t.updatedAt = Clock.now()
            try t.save(db)
        }
    }

    func deleteTemplate(_ id: String) throws {
        _ = try pool.write { db in try TemplateRecord.deleteOne(db, key: id) }
    }
}
