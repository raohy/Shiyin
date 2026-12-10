import AppKit
import Foundation
import GRDB
import os

/// 会议记录的操作：刷新、精简版、版本记录、编辑、待确认（AppModel 照功能分档，2026-12-01）
extension AppModel {
    /// meetingId：没指定是选中的那场
    func resummarize(_ meetingId: Int64? = nil) {
        guard let id = meetingId ?? selection else { return }
        // 指定的不是正在看的那场（用拾音云端整理时登录到一半换了会议，R148.3）：画面上的状态不是它的，设置好了就直接排
        if id != selection {
            guard AppSettings.provider != .none, AppSettings.summarizerProblem == nil else { return }
            perform { try db.enqueue(id, kind: .summarize) }
            runner.wake()
            return
        }
        guard readyForAction(id) else { return }
        if let detail, detail.segments.isEmpty && detail.meeting.userNotes.isEmpty {
            noticeMessage = String(localized: "还没有逐字稿或笔记可以整理")
            return
        }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        // 没登录、没有 key…：不排，说原因（R45.4、design §34.2）
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        documentsChanged.remove(id)
        screensChanged.remove(id)
        perform { try db.enqueue(id, kind: .summarize) }
        runner.wake()
    }

    /// 会议页「用拾音云端整理」确认、登录之后（R148.3、design §125.1）：整理工具改成拾音云端，整理按下去的那场。
    /// 之前其他没整理的会议不自动整理（同 R45.4）。登录有效、云端提供整理才改；改不了回传 false
    @discardableResult
    func useCloudSummarizer(for meetingId: Int64) -> Bool {
        let server = EnterpriseServer.shared
        guard server.kind == .cloud, server.status == .signedIn, server.account?.llm == true else { return false }
        UserDefaults.standard.set(LLMProvider.enterprise.rawValue, forKey: AppSettings.providerKey)
        runner.wake()
        refreshEnvironment()
        NotificationCenter.default.post(name: .summarizerStateChanged, object: nil)
        resummarize(meetingId)
        return true
    }

    /// 逐字稿「精简」的「产生精简版」（R96、design §70）：在辅助线跑，不发通知
    func generateCleanTranscript() {
        guard let id = selection, readyForAction(id) else { return }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        if (try? db.hasActiveJob(id, kind: .clean)) == true { return }
        perform { try db.enqueue(id, kind: .clean) }
        runner.wake()
    }

    /// 正在产生这场会议的精简版：进度（0～1，还没开始是 nil）
    func cleaningProgress(_ meetingId: Int64) -> Double?? {
        if let running = runner.running[.assist], running.job.kind == .clean, running.job.meetingId == meetingId { return .some(running.progress) }
        if (try? db.hasActiveJob(meetingId, kind: .clean)) == true { return .some(nil) }
        return nil
    }

    /// 「人物」的「产生每个人的重点」（R92、design §66）：只补上这一段，摘要、决议、待办这些段落不动
    func generatePeopleNotes() {
        guard let id = selection, readyForAction(id) else { return }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(people: true))) ?? Data(), as: UTF8.self)
        perform { try db.enqueue(id, kind: .summarize, payload: payload) }
        runner.wake()
    }

    /// 「再找不确定的地方」（R114、design §88）：整理工具再找一次要确认的地方，只加待确认，其他段落不动
    func findMoreReview() {
        guard let id = selection, readyForAction(id) else { return }
        guard detail?.notes != nil else {
            noticeMessage = String(localized: "还没有会议记录，整理完才能再找不确定的地方")
            return
        }
        guard AppSettings.provider != .none else {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请先到设置改成 Claude、Codex 或 API")
            return
        }
        if let problem = AppSettings.summarizerProblem { errorMessage = problem.message; return }
        reviewFinished.remove(id)
        let payload = String(decoding: (try? JSONEncoder().encode(SummarizePayload(review: true))) ?? Data(), as: UTF8.self)
        perform { try db.enqueue(id, kind: .summarize, payload: payload) }
        runner.wake()
    }

    // MARK: 版本记录（R115、design §89）

    /// 「版本记录」菜单：目前的在最上面，再来由新到旧；正在看的那一版打勾
    func notesVersionMenu() -> [MenuEntry] {
        guard let id = selection else { return [] }
        return ((try? db.notesHistory(id)) ?? []).map { entry in
            let shown = viewingNotes.map { $0.versionId == entry.versionId } ?? entry.isCurrent
            let label = entry.isCurrent ? String(localized: "\(notesVersionLabel(entry))（目前）") : notesVersionLabel(entry)
            return MenuEntry.action(label, icon: shown ? "checkmark" : nil, shortcut: notesVersionTime(entry)) { [weak self] in
                self?.viewingNotes = entry.isCurrent ? nil : entry
            }
        }
    }

    /// 一版的說明：用的範本（知道的話）・怎麼來的（最舊的一版寫「第一版」）。
    /// 怎么来的是存档当时的文字（数据库里的原因）：简体界面转成简体（design §48.2）
    func notesVersionLabel(_ entry: NotesHistoryEntry) -> String {
        let template = entry.templateId.map { id in templates.first { $0.id == id }?.displayName ?? String(localized: "已删除的模板") }
        let origin = entry.origin.map { MeetingLanguage.simplifiedInterface ? ChineseScript.toSimplifiedUI($0) : $0 } ?? String(localized: "第一版")
        return [template, origin].compactMap { $0 }.joined(separator: "・")
    }

    /// 一版是什么时候的：「11月24日 下午3:30」这类（系统的格式），最旧的一版不知道
    func notesVersionTime(_ entry: NotesHistoryEntry) -> String? {
        entry.time.flatMap { try? Date($0, strategy: .iso8601) }?.formatted(.dateTime.month().day().hour().minute())
    }

    /// 「改用这一版」（R115.3）：那一版变成目前的记录，原本的留成一版
    func useViewedNotesVersion() {
        guard let id = selection, let versionId = viewingNotes?.versionId, readyForAction(id) else { return }
        viewingNotes = nil
        perform {
            if try db.useNotesVersion(id, versionId: versionId) { noticeMessage = String(localized: "已改用这一版，原本的版本留在版本记录里") }
        }
    }

    func undoNotes() {
        guard let id = selection, readyForAction(id) else { return }
        perform {
            if try !db.undoNotes(id) { noticeMessage = String(localized: "没有上一版可以复原") }
        }
    }

    /// 手动编辑会议记录（R6.6）
    /// 编辑器按「完成」或关掉时存档。编辑期间会议记录被别的工作改过的话提醒一下：旧的那一版还在版本记录里
    func finishNotesEdit(_ draft: MeetingNotes, base: MeetingNotes?, meetingId: Int64, automatically: Bool = false) {
        guard draft != base else { return }
        if let base, let current = try? db.meeting(meetingId)?.decodedNotes, current != base {
            noticeMessage = String(localized: "编辑期间会议记录有更新，已用你改的版本存档；按「编辑」旁的「复原上一版」可以找回更新的内容")
        } else if automatically {
            noticeMessage = String(localized: "已保存刚才编辑的会议记录")
        }
        saveEditedNotes(draft, meetingId: meetingId)
    }

    /// meetingId 要明确给：编辑器关掉时（切到别场会议、录音停止后自动跳到那场），selection 可能已经是别场
    func saveEditedNotes(_ notes: MeetingNotes, meetingId: Int64) {
        guard let current = try? db.meeting(meetingId)?.decodedNotes, notes != current else { return }
        perform { try db.saveNotes(meetingId, notes: notes, by: nil, reason: String(localized: "手动编辑")) }
    }

    /// 回传是否送出成功；失败时画面上的回答要留着
    @discardableResult
    func submitReview(answers: [Int: String], dismissed: Set<Int>) -> Bool {
        guard let id = selection, let detail, let notes = detail.notes else { return false }
        // 前一批回答还在依回答修正（design §31.2、GitHub #41）：照样送，排在后面接着改（每一批是一个工作，开始时读当下的记录）。
        // 原本挡下来只跳一个提示、回答留在原处，看起来送了、AI 却没处理。转录、整理这些会整份换掉记录的工作照旧挡：
        // 还有修正以外的工作在排、在跑时走 readyForAction
        let revising = detail.isRevising && detail.meeting.deletedAt == nil && applyingEdit != id
            && (try? db.hasActiveJobs(id, except: .revise)) == false
        guard revising || readyForAction(id) else { return false }
        let language = detail.meeting.meetingLanguage
        // 回答分三类（design §31.3）：确认（是非题回答「是」、没填答案）和略过直接从记录移除，不送整理工具（R41.4、D103）；
        // 只有要改内容的回答（打字的、「不是」）才送整理工具依回答修正
        var confirmed: Set<Int> = []
        var dismissed = dismissed
        var rejected = 0
        var modified: [(Int, ReviewAnswer)] = []
        for (index, text) in answers {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !dismissed.contains(index), notes.reviewItems.indices.contains(index) else { continue }
            let item = notes.reviewItems[index]
            if let choice = YesNoAnswer(trimmed, language: language), choice.isYes == true {
                confirmed.insert(index)
            } else if let choice = YesNoAnswer(trimmed, language: language), choice.isYes == false, choice.correction.isEmpty {
                dismissed.insert(index)   // 「不是」没填答案：有问题但不知道对的是什么，跟略过一样（R41.4）
                rejected += 1
            } else {
                modified.append((index, ReviewAnswer(time: item.time, question: item.question, answer: trimmed)))
            }
        }
        let answered = modified.sorted { $0.0 < $1.0 }.map(\.1)
        if !answered.isEmpty && AppSettings.provider == .none {
            errorMessage = AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，没办法依回答修正。请先到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，没办法依回答修正。请先到设置改成 Claude、Codex 或 API")
            return false
        }
        if !answered.isEmpty, let problem = AppSettings.summarizerProblem {
            errorMessage = problem.message
            return false
        }
        // 写不进数据库时（perform 已经显示错误）不提示「已确认」、不清掉画面上的回答
        guard perform(.all, {
            if !confirmed.isEmpty || !dismissed.isEmpty { try db.resolveReviewItems(id, confirmed: confirmed, dismissed: dismissed) }
            if !answered.isEmpty {
                let payload = String(decoding: try JSONEncoder().encode(RevisePayload(answers: answered)), as: UTF8.self)
                try db.enqueue(id, kind: .revise, payload: payload)
            }
        }) else { return false }
        runner.wake()
        if revising && !answered.isEmpty { noticeMessage = String(localized: "前面的回答还在修正，这次的回答排在后面接着改") }
        let skipped = dismissed.filter { notes.reviewItems.indices.contains($0) }.count
        // 只有确认、略过（不用整理工具）：说清楚做了什么，不然只看到「都处理完了」会以为 AI 没处理（GitHub #52）
        if answered.isEmpty, let notice = Self.resolvedNotice(confirmed: confirmed.count, skipped: skipped, rejected: rejected) { noticeMessage = notice }
        // 题目都处理完时记录顶部可以接着再找（R114.5）；还有题目、校稿还没好时画面不显示
        reviewFinished.insert(id)
        // 匿名统计（R41.7）：只记题数
        UsageStats.shared.reviewed(answered: answered.count, confirmed: confirmed.count, skipped: skipped)
        return true
    }

    /// 送出的题目都是确认、略过时的提示（同 Windows 的 ResolvedNotice）。skipped 含 rejected（「不是」没填正确答案）：
    /// 有 rejected 时不能说「不用修改」（用户刚说了不对），照实说没有修改、为什么
    nonisolated static func resolvedNotice(confirmed: Int, skipped: Int, rejected: Int = 0) -> String? {
        if rejected > 0 {
            return String(localized: "已处理 \(confirmed + skipped) 题；回答「不是」的 \(rejected) 题没有填正确答案，会议记录没有修改")
        }
        switch (confirmed, skipped) {
        case (0, 0): return nil
        case (let c, 0): return String(localized: "已确认 \(c) 题，会议记录不用修改")
        case (0, let d): return String(localized: "已略过 \(d) 题，会议记录不用修改")
        case (let c, let d): return String(localized: "已确认 \(c) 题、略过 \(d) 题，会议记录不用修改")
        }
    }
}
