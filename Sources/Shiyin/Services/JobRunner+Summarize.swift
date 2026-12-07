import AVFoundation
import Foundation
import os

/// 整理会议记录（JobRunner 照工作的种类分档，2026-12-01）
extension JobRunner {
    // MARK: 整理（design §8）

    /// 回传要不要发通知：草稿没做（正式逐字稿已经好了）、正式版取代了草稿时不发
    func summarize(_ job: Job, lane: JobLane, answers: [ReviewAnswer]?, draft: Bool = false, peopleOnly: Bool = false,
                           review: Bool = false) async throws -> Bool {
        guard let meeting = try db.meeting(job.meetingId) else { return false }
        // 草稿（design §21.3）：正式逐字稿已经好了就不做（短的会议转录比较快）
        if try draft && !db.segments(job.meetingId).isEmpty { return false }
        let provider = AppSettings.provider
        guard provider != .none else {
            throw LLMError.notConfigured(AppSettings.needsProviderSetup
                ? String(localized: "还没设置整理工具，请到设置选择 Claude、Codex 或 API")
                : String(localized: "整理工具设置为「不整理」，请到设置改成 Claude、Codex 或 API"))
        }
        running[lane]?.provider = provider
        running[lane]?.stage = draft ? String(localized: "整理草稿") : review ? String(localized: "找不确定的地方")
            : answers == nil ? String(localized: "整理") : String(localized: "校稿")
        let segments = try db.segments(job.meetingId, kind: draft ? "live" : "final")
        guard !segments.isEmpty || !meeting.userNotes.isEmpty else { throw LLMError.failed(String(localized: "还没有逐字稿，请先完成转录")) }
        let templates = try db.templates()
        let template = templates.first { $0.id == meeting.templateId } ?? templates.first { $0.id == "general" }
        var definition = template?.definition(for: meeting.meetingLanguage) ?? TemplateDefinition.decode("{}")
        // 只补上每个人的重点（design §66）：模板只要 people，整理完只换掉 people，其他段落不动
        if peopleOnly {
            guard meeting.decodedNotes != nil else { return false }
            definition = TemplateDefinition(description: definition.description, sections: ["people"], custom: [], instruction: definition.instruction)
        }
        // 再找不确定的地方（design §88）：模板不要任何段落，只剩待确认
        if review {
            guard meeting.decodedNotes != nil else { return false }
            definition = TemplateDefinition(description: definition.description, sections: [], custom: [], instruction: definition.instruction)
        }
        let asked = review ? try db.askedReviewQuestions(job.meetingId) : []
        let context = NotesContext(
            meeting: meeting, segments: segments,
            speakers: Dictionary(uniqueKeysWithValues: try db.speakers(job.meetingId).map { ($0.idx, $0.name) }),
            bookmarks: try db.bookmarks(job.meetingId), glossary: try glossaryTerms(),
            template: definition,
            documents: try db.documents(job.meetingId).map(DocumentText.init),
            assistance: try db.assistance(job.meetingId)?.notesReference ?? "",
            screens: try db.screens(job.meetingId).map(ScreenText.init))
        let prompt: String
        if let answers {
            guard let notes = meeting.decodedNotes else { return false }
            prompt = NotesPrompt.revise(context, notes: notes, answers: answers)
        } else if review, let notes = meeting.decodedNotes {
            prompt = NotesPrompt.moreReview(context, notes: notes, asked: asked)
        } else {
            prompt = NotesPrompt.summarize(context)
        }
        let system = NotesPrompt.system(meeting.meetingLanguage, documents: !context.documents.isEmpty, screens: !context.screens.isEmpty)
        // 会议中的画面的图片本身（design §83.5、D188）：能看图的整理工具才送，缩略图在背景做
        let screens = context.screens, language = meeting.meetingLanguage
        let images = provider.sendsScreenImages && !screens.isEmpty
            ? await Task.detached(priority: .userInitiated) { ScreenPrompt.images(screens, language: language) }.value : []
        let purpose = draft ? "draft" : review ? "review" : peopleOnly ? "people" : answers == nil ? "summarize" : "revise"
        var notes = try await callLLM(lane, use: LLMUse(meeting: job.meetingId, purpose: purpose)) { onStart in
            try await LLMClient.generate(provider: provider, model: AppSettings.model, thinkingEffort: AppSettings.thinkingEffort, system: system, prompt: prompt, images: images, onStart: onStart)
        }
        guard isStillRunning(job) else { return false }
        notes = notes.outputScript(meeting.meetingLanguage)
        if peopleOnly {
            // 整理的期间记录可能被改过：用现在的记录，只换掉 people
            guard var current = try db.meeting(job.meetingId)?.decodedNotes else { return false }
            current.people = notes.people
            try db.saveNotes(job.meetingId, notes: current, by: nil, reason: String(localized: "补上每个人的重点"), source: .edit)
            return false
        }
        if review {
            // 去掉空的、问过的（同一题只留一次），接在现在的记录后面；其他段落不动
            var seen = Set(asked.map(MeetingNotes.questionKey))
            let found = notes.reviewItems.filter { item in
                let key = MeetingNotes.questionKey(item.question)
                return !key.isEmpty && seen.insert(key).inserted
            }
            if !found.isEmpty, var current = try db.meeting(job.meetingId)?.decodedNotes {
                current.reviewItems += found
                try db.saveNotes(job.meetingId, notes: current, by: nil, reason: String(localized: "再找不确定的地方"), source: .edit)
            }
            onMoreReview?(job.meetingId, found.count)
            return false
        }
        if draft {
            // 整理草稿的期间正式逐字稿好了、或已经有会议记录：丢掉草稿
            guard try db.segments(job.meetingId).isEmpty, try db.meeting(job.meetingId)?.notes == nil else { return false }
            try db.saveNotes(job.meetingId, notes: notes, by: provider.rawValue, reason: String(localized: "草稿"), source: .draft, template: template?.id)
            return true
        }
        let hadDraft = try db.meeting(job.meetingId)?.notesDraft ?? 0
        if answers != nil, let start = meeting.decodedNotes, let current = try db.meeting(job.meetingId)?.decodedNotes {
            notes.dropReviewItems(resolvedBetween: start, and: current)
        }
        let replacedEdited = try db.saveNotes(job.meetingId, notes: notes, by: provider.rawValue,
                                              reason: answers == nil ? String(localized: "刷新") : String(localized: "校稿"),
                                              source: answers == nil ? .generated : .revised, template: template?.id)
        if replacedEdited { onEditedDraftReplaced?(job.meetingId) }
        // 整理完有标题了，照文件夹的条件放（design §72）
        if let folder = try db.autoFile(job.meetingId) { onOrganized?(job.meetingId, folder) }
        return answers != nil || hadDraft == 0
    }
}
