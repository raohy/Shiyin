import Foundation
import GRDB

/// 会议：清单、建立、标题和文件夹、垃圾桶、永久删除（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 会议

    func meetingRows(trash: Bool = false) throws -> [MeetingRow] {
        try pool.read { db in
            let meetings = try Meeting
                .filter(trash ? Column("deleted_at") != nil : Column("deleted_at") == nil)
                .order(sql: "meeting_date DESC, id DESC").fetchAll(db)
            // 背景的辅助工作（压缩、逐字稿校正、猜说话者、重新识别说话者）不算会议的状态（design §21.2、§23.3）
            let auxiliary = JobKind.allCases.filter(\.isAuxiliary).map { "'\($0.rawValue)'" }.joined(separator: ", ")
            let latest = try Job.fetchAll(db, sql: "SELECT * FROM jobs WHERE id IN (SELECT MAX(id) FROM jobs WHERE kind NOT IN (\(auxiliary)) GROUP BY meeting_id)")
            let byMeeting = Dictionary(uniqueKeysWithValues: latest.map { ($0.meetingId, $0) })
            // 待确认的题数也算说话者的建议（R33.3）
            let speakerQuestions = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
                SELECT meeting_id, COUNT(*) AS n FROM speakers WHERE name_source = 'default' AND suggested_name IS NOT NULL GROUP BY meeting_id
                """).map { (Int64($0["meeting_id"] as Int64), Int($0["n"] as Int64)) })
            return meetings.map { m in
                MeetingRow(meeting: m, latestJob: byMeeting[m.id ?? 0],
                           reviewCount: (m.decodedNotes?.reviewItems.count ?? 0) + (speakerQuestions[m.id ?? 0] ?? 0))
            }
        }
    }

    /// 清单上的一列（同 meetingRows 的算法）：只改了一场的说话者、记录时换掉那一列，不用整份重读
    func meetingRow(_ id: Int64) throws -> MeetingRow? {
        try pool.read { db in
            guard let meeting = try Meeting.fetchOne(db, key: id) else { return nil }
            let auxiliary = JobKind.allCases.filter(\.isAuxiliary).map { "'\($0.rawValue)'" }.joined(separator: ", ")
            let latest = try Job.fetchOne(db, sql: "SELECT * FROM jobs WHERE meeting_id = ? AND kind NOT IN (\(auxiliary)) ORDER BY id DESC LIMIT 1",
                                          arguments: [id])
            let speakerQuestions = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM speakers WHERE meeting_id = ? AND name_source = 'default' AND suggested_name IS NOT NULL
                """, arguments: [id]) ?? 0
            return MeetingRow(meeting: meeting, latestJob: latest,
                              reviewCount: (meeting.decodedNotes?.reviewItems.count ?? 0) + speakerQuestions)
        }
    }

    func meeting(_ id: Int64) throws -> Meeting? {
        try pool.read { db in try Meeting.fetchOne(db, key: id) }
    }

    func segments(_ meetingId: Int64, kind: String = "final") throws -> [Segment] {
        try pool.read { db in
            try Segment.filter(Column("meeting_id") == meetingId && Column("kind") == kind).order(Column("seq")).fetchAll(db)
        }
    }

    /// 只读这几段（改一段文字、接受校正之后，design §21.12）
    func segments(ids: [Int64]) throws -> [Segment] {
        try pool.read { db in try Segment.filter(ids.contains(Column("id"))).fetchAll(db) }
    }

    func versionCount(_ meetingId: Int64) throws -> Int {
        try pool.read { db in try NotesVersion.filter(Column("meeting_id") == meetingId).fetchCount(db) }
    }

    func latestJob(_ meetingId: Int64) throws -> Job? {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && !JobKind.allCases.filter(\.isAuxiliary).map(\.rawValue).contains(Column("kind")))
                .order(Column("id").desc).fetchOne(db)
        }
    }

    /// 排队中、进行中的依回答修正送了哪些题目（题目文字）：前一批还在修正时可以接着送，每一批是一个工作（design §31.2、GitHub #41）
    func revisingQuestions(_ meetingId: Int64) throws -> Set<String> {
        let payloads = try pool.read { db in
            try String.fetchAll(db, sql: "SELECT payload FROM jobs WHERE meeting_id = ? AND kind = ? AND status IN (?, ?) AND payload IS NOT NULL",
                                arguments: [meetingId, JobKind.revise.rawValue, JobStatus.queued.rawValue, JobStatus.running.rawValue])
        }
        return Set(payloads.flatMap { (try? JSONDecoder().decode(RevisePayload.self, from: Data($0.utf8)))?.answers.map(\.question) ?? [] })
    }

    /// 最后一次完成的转录只做到第几秒（没人说话太久而自动停止，design §35.3）；转录了全部是 nil
    func transcribedUntil(_ meetingId: Int64) throws -> Double? {
        try pool.read { db in
            let payload = try String.fetchOne(db, sql: """
                SELECT payload FROM jobs WHERE meeting_id = ? AND kind = 'transcribe' AND status = 'done' ORDER BY id DESC LIMIT 1
                """, arguments: [meetingId])
            return payload.flatMap { try? JSONDecoder().decode(TranscribePayload.self, from: Data($0.utf8)) }?.until
        }
    }

    /// 建立会议并给定录音文件名（需要先拿到 id 才能命名，所以在同一个交易里做两步）
    func insertMeeting(_ meeting: Meeting, audioExtension: String?) throws -> Meeting {
        try pool.write { db in
            var m = meeting
            try m.insert(db)
            if let audioExtension { m.audioFile = "\(m.id!).\(audioExtension)" }
            try m.update(db)
            try Self.index(db, meetingId: m.id!, kind: .title, ref: 0, text: m.displayTitle)
            return m
        }
    }

    func updateMeeting(_ meeting: Meeting) throws {
        try pool.write { db in
            var m = meeting
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: m.id!, kind: .title, ref: 0, text: m.displayTitle)
            try Self.index(db, meetingId: m.id!, kind: .userNotes, ref: 0, text: m.userNotes)
        }
    }

    /// 移进文件夹（R9.2）；folderId 是 nil 时移出文件夹
    func setFolder(_ ids: [Int64], folderId: Int64?) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            for id in ids {
                // 自己移进、移出文件夹后不再自动放、不再建议（design §72）
                try db.execute(sql: "UPDATE meetings SET folder_id = ?, folder_decided = 1, updated_at = ? WHERE id = ?", arguments: [folderId, Clock.now(), id])
            }
        }
    }

    /// 录音中途当掉、连录音档都没有的会议（design §20.6）
    func emptyRecordingMeetings() throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM meetings WHERE source = 'recording' AND audio_file = '' AND deleted_at IS NULL")
        }
    }

    /// 永久删除（垃圾桶清除或用户确认）；参考文件的源文件一起删（design §39.1）
    func deleteMeeting(_ id: Int64) throws {
        let files = try pool.write { db -> [String] in
            let documents = try MeetingDocument.filter(Column("meeting_id") == id).fetchAll(db)
            let files = documents.map(\.file)
            // 段落、画面会跟着会议删掉（ON DELETE CASCADE），所以先删索引
            try Self.unindexSegments(db, meetingId: id)
            try Self.unindexMeeting(db, meetingId: id)
            for screen in documents where screen.isScreen {
                try db.execute(sql: "DELETE FROM search WHERE rowid = ?", arguments: [Self.screenRowidBase + screen.id!])
            }
            _ = try Meeting.deleteOne(db, key: id)
            return files
        }
        files.forEach(removeDocumentFile)
    }

    /// 从 cut 秒分成两场（R90、design §64）：开始时间 ≥ cut 的段落、标记重点搬到新的一场，时间减 cut；说话者两边各留有段落的，
    /// 只在新的一场说话的人，声纹改指新的一场。audioExtension 是切好的录音的扩展名（两场相同，原本那场的文件名跟着换，D172）。
    /// 回传新的一场（录音文件名已经给好，文件由调用的人搬）
    func splitMeeting(_ id: Int64, at cut: Double, title: String, audioExtension: String?) throws -> Meeting? {
        try pool.write { db in try Self.splitMeeting(db, id, at: cut, title: title, audioExtension: audioExtension) }
    }

    /// 同上，在调用的人的交易里（编辑会议套用时一起分，design §81.1）
    static func splitMeeting(_ db: Database, _ id: Int64, at cut: Double, title: String, audioExtension: String?) throws -> Meeting? {
        guard var original = try Meeting.fetchOne(db, key: id) else { return nil }
        // 麦克风暂停的标示（design §90.2）：分成两场后时间对不上，拿掉
        try db.execute(sql: "DELETE FROM mic_pauses WHERE meeting_id = ?", arguments: [id])
        var meeting = original
        meeting.id = nil
        meeting.sharedId = nil   // 分出来的是自己做的，再导入时「取代」不碰它（design §99.4）
        meeting.title = title
        meeting.audioFile = ""
        meeting.notes = nil
        meeting.notesBy = nil
        meeting.notesDraft = 0
        meeting.userNotes = ""
        meeting.speakerHintDismissed = false
        meeting.durationSeconds = original.durationSeconds.map { max(0, $0 - Int(cut.rounded())) }
        let started = ISO8601DateFormatter().date(from: original.createdAt) ?? Date()
        meeting.createdAt = ISO8601DateFormatter().string(from: started.addingTimeInterval(cut))
        meeting.updatedAt = Clock.now()
        try meeting.insert(db)
        let newId = meeting.id!
        if let audioExtension {
            meeting.audioFile = "\(newId).\(audioExtension)"
            try meeting.update(db)
        }
        try index(db, meetingId: newId, kind: .title, ref: 0, text: meeting.displayTitle)

        let moved = try Segment.filter(Column("meeting_id") == id && Column("start") >= cut).order(Column("seq")).fetchAll(db).compactMap(\.id)
        for (seq, segmentId) in moved.enumerated() {
            try db.execute(sql: "UPDATE segments SET meeting_id = ?, seq = ?, start = MAX(0, start - ?), end = MAX(0, end - ?) WHERE id = ?",
                           arguments: [newId, seq, cut, cut, segmentId])
        }
        for chunk in stride(from: 0, to: moved.count, by: 500).map({ Array(moved[$0..<min($0 + 500, moved.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            try db.execute(sql: "UPDATE corrections SET meeting_id = ? WHERE segment_id IN (\(marks))", arguments: StatementArguments([newId] + chunk))
            try db.execute(sql: "UPDATE search SET meeting_id = ? WHERE rowid IN (\(marks))", arguments: StatementArguments([newId] + chunk))
        }
        try db.execute(sql: "UPDATE bookmarks SET meeting_id = ?, time = MAX(0, time - ?) WHERE meeting_id = ? AND time >= ?",
                       arguments: [newId, cut, id, cut])
        // 会议中的画面（design §83.7）：切点之后的搬到新的一场（文件在 documents/<id>/，id 不变不用搬）
        try db.execute(sql: "UPDATE documents SET meeting_id = ?, at = MAX(0, at - ?) WHERE meeting_id = ? AND at IS NOT NULL AND at >= ?",
                       arguments: [newId, cut, id, cut])
        try db.execute(sql: "UPDATE search SET meeting_id = ? WHERE rowid IN (SELECT ? + id FROM documents WHERE meeting_id = ? AND at IS NOT NULL)",
                       arguments: [newId, screenRowidBase, newId])

        func speaks(_ meetingId: Int64, _ idx: Int) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM segments WHERE meeting_id = ? AND speaker = ?)", arguments: [meetingId, idx]) ?? false
        }
        for var speaker in try SpeakerName.filter(Column("meeting_id") == id).fetchAll(db) {
            if try !speaks(id, speaker.idx), try speaks(newId, speaker.idx) {
                try db.execute(sql: "UPDATE voiceprints SET meeting_id = ? WHERE meeting_id = ? AND speaker_idx = ?", arguments: [newId, id, speaker.idx])
            }
            speaker.meetingId = newId
            try speaker.insert(db)
        }
        try removeEmptySpeakers(db, meetingId: id)
        try removeEmptySpeakers(db, meetingId: newId)

        original.durationSeconds = Int(cut.rounded())
        if let audioExtension { original.audioFile = "\(id).\(audioExtension)" }
        original.updatedAt = Clock.now()
        try original.update(db)
        // 段落换了，说话者的复原对不上（design §24.2）
        try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [id])
        return meeting
    }

    /// 这场会议有没有排队中或执行中的工作（任何种类，含压缩、校正这些辅助工作）；except 的那一种不算
    func hasActiveJobs(_ meetingId: Int64, except kind: JobKind? = nil) throws -> Bool {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId
                           && [JobStatus.queued.rawValue, JobStatus.running.rawValue].contains(Column("status"))
                           && Column("kind") != kind?.rawValue).fetchCount(db) > 0
        }
    }

    /// 移到垃圾桶或还原（R9.3）
    func setTrashed(_ id: Int64, _ trashed: Bool) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET deleted_at = ? WHERE id = ?", arguments: [trashed ? Clock.now() : nil, id])
        }
    }

    func expiredTrash(olderThan days: Int) throws -> [Meeting] {
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-Double(days) * 86_400))
        return try pool.read { db in
            try Meeting.filter(Column("deleted_at") != nil && Column("deleted_at") < cutoff).fetchAll(db)
        }
    }

    /// 只改一个字段（模板、会议语言）。不要用 updateMeeting 整列写回：画面上的 Meeting 可能是旧的（例如笔记另外存过），会把别的字段盖回去
    func setTemplate(_ id: Int64, templateId: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET template_id = ?, updated_at = ? WHERE id = ?", arguments: [templateId, Clock.now(), id])
        }
    }

    func setLanguage(_ id: Int64, _ language: MeetingLanguage) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET language = ?, updated_at = ? WHERE id = ?", arguments: [language.rawValue, Clock.now(), id])
        }
    }

    /// 从网址导入的来源（R156.8）：重新下载时网址改了
    func setSourceUrl(_ id: Int64, _ url: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE meetings SET source_url = ?, updated_at = ? WHERE id = ? AND source_url != ?", arguments: [url, Clock.now(), id, url])
        }
    }

    func updateInfo(_ id: Int64, title: String, date: String, participants: String) throws {
        try pool.write { db in
            guard var m = try Meeting.fetchOne(db, key: id) else { return }
            if m.title != title { m.titleLocked = true }
            m.title = title
            m.meetingDate = date
            m.participants = participants
            m.updatedAt = Clock.now()
            try m.update(db)
            try Self.index(db, meetingId: id, kind: .title, ref: 0, text: m.displayTitle)
        }
    }
}
