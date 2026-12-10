import Foundation
import GRDB

/// 逐字稿：段落、说话者、编辑中的草稿、校正（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 逐字稿

    /// 「说话者 1」「Speaker 1」「话者 1」这种默认名称
    static func isDefaultSpeakerName(_ name: String) -> Bool {
        (try? defaultSpeakerPattern.wholeMatch(in: name)) != nil
    }

    /// 语言档里每种语言的默认说话者名称（design §41.1）：「说话者 %lld」→「说话者 \d+」，接成一个样式
    private static let defaultSpeakerPattern: Regex<AnyRegexOutput> = {
        // 中文和粤语使用简体，同时识别已经存在的繁体默认名称。
        let speakers = LanguageProfiles.all.flatMap { profile in
            let names = [profile.speaker, ChineseScript.toSimplified(profile.speaker)]
            return profile.transcription.simplified == true ? names + [ChineseScript.toTaiwan(profile.speaker)] : names
        }
        let forms = Array(Set(speakers)).sorted().map { speaker -> String in
            let parts = speaker.components(separatedBy: "%lld")
            return parts.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "\\d+")
        }
        return try! Regex("^(?:" + forms.joined(separator: "|") + ")$")
    }()

    /// 写入正式逐字稿：取代旧的正式版，并删掉实时预览（design §5.3）
    /// voices：每位说话者的声纹、说话秒数、收音（design §21.4），写进 speakers
    /// transcribedWith：用哪个引擎转录的（breeze、japanese、system，design §21.17）；导入的逐字稿不写
    func saveTranscript(_ meetingId: Int64, segments: [Segment], duration: Int, speakerCount: Int,
                        voices: [Int: SpeakerVoice] = [:], transcribedWith: String? = nil) throws {
        try pool.write { db in
            try Self.unindexSegments(db, meetingId: meetingId)
            try Segment.filter(Column("meeting_id") == meetingId).deleteAll(db)
            // 逐字稿换掉了，说话者的复原资料对不上（design §24.2）
            try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [meetingId])
            for var s in segments {
                try s.insert(db)
                try Self.indexSegment(db, meetingId: meetingId, id: s.id!, text: s.text)
            }
            // 说话者：保留已改过的名字，新的编号补上默认名字（跟着会议语言）
            let language = try Meeting.fetchOne(db, key: meetingId)?.meetingLanguage ?? .zh
            let existing = try SpeakerName.filter(Column("meeting_id") == meetingId).fetchAll(db)
            // 默认名称（任何语言的「说话者 1」）不算改过，换了会议语言后要用新语言的默认名称
            let named = Dictionary(uniqueKeysWithValues: existing.filter { !Self.isDefaultSpeakerName($0.name) }.map { ($0.idx, $0) })
            try SpeakerName.filter(Column("meeting_id") == meetingId).deleteAll(db)
            for idx in stride(from: 1, through: speakerCount, by: 1) {
                var speaker = SpeakerName(meetingId: meetingId, idx: idx,
                                          name: language.defaultSpeaker(idx))
                if let old = named[idx] {
                    speaker.name = old.name
                    speaker.nameSource = old.nameSource == "default" ? "manual" : old.nameSource
                    speaker.personId = old.personId
                    speaker.learnVoice = old.learnVoice   // 「不要用这段声音」跟著名字保留（design §104.1）
                }
                if let voice = voices[idx] {
                    speaker.embedding = Voiceprint.data(voice.embedding)
                    speaker.speechSeconds = voice.seconds
                    speaker.audioSource = voice.source
                }
                try speaker.insert(db)
            }
            if var m = try Meeting.fetchOne(db, key: meetingId) {
                m.durationSeconds = duration
                if let transcribedWith { m.transcribedWith = transcribedWith }
                m.updatedAt = Clock.now()
                try m.update(db)
            }
        }
    }

    /// 录音中的实时预览段落（kind = live）
    func appendLiveSegment(_ meetingId: Int64, start: Double, end: Double, text: String) throws {
        try appendRecordingSegment(meetingId, start: start, end: end, text: text, kind: "live")
    }

    /// 复核稿单独保存，不覆盖快稿；只有这个来源能进入会中助手。
    func appendReviewedSegment(_ meetingId: Int64, start: Double, end: Double, text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try appendRecordingSegment(meetingId, start: start, end: end, text: text, kind: "reviewed")
    }

    private func appendRecordingSegment(_ meetingId: Int64, start: Double, end: Double, text: String, kind: String) throws {
        try pool.write { db in
            let seq = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(seq), -1) + 1 FROM segments WHERE meeting_id = ? AND kind = ?",
                                       arguments: [meetingId, kind]) ?? 0
            var segment = Segment(meetingId: meetingId, seq: seq, start: start, end: end, text: text, lowConfidence: false,
                                  speaker: nil, kind: kind)
            try segment.insert(db)
        }
    }

    /// 某种工作最后一次的记录（辅助工作也算；精简逐字稿失败时要说明，R96）
    func lastJob(_ meetingId: Int64, kind: JobKind) throws -> Job? {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && Column("kind") == kind.rawValue).order(Column("id").desc).fetchOne(db)
        }
    }

    /// 精简逐字稿（R96）：段落 id → 精简后的文字（空字符串是整句都是赘字）；没产生过是空的
    func cleanLines(_ meetingId: Int64) throws -> [Int64: String] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.segment_id, c.text FROM clean_lines c JOIN segments s ON s.id = c.segment_id WHERE s.meeting_id = ?
                """, arguments: [meetingId])
            return Dictionary(uniqueKeysWithValues: rows.map { (Int64.fromDatabaseValue($0[0]) ?? 0, String.fromDatabaseValue($0[1]) ?? "") })
        }
    }

    /// 存精简逐字稿：这场会议原本的精简版整份换掉；段落已经不在（整理期间被删、重新转录）的跳过
    func saveCleanLines(_ meetingId: Int64, _ lines: [Int64: String]) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM clean_lines WHERE segment_id IN (SELECT id FROM segments WHERE meeting_id = ?)", arguments: [meetingId])
            for (id, text) in lines {
                try db.execute(sql: """
                    INSERT INTO clean_lines (segment_id, text) SELECT id, ? FROM segments WHERE id = ? AND meeting_id = ?
                    """, arguments: [text, id, meetingId])
            }
        }
    }

    func updateSegmentText(_ id: Int64, text: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, id])
            try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, id])
        }
    }

    // MARK: 编辑中的草稿（design §21.15、R20.6）

    /// key：review:<题目>、review-skip:<题目>、segment:<段落 id>
    func drafts(_ meetingId: Int64) throws -> [String: String] {
        try pool.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT key, text FROM drafts WHERE meeting_id = ?", arguments: [meetingId])
                .map { ($0["key"] as String, $0["text"] as String) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// 最近改过、key 以 prefix 开头的草稿
    func latestDraft(_ meetingId: Int64, prefix: String) throws -> (key: String, text: String)? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT key, text FROM drafts WHERE meeting_id = ? AND substr(key, 1, ?) = ? ORDER BY updated_at DESC LIMIT 1",
                             arguments: [meetingId, prefix.count, prefix]).map { ($0["key"], $0["text"]) }
        }
    }

    /// 存草稿；text 是空的就删掉
    func setDraft(_ meetingId: Int64, key: String, text: String) throws {
        try pool.write { db in
            if text.isEmpty {
                try db.execute(sql: "DELETE FROM drafts WHERE meeting_id = ? AND key = ?", arguments: [meetingId, key])
            } else {
                try db.execute(sql: """
                    INSERT INTO drafts (meeting_id, key, text, updated_at) VALUES (?, ?, ?, ?)
                    ON CONFLICT (meeting_id, key) DO UPDATE SET text = excluded.text, updated_at = excluded.updated_at
                    """, arguments: [meetingId, key, text, Clock.now()])
            }
        }
    }

    func deleteDrafts(_ meetingId: Int64, prefix: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM drafts WHERE meeting_id = ? AND substr(key, 1, ?) = ?", arguments: [meetingId, prefix.count, prefix])
        }
    }

    // MARK: 逐字稿校正（design §17.4）

    func corrections(_ meetingId: Int64) throws -> [Correction] {
        try pool.read { db in try Correction.filter(Column("meeting_id") == meetingId).order(Column("id")).fetchAll(db) }
    }

    /// 存一次校正的结果：之前还没处理的建议换成这次的，已接受、已拒绝的保留
    func saveCorrections(_ meetingId: Int64, _ items: [Correction]) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM corrections WHERE meeting_id = ? AND status = 'pending'", arguments: [meetingId])
            for var item in items { try item.insert(db) }
        }
    }

    /// 接受：改段落文字（含搜索索引）。段落之后被改过、找不到原文时回传 false
    @discardableResult
    func acceptCorrection(_ id: Int64) throws -> Bool {
        try pool.write { db in try Self.acceptCorrection(db, id) }
    }

    /// 一次接受多则（同一个词的每一处，或全部，design §21.11）：同一个交易；回传没套用的数量（段落之后改过）
    func acceptCorrections(_ ids: [Int64]) throws -> Int {
        try pool.write { db in try ids.filter { try !Self.acceptCorrection(db, $0) }.count }
    }

    private static func acceptCorrection(_ db: Database, _ id: Int64) throws -> Bool {
        guard var correction = try Correction.fetchOne(db, key: id), correction.status == "pending",
              let segment = try Segment.fetchOne(db, key: correction.segmentId),
              let text = TranscriptCorrection.apply(correction.suggestionValue, to: segment.text) else { return false }
        try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, segment.id])
        try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, segment.id])
        correction.status = "accepted"
        try correction.update(db)
        return true
    }

    /// 还原已接受的建议：改回原文，回到待确认
    @discardableResult
    func revertCorrection(_ id: Int64) throws -> Bool {
        try pool.write { db in
            guard var correction = try Correction.fetchOne(db, key: id), correction.status == "accepted",
                  let segment = try Segment.fetchOne(db, key: correction.segmentId),
                  let text = TranscriptCorrection.revert(correction.suggestionValue, in: segment.text) else { return false }
            try db.execute(sql: "UPDATE segments SET text = ? WHERE id = ?", arguments: [text, segment.id])
            try db.execute(sql: "UPDATE search SET text = ? WHERE rowid = ?", arguments: [text, segment.id])
            correction.status = "pending"
            try correction.update(db)
            return true
        }
    }

    func rejectCorrection(_ id: Int64) throws {
        try rejectCorrections([id])
    }

    func rejectCorrections(_ ids: [Int64]) throws {
        try pool.write { db in
            for id in ids {
                try db.execute(sql: "UPDATE corrections SET status = 'rejected' WHERE id = ? AND status = 'pending'", arguments: [id])
            }
        }
    }

    func speakers(_ meetingId: Int64) throws -> [SpeakerName] {
        try pool.read { db in try SpeakerName.filter(Column("meeting_id") == meetingId).order(Column("idx")).fetchAll(db) }
    }

    /// 只改名字和名字的来源，不动声纹等其他字段（design §21.1）
    func renameSpeaker(_ meetingId: Int64, idx: Int, name: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO speakers (meeting_id, idx, name, name_source) VALUES (?, ?, ?, ?)
                ON CONFLICT (meeting_id, idx) DO UPDATE SET name = excluded.name, name_source = excluded.name_source
                """, arguments: [meetingId, idx, name, Self.isDefaultSpeakerName(name) ? "default" : "manual"])
            // 改名之后不能再复原合并、改句子（复原会把名字一起换回去，跟会议记录对不上，design §24.4）
            try db.execute(sql: "DELETE FROM speaker_undo WHERE meeting_id = ?", arguments: [meetingId])
        }
    }
}
