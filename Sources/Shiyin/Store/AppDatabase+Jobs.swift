import Foundation
import GRDB

/// 工作队列（AppDatabase 照功能分档，2026-12-01）
extension AppDatabase {
    // MARK: 工作

    @discardableResult
    func enqueue(_ meetingId: Int64, kind: JobKind, payload: String? = nil) throws -> Job {
        #if DEBUG
        // 启动参数 -debugFailEnqueue YES：排工作失败，验证失败时不会删掉录音（design §20.6）
        if UserDefaults.standard.bool(forKey: "debugFailEnqueue") {
            throw DatabaseError(resultCode: .SQLITE_FULL, message: "debugFailEnqueue")
        }
        #endif
        return try pool.write { db in
            var job = Job(meetingId: meetingId, kind: kind, payload: payload)
            try job.insert(db)
            return job
        }
    }

    /// 这条线排队中的工作，照拿的顺序：priority 大的先，一样的照 id（design §96.1）
    private static func queued(_ lane: JobLane) -> QueryInterfaceRequest<Job> {
        let kinds = JobKind.allCases.filter { $0.lane == lane }.map(\.rawValue)
        return Job.filter(Column("status") == JobStatus.queued.rawValue && kinds.contains(Column("kind")))
            .order(Column("priority").desc, Column("id"))
    }

    /// 取出下一个排队的工作，改成 running。模型还没下载好的语言也照样转录（先用 macOS 内置识别，design §21.17）
    func claimNext(lane: JobLane) throws -> Job? {
        // 先用读的看有没有排队的（design §118.3）：闲着的时候每条线每 2 秒来问一次，不用每次都开写入交易；
        // 背景有长的写入（重建搜索索引、存逐字稿）时读不会被挡，主线程不会卡在这里等它写完
        guard try pool.read({ try Self.queued(lane).fetchCount($0) > 0 }) else { return nil }
        return try pool.write { db in
            guard var job = try Self.queued(lane).fetchOne(db) else { return nil }
            job.status = .running
            job.startedAt = Clock.now()
            try job.update(db)
            return job
        }
    }

    /// 转录线排队中的工作（转录、压缩、重新识别说话者），照拿的顺序（design §96.1）
    func transcriptionQueue() throws -> [Job] {
        try pool.read { db in try Self.queued(.transcribe).fetchAll(db) }
    }

    /// 先转录这场（design §96.1、R122）：这几场会议排队中的转录排到转录线最前面，彼此照原本的先后；
    /// 执行中的不动。回传挑出的工作 id（新的顺序），没有排队的转录时是空的
    @discardableResult
    func prioritizeTranscription(_ meetingIds: [Int64]) throws -> [Int64] {
        let wanted = Set(meetingIds)
        return try pool.write { db in
            let queue = try Self.queued(.transcribe).fetchAll(db)
            let picked = queue.filter { $0.kind == .transcribe && wanted.contains($0.meetingId) }.compactMap(\.id)
            guard !picked.isEmpty else { return [] }
            let top = queue.map(\.priority).max() ?? 0
            for (i, id) in picked.enumerated() {
                try db.execute(sql: "UPDATE jobs SET priority = ? WHERE id = ?", arguments: [top + picked.count - i, id])
            }
            return picked
        }
    }

    /// 执行中的工作改回排队，排在所有排队中的工作前面：下次打开先跑它（design §96.1、R122.4）
    private static func requeue(_ db: Database) throws {
        let top = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(priority), 0) FROM jobs WHERE status = 'queued'") ?? 0
        try db.execute(sql: "UPDATE jobs SET status = 'queued', started_at = NULL, priority = ? WHERE status = 'running'", arguments: [top + 1])
    }

    /// errorKind：错误的种类（Error.logSummary），回报问题时用，不含内容（design §21.9）
    func finish(_ jobId: Int64, status: JobStatus, error: String? = nil, errorKind: String? = nil) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET status = ?, error = ?, error_kind = ?, finished_at = ? WHERE id = ?",
                           arguments: [status.rawValue, error, errorKind, Clock.now(), jobId])
        }
    }

    /// 工作的 payload 换掉（企业服务器的工作 id，design §36.3）
    func setJobPayload(_ jobId: Int64, _ payload: String?) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET payload = ? WHERE id = ?", arguments: [payload, jobId])
        }
    }

    /// app 启动时：上次没跑完的工作改回排队
    /// 启动时：还是 running 的工作表示上次执行时拾音意外结束（design §20.5、D26）。
    /// 意外结束累计 2 次就标成失败，不再自动重跑；不到 2 次才改回排队
    func requeueRunning() throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE jobs SET crashes = crashes + 1 WHERE status = 'running'")
            try db.execute(sql: "UPDATE jobs SET status = 'failed', error = ?, finished_at = ? WHERE status = 'running' AND crashes >= 2",
                           arguments: [String(localized: "执行这个工作时拾音意外结束了 2 次，已经停止自动重试。可以按「重试」再试一次。"), Clock.now()])
            try Self.requeue(db)
        }
    }

    /// 正常结束拾音时：执行中的工作改回排队，下次打开从头重跑，不算意外结束（design §20.5）
    func releaseRunning() throws {
        try pool.write { db in try Self.requeue(db) }
    }

    /// 取消这场会议所有排队中、执行中的工作，回传原本执行中的工作 id
    func cancelJobs(_ meetingId: Int64) throws -> [Int64] {
        try pool.write { db in
            let running = try Int64.fetchAll(db, sql: "SELECT id FROM jobs WHERE meeting_id = ? AND status = 'running'",
                                              arguments: [meetingId])
            try db.execute(sql: """
                UPDATE jobs SET status = 'cancelled', finished_at = ?
                WHERE meeting_id = ? AND status IN ('queued', 'running')
                """, arguments: [Clock.now(), meetingId])
            return running
        }
    }

    /// 这场会议有没有排队中或执行中的某种工作
    func hasActiveJob(_ meetingId: Int64, kind: JobKind) throws -> Bool {
        try pool.read { db in
            try Job.filter(Column("meeting_id") == meetingId && Column("kind") == kind.rawValue
                           && [JobStatus.queued.rawValue, JobStatus.running.rawValue].contains(Column("status"))).fetchCount(db) > 0
        }
    }

    /// 有没有某个语言的会议在排队等转录
    func hasQueuedTranscribe(language: MeetingLanguage) throws -> Bool {
        try pool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM jobs j JOIN meetings m ON m.id = j.meeting_id
                               WHERE j.status = 'queued' AND j.kind = 'transcribe' AND m.language = ?)
                """, arguments: [language.rawValue]) ?? false
        }
    }

    func jobStatus(_ jobId: Int64) throws -> JobStatus? {
        try pool.read { db in try Job.fetchOne(db, key: jobId)?.status }
    }

    func activeJobs() throws -> [Job] {
        try pool.read { db in
            try Job.filter(["queued", "running"].contains(Column("status"))).order(Column("id")).fetchAll(db)
        }
    }
}
