import AppKit
import Foundation
import GRDB
import os

/// 说话者的操作：修正、改名、声纹认错、AI 猜的名字（design §24、§21.5；AppModel 照功能分档，2026-12-01）
extension AppModel {
    // MARK: 说话者的修正（design §24、R23）

    /// 转录或重新识别说话者时不能改：完成时会整份写回段落的说话者
    private func speakerEditProblem(_ id: Int64, transcript: Bool = false) -> String? {
        if detail?.meeting.deletedAt != nil { return String(localized: "垃圾桶里的会议要先还原才能操作") }
        if detailStatus?.isActive == true || (try? db.hasActiveJob(id, kind: .rediarize)) == true {
            return transcript ? String(localized: "正在处理这场会议，完成后才能修改逐字稿") : String(localized: "正在处理这场会议，完成后才能改说话者")
        }
        return nil
    }

    /// 从某一句分成两场（R90、design §64）：走编辑会议的套用（整场保留、在这句切开），所以一样能还原（D180）
    func splitMeeting(at segmentId: Int64) {
        guard let id = selection, let detail, let segment = detail.segments.first(where: { $0.id == segmentId }) else { return }
        let cut = (segment.start * 100).rounded() / 100
        guard cut > 0 else { return }
        let end = max(Double(detail.meeting.durationSeconds ?? 0), player.duration,
                      detail.segments.map(\.end).max() ?? 0, ((try? db.segments(id, kind: "live")) ?? []).map(\.end).max() ?? 0)
        applyMeetingEdit(id, plan: EditPlan(pieces: [.init(meetingId: id, start: 0, end: end)]), cut: cut)
    }

    /// 「删除这句」（R89、design §63）：不用确认，跟说话者的调整共用「复原」
    func deleteSegment(_ segmentId: Int64) {
        guard let id = selection, let segment = detail?.segments.first(where: { $0.id == segmentId }) else { return }
        if let problem = speakerEditProblem(id, transcript: true) {
            noticeMessage = problem
            return
        }
        let preview = segment.text.count > 12 ? String(segment.text.prefix(12)) + "…" : segment.text
        perform(.detail([.speakers, .segments, .corrections])) {
            if try db.deleteSegment(id, id: segmentId, label: String(localized: "删除一句「\(preview)」")) {
                noticeMessage = String(localized: "已删除这句。要复原的话，在逐字稿按右键选「复原」。")
            }
        }
    }

    /// 「合并到…」（R23.1）：from 说的话全部算 into 的；会议记录里的名字跟着换
    func mergeSpeaker(_ from: Int, into: Int) {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        guard let fromName = detail?.speakerName(from), let intoName = detail?.speakerName(into) else { return }
        let source = detail?.speakerSources[into]
        perform(.detail([.speakers, .segments, .meeting])) {
            guard try db.mergeSpeakers(id, from: from, into: into,
                                       label: String(localized: "把「\(fromName)」合并到「\(intoName)」")) != nil else { return }
            // 用户取的名字：用合并后的声纹重新学（自动带入的名字不学，design §21.4）
            if AppSettings.voiceprints, source == "manual" || source == "suggestion" {
                try db.learnVoiceprint(id, idx: into, name: intoName, source: source ?? "manual")
            }
            noticeMessage = String(localized: "已把「\(fromName)」合并到「\(intoName)」。要复原的话，点说话者的名字选「复原」。")
        }
    }

    /// 「这句是谁说的」（R23.2）：to 是 nil 时添加一位说话者
    func reassignSegments(_ ids: [Int64], to idx: Int?) {
        guard let id = selection, !ids.isEmpty else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        let target = idx.flatMap { detail?.speakerName($0) } ?? String(localized: "新的说话者")
        let label = ids.count == 1 ? String(localized: "把一句改成「\(target)」说的")
                                   : String(localized: "把 \(ids.count) 句改成「\(target)」说的")
        perform(.detail([.speakers, .segments])) {
            try db.reassignSegments(id, ids: ids, to: idx, label: label)
        }
    }

    /// 「拆成两句…」（R70、design §46）：at 是 UTF-16 的位置，to 是后半句的说话者（nil 是新的说话者）
    /// headTo：前半句换成谁说的（R70.9、GitHub #65）；不给照旧，`.some(nil)` 是新的说话者
    func splitSegment(_ segmentId: Int64, at: Int, to idx: Int?, headTo: Int?? = nil) {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        let name = { (idx: Int?) in idx.flatMap { self.detail?.speakerName($0) } ?? String(localized: "新的说话者") }
        let label = headTo.map { String(localized: "把一句拆成两句（前半句是「\(name($0))」、后半句是「\(name(idx))」说的）") }
            ?? String(localized: "把一句拆成两句（后半句是「\(name(idx))」说的）")
        perform(.detail([.speakers, .segments, .corrections])) {
            if try db.splitSegment(id, id: segmentId, at: at, to: idx, headTo: headTo, label: label) != nil {
                noticeMessage = String(localized: "已拆成两句。要复原的话，在逐字稿按右键选「复原」。")
            }
        }
    }

    /// 「复原说话者的调整」（改名小窗口、逐字稿右键菜单）：只复原最近一次合并或改句子
    func undoSpeakerEdit() {
        guard let id = selection else { return }
        if let problem = speakerEditProblem(id) {
            noticeMessage = problem
            return
        }
        guard let label = try? db.speakerUndoLabel(id) else {
            noticeMessage = String(localized: "没有可以复原的说话者调整（改名、重新识别说话者之后就不能复原之前的调整）")
            return
        }
        perform(.detail([.speakers, .segments, .meeting, .corrections])) {
            if try db.undoSpeakerEdit(id) { noticeMessage = String(localized: "已复原：\(label)") }
        }
    }

    /// 说话者可能分得不够的提示（design §24.5）
    func dismissSpeakerHint() {
        guard let id = selection else { return }
        perform(.detail([.meeting])) { try db.dismissSpeakerHint(id) }
    }

    /// source：manual（用户改名）或 suggestion（套用 AI 猜的名字，design §21.5）。
    /// learnVoice：要不要用这段声音认他（R130.1）；nil 照这位说话者上次的选择（套用建议、待确认传 true，R130.3）
    func renameSpeaker(_ idx: Int, to name: String, source: String = "manual", learnVoice: Bool? = nil) {
        guard let id = selection else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 清空就回到默认名称，用会议语言（会带进会议记录和导出），不是界面语言
        let language = detail?.meeting.meetingLanguage ?? .zh
        let fallback = language.defaultSpeaker(idx)  // l10n-skip
        let name = trimmed.isEmpty ? fallback : trimmed
        let old = detail?.speakers[idx]
        // 记住这个人的声音（design §21.4；改回默认名称就忘掉这场会议的这一份）、记录里的旧名字换成新名字（design §21.6）
        let learn = learnVoice ?? (detail?.speakerVoice[idx]?.learn ?? true)
        perform(.detail([.speakers, .meeting])) {
            try db.renameSpeakerEverywhere(id, idx: idx, name: name, old: old, source: source, learn: learn)
        }
    }

    /// 「不是他」：声纹自动带入的名字不对，回到默认名称（design §21.4）；会议记录里的名字也换回去
    func rejectVoiceprintMatch(_ idx: Int) {
        guard let id = selection else { return }
        let language = detail?.meeting.meetingLanguage ?? .zh
        let fallback = language.defaultSpeaker(idx)  // l10n-skip
        let old = detail?.speakers[idx]
        perform(.detail([.speakers, .meeting])) {
            try db.rejectVoiceprintMatch(id, idx: idx, defaultName: fallback)
            if let old { try db.replaceSpeakerNameInNotes(id, from: old, to: fallback) }
        }
    }

    // MARK: 猜说话者的建议（design §21.5、R19.2）

    func applySpeakerSuggestion(_ idx: Int) {
        guard let suggestion = detail?.speakerSuggestions[idx] else { return }
        renameSpeaker(idx, to: suggestion.name, source: "suggestion", learnVoice: true)
    }

    func applyAllSpeakerSuggestions() {
        for idx in (detail?.speakerSuggestions.keys.sorted() ?? []) { applySpeakerSuggestion(idx) }
    }

    func dismissSpeakerSuggestion(_ idx: Int) {
        guard let id = selection else { return }
        perform(.detail([.speakers])) { try db.clearSpeakerSuggestion(id, idx: idx) }
    }

    /// 待确认的说话者题目送出（R33.2、design §27）：回答是 YesNoAnswer 的文字（依会议语言）。
    /// 是 = 套用建议；不是而且有名字 = 改成那个名字；不是没填、略过 = 清掉建议；还没选的不动
    func answerSpeakerQuestions(_ answers: [Int: String], skipped: Set<Int>) {
        guard let detail else { return }
        let language = detail.meeting.meetingLanguage
        for idx in detail.speakerSuggestions.keys.sorted() {
            if skipped.contains(idx) {
                dismissSpeakerSuggestion(idx)
                continue
            }
            guard let choice = YesNoAnswer(answers[idx] ?? "", language: language), let yes = choice.isYes else { continue }
            let name = choice.correction.trimmingCharacters(in: .whitespacesAndNewlines)
            if yes {
                applySpeakerSuggestion(idx)
            } else if !name.isEmpty {
                renameSpeaker(idx, to: name, learnVoice: true)   // 待确认回答的照旧会学（R130.3）
            } else {
                dismissSpeakerSuggestion(idx)
            }
        }
    }
}
