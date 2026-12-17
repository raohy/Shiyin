#if DEBUG
import FluidAudio
import AVFoundation
import CoreAudio
import AppKit
import os
import SwiftUI
import UserNotifications

/// 只在 DEBUG 建置存在的控制通道：让验证脚本在不操作画面（例如屏幕锁定）时也能触发功能。
/// 用 scripts/dev/shiyinctl 送命令；结果写到命令指定的文件。正式版（release）不会编进这段程序。
@MainActor
enum DebugControl {
    /// 启动时带 SHIYIN_DEBUG_CHANNEL 就只收同一个值的 shiyinctl（好几个测试版同时开着时分开）；
    /// 没带环境变量时看 Info.plist 的 ShiyinDebugChannel（更新测试替换完重新打开的那一份，同 Paths.home 的 ShiyinDebugHome）
    static let notificationName = Notification.Name((ProcessInfo.processInfo.environment["SHIYIN_DEBUG_CHANNEL"]
        ?? Bundle.main.object(forInfoDictionaryKey: "ShiyinDebugChannel") as? String)
        .map { "com.weiwei.shiyin.debug." + $0 } ?? "com.weiwei.shiyin.debug")
    static let separator: Character = "\u{1F}"
    /// quit 命令：结束时不跳确认对话框，直接当成按了「结束」
    static var confirmQuit = false
    /// DEBUG 的 export 命令进行中的导出（exportcancel 取消，design §94）
    static var debugExport: Task<Void, Never>?
    /// exportcancel next：下一个 export 一开始就取消（很快做完的项目也验得到取消后的清理）
    static var cancelNextExport = false

    static func install() {
        DistributedNotificationCenter.default().addObserver(forName: notificationName, object: nil, queue: .main) { note in
            guard let command = note.object as? String else { return }
            MainActor.assumeIsolated { handle(command.split(separator: separator, omittingEmptySubsequences: false).map(String.init)) }
        }
        DebugMetrics.startMainThreadWatch()
        log.info("debug control installed")
    }

    private static func handle(_ args: [String]) {
        let model = AppModel.shared
        guard let name = args.first else { return }
        let id = args.count > 1 ? Int64(args[1]) : nil
        // 命令照旧收文件夹的名字（R118、design §92.4），进来就换成 id；named 找不到是 nil，creating 找不到就建（第一层）。
        // 子文件夹（R153）：同名的有好几个时用 #<id> 或完整路径「A / B」
        func named(_ folder: String) -> Int64? {
            if folder.hasPrefix("#"), let id = Int64(folder.dropFirst()) { return model.folderTree.folder(id) != nil ? id : nil }
            return model.folders.first { $0.name == folder }?.id ?? model.folders.first { model.folderPathText($0.id) == folder }?.id
        }
        func creating(_ folder: String) -> Int64? { named(folder) ?? (try? model.db.createFolder(folder)) }
        switch name {
        case "coach": coachCommand(Array(args.dropFirst()))
        case "select": model.showTrash = false; model.selection = id
        // notesview list|mindmap|people：记录标签页切换成条列、心智图或人物（design §42.5；写进共用设置，测完 defaults delete com.weiwei.shiyin notesView）
        case "importlink":   // importlink [文字]：打开「从网址导入」，有文字就先填好（design §99.6）
            model.showLinkImport(args.dropFirst().joined(separator: " "))
        // dragurl <网址> <输出.json>、dragfile <路径> <输出.json>：假的拖放交给主窗口收拖放的 view（剪贴板同浏览器拖链接、Finder 拖文件），
        // 走 SwiftUI 的 dropDestination（design §131.8）；输出每一步的结果
        case "dragurl", "dragfile":
            guard args.count > 2, let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) else { break }
            let item = name == "dragurl" ? DebugDrag.urlItem(args[1], title: "影片") : DebugDrag.fileItem(args[1])   // l10n-skip
            write(DebugDrag.drop([item], into: window), to: args[2])
        case "dropurl":   // dropurl <网址>…：同拖进主窗口（design §131.8）；网址是 http、https 时打开「从网址导入」
            model.handleDrop(args.dropFirst().compactMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : URL(string: $0) })
        case "importlinkpassword":   // importlinkpassword <密码>：在「从网址导入」输入密码、按确定（R137.1）
            model.linkImport?.password = args.dropFirst().joined(separator: " ")
            model.linkImport?.submitPassword()
        case "importlinkstate":   // importlinkstate <输出.json>：弹窗的状态
            guard let state = model.linkImport else { write(["open": false], to: args[1]); break }
            var out: [String: Any] = ["open": true, "text": state.text]
            switch state.status {
            case .empty: out["status"] = "empty"
            case .waiting: out["status"] = "waiting"
            case .invalid: out["status"] = "invalid"
            case .loading(let host): out["status"] = "loading"; out["host"] = host
            case .failed(let message): out["status"] = "failed"; out["message"] = message
            case .needsPassword(let host, let wrong): out["status"] = wrong ? "wrongPassword" : "needsPassword"; out["host"] = host
            case .ready(let link, let summary):
                out["status"] = "ready"
                out["link"] = ["server": link.server.absoluteString, "id": link.id, "token": link.token ?? ""]
                out["title"] = summary.title
                out["from"] = summary.from.display
                out["viewOnly"] = summary.viewOnly
            // 从网址导入（design §131.7）
            case .needsConsent(let link): out["status"] = "needsConsent"; out["direct"] = link.isDirect
            case .installingTool(let received, let total): out["status"] = "installingTool"; out["received"] = received; out["total"] = total
            case .loadingMedia(let host): out["status"] = "loadingMedia"; out["host"] = host
            case .media(let link, let info):
                out["status"] = "media"
                out["direct"] = link.isDirect
                out["media"] = ["title": info.title, "site": info.site, "uploader": info.uploader ?? "", "duration": info.duration ?? -1,
                                "uploadDate": info.uploadDate ?? ""]
            }
            out["consentChecked"] = state.consentChecked
            out["consented"] = AppSettings.mediaImportConsented
            out["templateId"] = state.templateId
            out["language"] = state.language.rawValue
            write(out, to: args[1])
        case "importlinkgo":   // importlinkgo：等于勾「我了解并同意」再按「同意并继续」，或在预览按「导入」（design §131.7）
            guard let state = model.linkImport else { break }
            if case .needsConsent = state.status {
                state.consentChecked = true
                state.acceptConsent()
            } else if let media = state.media {
                model.linkImport = nil
                if let id = state.retrying {
                    model.retryDownload(id, link: media.link, templateId: state.templateId, language: state.language)
                } else {
                    model.importMedia(media.link, info: media.info, templateId: state.templateId, language: state.language)
                }
            }
        case "mediaconsent":   // mediaconsent on|off：同意、撤回从网址导入的使用说明（R156.3；off 同设置的「撤回同意」，排着的、下载中的也取消）
            if args.count > 1 && args[1] == "on" { AppSettings.setMediaImportConsent(true) } else { model.withdrawMediaImportConsent() }
        case "importlinkcheck":   // importlinkcheck：只勾「我了解并同意」（验网址栏按 Return 就是「同意并继续」）
            model.linkImport?.consentChecked = true
        case "mediatool":   // mediatool install|delete|check <输出.json>：yt-dlp 装、删、看版本（design §131.3）
            let action = args.count > 1 ? args[1] : "check"
            let output = args.count > 2 ? args[2] : nil
            Task {
                var out: [String: Any] = [:]
                switch action {
                case "install":
                    do { try await MediaTool.ensureReady(force: true); out["ok"] = true } catch { out["error"] = error.localizedDescription }
                case "delete": MediaTool.remove()
                default: break
                }
                out["installed"] = MediaTool.isInstalled
                out["version"] = await MediaTool.installedVersion() ?? ""
                out["size"] = MediaTool.installedSize
                if let output { write(out, to: output) }
            }
        case "account":   // account <输出.json>：账号的种类、名称、云端的方案和用量（design §109.6）
            let server = EnterpriseServer.shared
            var out: [String: Any] = ["kind": "\(server.kind)", "displayName": server.displayName, "email": server.account?.email ?? "",
                                      "status": "\(server.status)", "engine": UserDefaults.standard.string(forKey: AppSettings.transcriptionEngineKey) ?? "",
                                      "provider": UserDefaults.standard.string(forKey: AppSettings.providerKey) ?? "",
                                      "promptShown": UserDefaults.standard.bool(forKey: AppSettings.accountPromptShownKey), "sheet": model.showAccountSheet,
                                      "promptCloud": UserDefaults.standard.bool(forKey: AppSettings.accountPromptCloudKey),
                                      "workspaceSetting": EnterpriseServer.loginDefaults.string(forKey: CloudService.workspaceKey) ?? ""]
            if let cloud = server.cloudAccount {
                out["cloud"] = ["plan": cloud.planName, "workspace": cloud.workspace ?? "", "workspaces": cloud.workspaces.map(\.id),
                                "transcribe": cloud.transcribeMinutes.map { ["used": $0.used, "limit": $0.limit ?? -1] } ?? [:],
                                "summaries": cloud.summaries.map { ["used": $0.used, "limit": $0.limit ?? -1] } ?? [:]]
            }
            write(out, to: args[1])
        case "accountprompt":   // accountprompt [reset]：reset 清掉「跳过了」再照规则判断；没参数直接打开旧用户的弹窗
            if args.count > 1 && args[1] == "reset" {
                UserDefaults.standard.removeObject(forKey: AppSettings.accountPromptShownKey)
                UserDefaults.standard.removeObject(forKey: AppSettings.accountPromptCloudKey)
                model.promptAccountIfNeeded()
            } else {
                model.showAccountSheet = true
            }
        case "cloudaccount": Task { await EnterpriseServer.shared.refreshCloudAccount(force: true) }   // 重拿云端的账号资料
        case "workspace": if args.count > 1 { Task { await EnterpriseServer.shared.selectWorkspace(args[1]) } }   // workspace <id>：换工作区
        case "sharetext":   // sharetext <notes|mindMap|transcript|audio|package> <输出.json>：邮件预先填好的标题、内文（design §108）
            if let meeting = model.detail?.meeting, let item = ExportItem(rawValue: args[1]) {
                write(["subject": ShareMailText.subject(meeting: meeting), "body": ShareMailText.body(item: item, meeting: meeting)], to: args[2])
            }
        case "mindmapzoom":   // mindmapzoom <倍数|off>：心智图的缩放（官网截屏用，等于按缩放；切一次显示方式才会重画）
            MindMapView.debugZoom = args.count > 1 ? Double(args[1]) : nil
        case "notesview":
            let view = args.count > 1 ? args[1].lowercased() : "list"
            UserDefaults.standard.set(view == "mindmap" ? "mindMap" : view == "people" ? "people" : "list", forKey: AppSettings.notesViewKey)
        case "tab":   // tab <summary|transcript|ask>；旧名称 topics、review、notes 当别名（review 顺便展开待确认、notes 展开我的笔记，design §33.1）
            if let r = DetailTab.resolve(args[1]) {
                model.tab = r.tab
                if r.expandReview { model.reviewExpanded = true }
                if r.expandNotes { model.userNotesExpanded = true }
            }
        case "cancel": model.selection = id; model.cancelJobs()
        case "prioritize": model.prioritizeTranscription(args[1].split(separator: ",").compactMap { Int64($0) }, announce: true)   // prioritize <会议 id>[,…]：等于菜单的「先转录这场」（design §96.4）
        case "glossaryorder":   // glossaryorder <会议 id> <输出.json>：转录这场时词汇的顺序（design §98.5）
            let started = Date()
            if let id, let meeting = try? model.db.meeting(id), let context = try? model.db.glossaryContext(id) {
                let terms = CompanyGlossary.merged((try? model.db.glossary().map(\.term)) ?? [])
                let ranked = GlossaryOrder.rank(terms, context, groups: (try? model.db.glossaryGroups(of: terms)) ?? [])
                write(["terms": ranked.terms, "related": ranked.related, "folderMeetings": context.folder.count, "recentMeetings": context.recent.count,
                       "prompt": WhisperEngine.prompt(glossary: ranked.terms, language: meeting.meetingLanguage),
                       "ms": Int(Date().timeIntervalSince(started) * 1000)], to: args[2])
            }
        case "retry": model.selection = id; model.retry()
        case "retranscribe": model.selection = id; model.retranscribe()
        case "resummarize": model.selection = id; model.resummarize()
        case "devidnotice":   // devidnotice reset：清掉「换签名的提示看过了」（design §112.5；配 -debugDeveloperIDNotice YES）
            if args.count > 1, args[1] == "reset" { UserDefaults.standard.removeObject(forKey: AppSettings.developerIDNoticeShownKey) }
        case "cloudoffer":   // cloudoffer <会议 id> [邮箱]：会议页「用拾音云端整理」的确认（design §125.1）；有邮箱时这次登录用开发用的登录
            AccountSignIn.debugDevEmail = args.count > 2 ? args[2] : nil
            model.showTrash = false
            model.selection = id
            model.cloudOfferRequest = id
        case "peoplenotes": model.selection = id; model.generatePeopleNotes()   // 「人物」的「产生每个人的重点」（design §66）
        case "cleantranscript": model.selection = id; model.generateCleanTranscript()   // 逐字稿「精简」的「产生精简版」（design §70）
        case "transcriptview": UserDefaults.standard.set(args[1] == "clean" ? "clean" : "original", forKey: AppSettings.transcriptViewKey)
        case "cleaneval":
            // cleaneval <会议 id> <输出.json>：用目前的整理工具跑精简，不存；写出模型回的每一句、加了几个原文没有的字、验证过不过
            // （量 maxAdded 会退回多少句，design §70）
            guard let id, args.count > 2, let meeting = try? model.db.meeting(id), let segments = try? model.db.segments(id) else { break }
            let output = args[2]
            let context = TranscriptCleanup.Context(language: meeting.meetingLanguage, segments: segments.map(\.text))
            Task {
                var rows: [[String: Any]] = [], failure = ""
                var start = 0
                while start < segments.count, failure.isEmpty {
                    let range = start..<min(start + TranscriptCleanup.chunkSize, segments.count)
                    do {
                        let data = try await LLMClient.generateJSON(provider: AppSettings.provider, model: AppSettings.model, system: TranscriptCleanup.system(context.language),
                                                                    prompt: TranscriptCleanup.prompt(context, range: range), format: TranscriptCleanup.format, onStart: { _ in })
                        struct Output: Decodable { var lines: [TranscriptCleanup.Line] }
                        let raw = try JSONDecoder().decode(Output.self, from: data).lines
                        let kept = Set(TranscriptCleanup.validate(raw, context: context, range: range).map(\.segment))
                        for line in raw where range.contains(line.segment) {
                            let original = context.segments[line.segment]
                            let text = TranscriptCleanup.stripEcho(line.text.trimmingCharacters(in: .whitespacesAndNewlines), speaker: nil, original: original)
                            rows.append(["segment": line.segment, "original": original, "raw": line.text, "added": TranscriptCleanup.addedCount(text, original: original),
                                         "kept": kept.contains(line.segment)])
                        }
                    } catch { failure = error.localizedDescription }
                    start = range.upperBound
                }
                write(["segments": segments.count, "lines": rows, "error": failure], to: output)
            }
        case "reload": model.reloadPeopleOverview(); model.reload()   // 直接改数据库之后重读
        // 文件夹自动归类（design §72）
        case "folderrule":   // folderrule <文件夹> <JSON|-> [apply]：JSON 是 {"keywords":[…],"people":[id…],"templateId":…}
            guard let folderId = creating(args[1]) else { break }
            var rule = FolderRule(folderId: folderId)
            if args[2] != "-", let data = args[2].data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                rule.keywords = object["keywords"] as? [String] ?? []
                rule.people = (object["people"] as? [NSNumber] ?? []).map(\.int64Value)
                rule.templateId = object["templateId"] as? String
            }
            model.saveFolderRule(rule, applyNow: args.count > 3 && args[3] == "apply")
        case "editfolderrule": model.editingFolderRule = named(args[1])   // 打开条件的编辑
        case "autofile":
            if let id, let folder = try? model.db.autoFile(id) { model.organized(id, folderId: folder) }
        case "foldersuggest":   // foldersuggest <会议 id> <输出.json>
            if let id, let meeting = try? model.db.meeting(id) {
                let s = model.folderSuggestion(for: meeting)
                var reason: [String: Any] = [:]
                switch s?.reason {
                case .people(let ids)?: reason = ["people": ids]
                case .title(let word)?: reason = ["title": word]
                case nil: break
                }
                write(["folder": s?.folder ?? "", "count": s?.count ?? 0, "reason": reason,
                       "text": s.map { model.folderSuggestionText($0) } ?? ""], to: args[2])
            }
        case "foldersuggestion":   // foldersuggestion accept|dismiss <会议 id>
            if let mid = Int64(args[2]), let meeting = try? model.db.meeting(mid) {
                if args[1] == "accept", let s = model.folderSuggestion(for: meeting) {
                    model.acceptFolderSuggestion(mid, folderId: s.folderId)
                } else if args[1] == "dismiss" {
                    model.dismissFolderSuggestion(mid)
                }
            }
        // 每一种东西都能直接改、删（R100、design §74）
        case "renamemeetingui": if let id { model.requestRenameMeeting(id) }   // 等于侧栏右键「重命名…」、Return
        case "folderdeleteui": model.confirmDeleteFolder = named(args[1])              // 等于文件夹的「删除文件夹…」、Delete，打开确认
        // 侧栏的收合（R101、design §75）
        case "sidebarsection": if args.count > 2 { model.setSection(args[1], expanded: args[2] == "on") }   // sidebarsection <folders|meetings|people|group:…> on|off
        case "sidebarexpand": if args.count > 2 { model.setRow(args[1], expanded: args[2] == "on") }     // sidebarexpand <folder:名称> on|off
        case "sidebarkey":   // sidebarkey return|delete：等于在侧栏按 Return、Delete（照现在选到的）
            if args[1] == "return" { _ = model.sidebarReturn() } else { model.sidebarDelete() }
        // 在记录、标题改字后建议一起改逐字稿（design §137）：termfix <输出.json>（目前的建议、带好字的用词修正）；termfixopen（＝按「一起改…」）
        case "termfix":
            let fix = model.termFix
            write(["meetingId": fix?.meetingId ?? -1, "from": fix?.offer.from ?? "", "to": fix?.offer.to ?? "", "segments": fix?.offer.segments ?? 0,
                   "prefill": model.replacePrefill.map { ["find": $0.find, "replacement": $0.replacement] } ?? [:]], to: args[1])
        case "termfixopen": model.openTermFix()
        case "noteitem":   // noteitem <editui|edit|delete> <summary|decisions|actionItems|openQuestions|topic|custom|person> <位置> [第二个位置] [文字]
            let a = Int(args.count > 3 ? args[3] : "") ?? 0
            let twoLevel = ["topic", "custom", "person"].contains(args[2])
            let b = twoLevel ? Int(args.count > 4 ? args[4] : "") ?? 0 : 0
            let ref: NoteItemRef? = switch args[2] {
            case "summary": .summary(a)
            case "decisions": .decisions(a)
            case "actionItems": .actionItems(a)
            case "openQuestions": .openQuestions(a)
            case "topic": .topicPoint(a, b)
            case "custom": .custom(a, b)
            case "person": .person(a, b)
            default: nil
            }
            let textIndex = twoLevel ? 5 : 4
            if let ref {
                switch args[1] {
                case "editui": model.editingNoteItem = ref
                case "edit": model.editNoteItem(ref, text: args.count > textIndex ? args[textIndex] : "")
                case "delete": model.deleteNoteItem(ref)
                default: model.editingNoteItem = nil
                }
            }
        case "bookmarkrename": if let id { model.renameBookmark(id, label: args[2]) }
        case "bookmarkrenameui": if let id { model.renameTarget = .bookmark(id) }
        case "menupick": if args.count > 1 { pickNextMenu(args.dropFirst().joined(separator: " ")) }   // menupick <项目>：接下来打开的菜单选这一项
        // 自己画的菜单（R105）：floatpick <项目>（子菜单「移到文件夹 ▸ 客户」）选开着的那一项；floatclose 关掉
        case "floatpick": if args.count > 1 { FloatingMenuController.shared.debugPick(args.dropFirst().joined(separator: " ")) }
        case "floatclose": FloatingMenuController.shared.close()
        case "floatothers": FloatingMenuController.shared.ignoreOtherApps = args.count > 1 && args[1] == "off"   // floatothers off：点别的 app 不关菜单
        // foldernew <名称> [上层 id]：等于按「文件夹」标题的「+」建立（R104）；带上层是文件夹的「添加子文件夹…」（R153.1）
        case "foldernew": if args.count > 1 { model.createFolder(args[1], parent: args.count > 2 ? Int64(args[2]) : nil) }
        // 子文件夹（R153、design §128）：foldermove <id> <上层 id|top>＝「移到…」；folderdrop <id> <目标 id> <into|before|after>＝
        // 把文件夹拖到另一个上面放开（跟真的拖动同一个判断、同一个动作，不经过拖动本身）；folderstate <输出.json>：层次、菜单、侧栏的行
        case "foldermove": if let id, args.count > 2 { model.moveFolder(id, parent: args[2] == "top" ? nil : Int64(args[2])) }
        case "folderdrop":
            guard let id, args.count > 3, let target = Int64(args[2]) else { break }
            let key = AppModel.folderKey(id), on = AppModel.folderKey(target)
            let state: SidebarDropState = args[3] == "into" ? .into : args[3] == "before" ? .before : .after
            guard model.canDropSidebarItem(key, on: on, state) else { note("folderdrop: refused"); break }
            if state == .into { model.moveFolder(id, parent: target) } else { model.moveSidebarItem(key, to: on, before: state == .before) }
        case "folderstate": if args.count > 1 { write(folderState(model), to: args[1]) }
        case "importinto": if args.count > 2, let folder = creating(args[1]) { model.reload(); model.importDropped([URL(fileURLWithPath: args[2])], into: folder) }   // 等于从 Finder 把文件拖到文件夹（R103.3）
        // 重命名的弹窗（R102、design §76）：renameui <meeting|folder|person|bookmark|speaker|newfolder> <id、名称或会议 id,…>
        case "renameui":
            guard args.count > 2 else { break }
            switch args[1] {
            case "meeting": if let i = Int64(args[2]) { model.renameTarget = .meeting(i) }
            case "folder": if let folder = named(args[2]) { model.renameTarget = .folder(folder) }
            case "person": if let i = Int64(args[2]) { model.renameTarget = .person(i) }
            case "bookmark": if let i = Int64(args[2]) { model.renameTarget = .bookmark(i) }
            case "speaker": if let i = Int(args[2]) { model.renamingSpeaker = i }   // renameui speaker <编号>：目前会议的说话者（R160.2）
            case "newfolder": model.renameTarget = .newFolder(args[2].split(separator: ",").compactMap { Int64($0) })
            case "subfolder": if let i = Int64(args[2]) { model.renameTarget = .newSubfolder(i) }   // renameui subfolder <上层 id>（R153.1）
            default: break
            }
        case "termrename": if let id { model.renameTerm(id, to: args[2]) }
        // 会议列表的排序、分组、筛选（design §71）
        case "listsort": if let sort = MeetingSort(rawValue: args[1]) { model.meetingSort = sort }
        case "listgroup": if let grouping = MeetingGrouping(rawValue: args[1]) { model.meetingGrouping = grouping }
        case "listfilter":
            switch args[1] {
            case "review": model.meetingFilter.needsReview.toggle()
            case "mine": model.meetingFilter.myActionItems.toggle()
            case "person": model.meetingFilter.personId = args.count > 2 ? Int64(args[2]) : nil
            case "template": model.meetingFilter.templateId = args.count > 2 ? args[2] : nil
            default: model.meetingFilter = MeetingFilter()
            }
        case "undo": model.selection = id; model.undoNotes()
        case "trash": if let id { model.moveToTrash(id) }
        case "restore": if let id { model.restore(id) }
        case "purge": if let id { model.deletePermanently(id) }
        case "confirmpurge": model.confirmPurge = id.map { [$0] }   // 等于在垃圾桶按右键「永久删除…」
        // 多选（R88、design §62）：selectmany <id,id,…>（等于 ⌘ 点击）；trashmany、restoremany、purgemany <id,id,…>；
        // showtrash 0|1；confirmemptytrash（跳出确认）；emptytrash（不经过确认）
        case "selectmany": model.listSelection = Set(args[1].split(separator: ",").compactMap { Int64($0) })
        case "trashmany": model.moveToTrash(args[1].split(separator: ",").compactMap { Int64($0) })
        case "restoremany": model.restore(args[1].split(separator: ",").compactMap { Int64($0) })
        case "purgemany": model.deletePermanently(args[1].split(separator: ",").compactMap { Int64($0) })
        case "showtrash": model.showTrash = args.count > 1 && args[1] == "1"
        case "confirmemptytrash": model.confirmEmptyTrash = true
        case "emptytrash": model.emptyTrash()
        // 删除一句（R89、design §63）：deletesegment <会议 id> <段落 id>；分割会议（R90、§64）：splitmeeting <会议 id> <段落 id>（不经过确认），
        // splitconfirm <会议 id> <段落 id>（跳出确认对话框，等于右键「从这里分成两场…」）
        case "deletesegment": model.selection = id; model.deleteSegment(Int64(args[2]) ?? 0)
        case "splitmeeting": model.selection = id; model.splitMeeting(at: Int64(args[2]) ?? 0)
        case "splitconfirm": model.selection = id; model.tab = .transcript; model.splitMeetingRequest = Int64(args[2])
        // 编辑会议（R107、design §81.6）：editmeeting <会议 id> keep=<开始>-<结束>[,…] [split=<秒>] [merge=<会议 id>[:<开始>-<结束>,…]]
        // （不经过画面和确认；merge 没给范围是整场，照会议开始的先后接）；restoreedit <会议 id>（不经过确认）、confirmrestoreedit <会议 id>；
        // editage <会议 id> <天数>（把最后编辑的时间改早，接着清一次过期的）；openedit <会议 id>（打开编辑画面）
        case "editmeeting":
            guard let id, let meeting = try? model.db.meeting(id) else { break }
            func ranges(_ text: Substring) -> [(Double, Double)] {
                text.split(separator: ",").compactMap { r in
                    let p = r.split(separator: "-").compactMap { Double($0) }
                    return p.count == 2 ? (p[0], p[1]) : nil
                }
            }
            func whole(_ m: Meeting) -> [(Double, Double)] {
                [(0, max(Double(m.durationSeconds ?? 0), ((try? model.db.segments(m.id!)) ?? []).map(\.end).max() ?? 0))]
            }
            var mine = whole(meeting)
            var cut: Double?
            var merged: (meeting: Meeting, ranges: [(Double, Double)])?
            for arg in args.dropFirst(2) {
                let value = arg.split(separator: "=", maxSplits: 1).last ?? ""
                if arg.hasPrefix("keep=") { mine = ranges(value) }
                else if arg.hasPrefix("split=") { cut = Double(value) }
                else if arg.hasPrefix("merge="), let other = Int64(value.split(separator: ":")[0]), let m = try? model.db.meeting(other) {
                    let parts = value.split(separator: ":", maxSplits: 1)
                    merged = (m, parts.count > 1 ? ranges(parts[1]) : whole(m))
                }
            }
            var pieces = mine.map { EditPlan.Piece(meetingId: id, start: $0.0, end: $0.1) }
            if let merged {
                let theirs = merged.ranges.map { EditPlan.Piece(meetingId: merged.meeting.id!, start: $0.0, end: $0.1) }
                pieces = merged.meeting.createdAt < meeting.createdAt ? theirs + pieces : pieces + theirs
            }
            model.applyMeetingEdit(id, plan: EditPlan(pieces: pieces), cut: cut)
        case "restoreedit": if let id { model.restoreMeetingEdit(id) }
        case "confirmrestoreedit": if let id { model.requestRestoreEdit(id) }
        case "editage": if let id { try? model.db.ageEdit(id, days: Double(args[2]) ?? 31); model.purgeExpiredEdits() }
        case "meetingdate":   // meetingdate <id> <yyyy-MM-dd>：改会议日期（测公司规定的资料保留，R142.2）
            if let id, args.count > 2 { try? model.db.debugSetMeetingDate(id, args[2]); model.reload() }
        case "retention":   // retention <输出.json> [往后几天]：马上套用公司规定的资料保留（可以假装是几天后）
            let now = Date().addingTimeInterval((Double(args.count > 2 ? args[2] : "0") ?? 0) * 86_400)
            let result = model.applyDeviceRetention(now: now)
            write(["ok": result != nil, "audioRemoved": result?.audioRemoved ?? [], "trashed": result?.trashed ?? []], to: args[1])
        // 本机只留最近的录音（R152、design §127）：localaudio <天数>（只改内存里的默认值，共用设置有值时以它为准）；
        // offloadnow <输出.json> [往后几天]：马上跑一轮（可以假装是几天后）；requestaudio <会议 id>：等于按会议页的「下载」
        case "localaudio": UserDefaults.standard.register(defaults: [AppSettings.localAudioDaysKey: Int(args[1]) ?? 0])
        case "offloadnow":
            let now = Date().addingTimeInterval((Double(args.count > 2 ? args[2] : "0") ?? 0) * 86_400)
            write(["ok": true, "removed": model.offloadLocalAudio(now: now)], to: args[1])
        case "requestaudio": if let id { model.downloadCloudAudio([id]) }
        case "openedit": if let id { model.requestEditMeeting(id) }
        // editorstate start=<秒> end=<秒> del=<a-b,…> sel=<a-b|none> cut=<秒|none> playhead=<秒> zoom=<倍> merge=<会议 id|none> play lines=<id,…>：
        // 直接改打开的编辑画面（背景的窗口收不到点击，截屏、验画面用）
        case "editorstate":
            guard let editor = MeetingEditor.debugCurrent else { break }
            func range(_ text: Substring) -> ClosedRange<Double>? {
                let p = text.split(separator: "-").compactMap { Double($0) }
                return p.count == 2 ? min(p[0], p[1])...max(p[0], p[1]) : nil
            }
            for arg in args.dropFirst() {
                let parts = arg.split(separator: "=", maxSplits: 1)
                let key = parts[0], value = parts.count > 1 ? parts[1] : ""
                switch key {
                case "start": editor.debugSet(start: Double(value), end: nil, deleted: nil, selection: nil, cut: nil)
                case "end": editor.debugSet(start: nil, end: Double(value), deleted: nil, selection: nil, cut: nil)
                case "del": editor.debugSet(start: nil, end: nil, deleted: value.split(separator: ",").compactMap(range), selection: nil, cut: nil)
                case "sel": editor.debugSet(start: nil, end: nil, deleted: nil, selection: .some(range(value)), cut: nil)
                case "cut": editor.debugSet(start: nil, end: nil, deleted: nil, selection: nil, cut: .some(Double(value)))
                case "playhead": editor.playhead = Double(value) ?? 0
                case "zoom": editor.zoom = Double(value) ?? 1
                case "lines": editor.selectedLines = Set(value.split(separator: ",").compactMap { Int64($0) })
                case "merge":
                    if let other = Int64(value), let m = try? model.db.meeting(other) { editor.merge(with: m, db: model.db) }
                    else { editor.unmerge(db: model.db) }
                case "swap": editor.swapMergeOrder(db: model.db)   // 合并时对调先后（R107.11）
                case "play": editor.togglePlay()
                default: break
                }
            }
        case "reviewexpand":
            // reviewexpand <会议 id> <summary|decisions|actionItems|openQuestions|topic|custom|person> <位置> [第二个位置]：
            // 等于点那一条记录旁的待确认标记（R41.2）；位置给 - 就收合。窗口不在目前的桌面时 press 按不到标记，用这个
            model.selection = id
            let a = Int(args.count > 3 ? args[3] : "") ?? 0, b = Int(args.count > 4 ? args[4] : "") ?? 0
            let ref: NoteItemRef? = switch args[2] {
            case "summary": .summary(a)
            case "decisions": .decisions(a)
            case "actionItems": .actionItems(a)
            case "openQuestions": .openQuestions(a)
            case "topic": .topicPoint(a, b)
            case "custom": .custom(a, b)
            case "person": .person(a, b)
            default: nil
            }
            model.reviewDraft?.expanded = ref
        case "reviewanswer":   // reviewanswer <会议 id> <题号> <回答>：等于在待确认的那一题打字，还没送出（GitHub #41）
            model.selection = id
            if let index = Int(args[2]) { model.reviewDraft?.answers[index] = args.count > 3 ? args[3] : "" }
        case "reviewsubmit":   // reviewsubmit <会议 id> [段落 位置 [第二个位置]]：等于按待确认标签页的「送出」；给了段落就是按那一条卡片的「送出」（只送那几题）
            model.selection = id
            if args.count > 3 {
                let a = Int(args[3]) ?? 0, b = Int(args.count > 4 ? args[4] : "") ?? 0
                let ref: NoteItemRef? = switch args[2] {
                case "summary": .summary(a)
                case "decisions": .decisions(a)
                case "actionItems": .actionItems(a)
                case "openQuestions": .openQuestions(a)
                case "topic": .topicPoint(a, b)
                case "custom": .custom(a, b)
                case "person": .person(a, b)
                default: nil
                }
                model.submitReviewDraft(only: Set(ref.flatMap { model.detail?.reviewLinks[$0] } ?? []))
            } else {
                model.submitReviewDraft()
            }
        case "reviewskipall":   // reviewskipall <会议 id>：等于按待确认标签页的「全部略过」（R41.5）
            model.selection = id
            let questions = model.detail.map { detail in (detail.notes?.reviewItems.indices ?? 0..<0).filter { !detail.revisingReviewItems.contains($0) } } ?? []
            model.reviewDraft?.skipAllUnanswered(questions: questions,
                                                 speakers: model.detail.map { Array($0.speakerSuggestions.keys) } ?? [])
        case "review":
            // review <id> <答案 JSON：{"0":"答案"}> <略过的题号，逗号分隔>
            model.selection = id
            let answers = (try? JSONDecoder().decode([String: String].self, from: Data(args[2].utf8))) ?? [:]
            let dismissed = Set(args[3].split(separator: ",").compactMap { Int($0) })
            model.submitReview(answers: Dictionary(uniqueKeysWithValues: answers.compactMap { k, v in Int(k).map { ($0, v) } }),
                               dismissed: dismissed)
        // notesversion <会议 id> <版本 id|current>：等于在「版本记录」选那一版；usenotesversion：等于按「改用这一版」（design §89）
        case "notesversion":
            model.selection = id
            let versionId = args.count > 2 ? Int64(args[2]) : nil
            model.viewingNotes = versionId.flatMap { v in ((try? model.db.notesHistory(id ?? 0)) ?? []).first { $0.versionId == v } }
        case "usenotesversion": model.useViewedNotesVersion()
        case "morereview": model.selection = id; model.findMoreReview()   // morereview <会议 id>：等于按「再找不确定的地方」（design §88）
        case "replace":
            model.selection = id
            let result = model.replace(find: args[2], with: args[3], addToGlossary: args[4] == "1")
            write(["segmentsChanged": result?.segmentsChanged ?? -1, "notesChanged": result?.notesChanged ?? false], to: args[5])
        case "segment": model.updateSegment(id ?? 0, text: args[2])
        case "speaker":   // speaker <会议 id> <说话者> <名字> [learn=0|1]：learn 是「用这段声音认得他」（design §104.4）
            model.selection = id
            let learn = args.first { $0.hasPrefix("learn=") }.map { $0 == "learn=1" }
            model.renameSpeaker(Int(args[2]) ?? 1, to: args[3], learnVoice: learn)
        case "meetingvoice":   // meetingvoice <人的 id> <会议 id> on|off：人物页的「用／不要用这场的声音认他」（design §104.4）
            if let person = Int64(args[1]), let meeting = Int64(args[2]).flatMap({ try? model.db.meeting($0) }) {
                model.setMeetingVoice(personId: person, meeting: meeting, on: args[3] == "on")
            }
        case "personmeetings":   // personmeetings <人的 id> <输出.json>：人物页的会议，含 usesVoice、canUseVoice、voiceMeetings
            let person = Int64(args[1]) ?? 0
            let overview = (try? model.db.peopleOverview())?.first { $0.id == person }
            write(["voiceMeetings": overview?.voiceMeetings ?? -1,
                   "meetings": ((try? model.db.personMeetings(person)) ?? []).map {
                       ["meetingId": $0.id, "usesVoice": $0.usesVoice, "canUseVoice": $0.canUseVoice] as [String: Any] }], to: args[2])
        // 声纹（design §21.4）：notthis <会议 id> <说话者>（不是他）；people <输出.json>；personrename <id> <名字>；
        // persondelete <id>；peopledeleteall
        case "notthis": model.selection = id; model.rejectVoiceprintMatch(Int(args[2]) ?? 1)
        // speakerreview <会议 id> <回答 JSON：{"说话者编号":"是"|"不是，名字"}> <略过的说话者，逐号分隔>：等于在待确认送出说话者的题目（R33.2）
        case "speakerreview":
            model.selection = id
            let answers = (try? JSONDecoder().decode([String: String].self, from: Data(args[2].utf8))) ?? [:]
            model.answerSpeakerQuestions(Dictionary(uniqueKeysWithValues: answers.compactMap { k, v in Int(k).map { ($0, v) } }),
                                         skipped: Set(args[3].split(separator: ",").compactMap { Int($0) }))
        // 猜说话者（design §21.5）：namespeakers <会议 id>（排工作）；applysuggestion、dismisssuggestion <会议 id> <说话者>；
        // applyallsuggestions <会议 id>
        // 对会议提问（design §21.8）：ask <会议 id> <问题>；askall <all|folder|recent> <问题>；
        // questions <会议 id|all> <输出.json>；cancelask
        case "ask": model.selection = id; model.loadMeetingQuestions(id ?? 0); model.askMeeting(args[2])
        case "askall": model.loadAllQuestions(); model.askAll(args[2], scope: AskScope(rawValue: args[1]) ?? .all)
        case "questions":
            let list = args[1] == "all" ? ((try? model.db.questions(meetingId: nil)) ?? []) : ((try? model.db.questions(meetingId: Int64(args[1]))) ?? [])
            let phase: String = switch model.askPhase {
            case .keywords: "keywords"
            case .answering(_, let count): "answering:\(count)"
            case nil: ""
            }
            // 正在回答的一半的回答、失败的那一题、放回输入框的问题（design §136.7）
            let target: AskTarget = args[1] == "all" ? .all : .meeting(Int64(args[1]) ?? 0)
            let request = (model.askStream.request ?? model.askFailure?.request).flatMap { $0.target == target ? $0 : nil }
            let draft = model.askStream.draft
            let stream: [String: Any] = model.askStream.request.map { request in
                ["question": request.question, "replacing": request.replacing ?? -1, "answer": draft?.answer ?? "",
                 "points": draft?.points?.count ?? 0, "suggestions": draft?.suggestions?.count ?? 0, "citations": draft?.citations.count ?? 0]
            } ?? [:]
            let failure: [String: Any] = model.askFailure.map { ["question": $0.request.question, "message": $0.message, "replacing": $0.request.replacing ?? -1] } ?? [:]
            write(["asking": model.asking != nil, "askPhase": phase, "stream": stream, "failure": failure,
                   "pendingQuestion": request?.question ?? "", "progress": request?.phase.label ?? "",
                   "phase": request.map { String(describing: $0.phase) } ?? "",
                   "visibleQuestions": (args[1] == "all" ? model.allQuestions : model.meetingQuestions).map(\.question),
                   "restore": model.askRestore?.question ?? "",
                   "questions": list.map { ["id": $0.id ?? -1, "question": $0.question, "scope": $0.scope, "provider": $0.provider,
                                            "answer": (try? JSONSerialization.jsonObject(with: Data($0.answer.utf8))) ?? [:]] }],
                  to: args[2])
        case "cancelask": model.cancelAsk()
        // 停止、重试、重新回答、删除一题、拷贝回答（design §136.7）：askstop；askretry；reanswer <问答 id>；askdelete <问答 id>；
        // askcopy <问答 id> <输出.json>（要用 -debugCaptureClipboard YES 开，不碰用户的剪贴板）；livequick <1～4>（录音中的常用问题）
        case "askstop": model.stopAsk()
        case "askretry", "retryask": model.retryAsk()
        case "reanswer", "askdelete", "askcopy":
            guard args.count > 1, let qid = Int64(args[1]), let record = try? model.db.question(id: qid) else { break }
            switch args[0] {
            case "reanswer": model.reanswer(record)
            case "askdelete": model.deleteQuestion(record)
            default:
                model.debugClipboard = nil
                model.copyAnswer(record)
                if args.count > 2 { write(["text": model.debugClipboard ?? ""], to: args[2]) }
            }
        case "livequick":
            if args.count > 1, let n = Int(args[1]), LiveAsk.quickQuestions.indices.contains(n - 1) { model.askLive(LiveAsk.quickQuestions[n - 1].question) }
        // 录音中提问（design §129.3）：liveask <问题>（等于在录音画面的提问按送出）；livejump <时间>（等于点回答里出处的时间点）；
        // recordingtab notes|ask（等于按右栏的标签页）
        case "liveask": model.askLive(args.dropFirst().joined(separator: " "))
        case "livejump": if args.count > 1 { model.jumpLive(to: args[1]) }
        case "recordingtab": if args.count > 1, let tab = RecordingSideTab(rawValue: args[1]) { model.recordingSideTab = tab }
        // 检测会议（design §21.7）：meetingapp <bundleID> start|stop；meetingprompts <输出.json>；meetingaction <按钮>
        case "meetingapp": model.meetingDetector.simulated[args[1]] = args[2] == "start"
        case "meetingprompts":
            let current = RecordingIsland.isEnabled ? RecordingIsland.shared.state.prompt?.prompt : MeetingPromptPanel.shared.current
            let text: String
            switch current {
            case .start(let app): text = "start:\(app.bundleID)"
            case .stop(let app): text = "stop:\(app.bundleID)"
            case nil:
                // 会议的提醒以外，开着的是定时停止的倒数（R110.3）
                let stopTimer = RecordingIsland.isEnabled ? RecordingIsland.shared.state.prompt != nil : MeetingPromptPanel.shared.showsStopTimer
                text = stopTimer ? "stoptimer" : ""
            }
            let actions = RecordingIsland.isEnabled ? (RecordingIsland.shared.state.prompt?.actions.map(\.id) ?? []).sorted()
                : MeetingPromptPanel.shared.actions.keys.sorted()
            write(["prompt": text, "actions": actions, "muted": MeetingDetector.muted,
                   "countdown": model.meetingEndDeadline.map { max(0, $0.timeIntervalSinceNow) } ?? -1,
                   "recording": model.recorder.isRecording], to: args[1])
        case "meetingaction": RecordingIsland.isEnabled ? RecordingIsland.shared.perform(args[1]) : MeetingPromptPanel.shared.perform(args[1])
        // 实时翻译、字幕窗口（design §106.8）
        case "subtitle":   // subtitle on|off|toggle|hotkey
            switch args.count > 1 ? args[1] : "toggle" {
            case "on": model.setSubtitles(true)
            case "off": model.setSubtitles(false)
            case "hotkey": GlobalHotKey.shared.fireSubtitle()   // 等于在别的 app 按 ⌃⌥⌘T
            default: model.toggleSubtitles()
            }
        case "translationdisplay":   // translationdisplay translationFirst|originalFirst|translationOnly
            if args.count > 1, TranslationDisplay(rawValue: args[1]) != nil { UserDefaults.standard.set(args[1], forKey: AppSettings.translationDisplayKey) }
        case "dropdown":   // dropdown <名字>：打开画面上的下拉按钮（自己画的菜单，design §79.5）；dropdown list <输出.json>：列出画面上有哪些
            if args.count > 2, args[1] == "list" { write(["names": FloatingMenuDropdownRegistry.shared.names], to: args[2]) }
            else if args.count > 1 { _ = FloatingMenuDropdownRegistry.shared.open(args.dropFirst().joined(separator: " ")) }
        case "translationoffer":   // translationoffer yes|no：按第一次问的提示列的「翻译」「不用」
            model.setTranslation(args.count > 1 && args[1] == "yes")
        case "island":   // island hover on|off：等于鼠标移到录音岛上、移开（design §57.3）
            // island setting on|off：等于设置页的「在屏幕上方显示录音岛」（写 UserDefaults；共用设置，只在改过 bundle id 的复本用）
            if args.count > 2, args[1] == "setting" {
                UserDefaults.standard.set(args[2] == "on", forKey: AppSettings.recordingIslandKey)
                RecordingIsland.shared.update()
            }
            // island hover on|off：等于鼠标移上去、移开（on 同真的滑过：窗口先放大再展开，RecordingIsland.expand）
            if args.count > 2, args[1] == "hover" {
                if args[2] == "on" {
                    RecordingIsland.shared.expand { RecordingIsland.shared.state.hover = true; RecordingIsland.shared.update() }
                } else {
                    RecordingIsland.shared.state.hover = false
                    RecordingIsland.shared.update()
                }
            }
        // reportinfo <输出.json>：回报问题会附上的内容和网址（不打开浏览器、不动剪贴板，design §21.9）
        case "reportinfo":
            let text = ProblemReport.text(db: model.db)
            write(["text": text, "url": ProblemReport.url(body: text)?.absoluteString ?? "", "issuesURL": ProblemReport.issuesURL], to: args[1])
        // rediarize <会议 id> <人数|auto>：等于在选人数的窗口按「开始」；rediarizerequest <会议 id>：等于按「更多 → 重新识别说话者…」
        case "rediarize": if let id { model.rediarize(meetingId: id, minSpeakers: args[2] == "auto" ? nil : Int(args[2])) }
        case "rediarizerequest": model.selection = id; model.requestRediarize()
        // 说话者的修正（design §24.6）：mergespeaker <会议 id> <来源> <目标>；reassign <会议 id> <说话者|new> <段落 id…>；undospeaker <会议 id>；
        // speakerhint <会议 id> dismiss：等于按「不用了」
        case "mergespeaker": model.selection = id; model.mergeSpeaker(Int(args[2]) ?? 0, into: Int(args[3]) ?? 0)
        case "reassign":
            model.selection = id
            model.reassignSegments(args.dropFirst(3).compactMap { Int64($0) }, to: args[2] == "new" ? nil : Int(args[2]))
        case "undospeaker": model.selection = id; model.undoSpeakerEdit()
        case "splitmode":   // splitmode <会议 id> <段落 id>：逐字稿进入拆成两句的模式（等于右键「拆成两句…」）
            model.selection = id
            model.tab = .transcript
            model.splitRequest = Int64(args[2])
        case "splitcaret":   // splitcaret <UTF-16 位置>：拆开模式的文字框把光标放到这里（背景的窗口点不到文字框，design §46.2）
            func find(_ view: NSView) -> NSTextView? {
                if let text = view as? NSTextView, text.accessibilityLabel() == String(localized: "要拆开的句子") { return text }
                return view.subviews.lazy.compactMap(find).first
            }
            if let content = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.contentView, let text = find(content) {
                text.setSelectedRange(NSRange(location: Int(args[1]) ?? 0, length: 0))
            }
        case "splitsegment":   // splitsegment <会议 id> <段落 id> <UTF-16 位置> <说话者|new> [前半句的说话者|new]：拆成两句（design §46.2）
            model.selection = id
            let head: Int?? = args.count > 5 ? .some(args[5] == "new" ? nil : Int(args[5])) : nil
            model.splitSegment(Int64(args[2]) ?? 0, at: Int(args[3]) ?? 0, to: args[4] == "new" ? nil : Int(args[4]), headTo: head)
        case "speakerhint": model.selection = id; if args.count > 2, args[2] == "dismiss" { model.dismissSpeakerHint() }
        case "minspeakers": model.selection = id; model.setMinSpeakers(args[2] == "auto" ? nil : Int(args[2]))   // 录音中的「人数」菜单（design §26.2）
        case "levelhint": if args.count > 1, args[1] == "dismiss" { model.recorder.dismissLevelHint() }   // 收音提醒按「知道了」
        // 麦克风（design §38.7）：fakemic <名称> <bluetooth 0|1> [内置麦克风的名称]｜off：加假的麦克风（只在内存），
        // 第一支当成系统默认；micswitch <uid|default>：等于在录音画面选一支；michint dismiss：蓝牙提示按「知道了」
        case "fakemic":
            let monitor = MicrophoneMonitor.shared
            if args.count < 3 || args[1] == "off" {
                monitor.fakeDefault = nil
                monitor.fakes = []
            } else {
                var fakes = [AudioDevices.Device(uid: "fake-mic-1", name: args[1],
                                                 transport: args[2] == "1" ? kAudioDeviceTransportTypeBluetooth : kAudioDeviceTransportTypeUSB)]
                if args.count > 3 { fakes.append(AudioDevices.Device(uid: "fake-mic-builtin", name: args[3], transport: kAudioDeviceTransportTypeBuiltIn)) }
                monitor.fakes = fakes
                monitor.fakeDefault = "fake-mic-1"
            }
        case "micswitch": model.switchMicrophone(args[1] == "default" ? "" : args[1])
        case "michint": if args.count > 1, args[1] == "dismiss" { model.recorder.dismissMicHint() }
        // textsize <−1～5|bigger|smaller|actual>：会议内容的文字大小（design §38.7；写共用设置，测完 defaults delete contentTextSize）
        case "textsize":
            switch args[1] {
            case "bigger": TextSize.change(1)
            case "smaller": TextSize.change(-1)
            case "actual": TextSize.change(nil)
            default: UserDefaults.standard.set(Int(args[1]) ?? 0, forKey: AppSettings.textSizeKey)
            }
        case "namespeakers": if let id { try? model.db.enqueue(id, kind: .nameSpeakers); model.runner.wake() }
        case "applysuggestion": model.selection = id; model.applySpeakerSuggestion(Int(args[2]) ?? 1)
        case "dismisssuggestion": model.selection = id; model.dismissSpeakerSuggestion(Int(args[2]) ?? 1)
        case "applyallsuggestions": model.selection = id; model.applyAllSpeakerSuggestions()
        case "people":
            model.reloadPeople()
            write(["people": model.people.map { ["id": $0.id, "name": $0.name, "voiceprints": $0.voiceprintCount,
                                                 "lastTitle": $0.lastMeetingTitle ?? "", "lastDate": $0.lastMeetingDate ?? ""] }], to: args[1])
        case "personrename": if let id { model.renamePerson(id, to: args[2]) }
        case "persondelete": if let id { model.deletePerson(id) }
        case "personremove": model.confirmRemovePerson = id   // 等于选了「移除这个人…」（R85.7），打开确认
        case "personrenameui":   // 等于选了「改名…」（更多、侧栏右键，R85.7）：选那个人、打开铅笔下面的输入框
            model.sidebarMode = .people
            model.selectedPerson = id
            if let id { model.renameTarget = .person(id) }
        case "peopledeleteall": model.deleteAllPeople()
        case "template": model.selection = id; model.setTemplate(args[2])
        case "language": model.selection = id; model.setMeetingLanguage(MeetingLanguage(rawValue: args[2]) ?? .zh)
        case "transcribe-eval": transcribeEval(audio: args[1], options: args[2], output: args[3])   // design §17.1
        case "echo-eval": echoEval(audio: args[1], output: args[2], report: args[3])   // design §97.5
        case "dump-golden": GoldenDump.run(fixtures: args[1], output: args[2])   // design-windows §4.1
        case "seedfixtures": GoldenDump.seed(fixtures: args[1], keys: Array(args.dropFirst(2)), into: model)   // 本地 MCP 的示范会议（design §44.6）
        case "mcpsetup":   // mcpsetup claudecode|codex|desktop <输出.json>：等于按设置页的「加到…」（design §44.6）
            let output = args.count > 2 ? args[2] : nil
            Task {
                let r: MCPSetup.Outcome
                switch args.count > 1 ? args[1] : "" {
                case "claudecode": r = await MCPSetup.addToClaudeCode()
                case "codex": r = await MCPSetup.addToCodex()
                default: r = MCPSetup.addToClaudeDesktop()
                }
                if let output { write(["ok": r.ok, "message": r.message], to: output) }
            }
        case "mcpcopy":   // mcpcopy command|json：等于按设置页「复制」菜单的「复制 Claude Code 命令」「复制设置（JSON）」（design §44.6）
            MCPSetup.copy(args.count > 1 && args[1] == "json" ? .configJSON : .claudeCodeCommand)
        case "unquarantine":   // unquarantine <app 的路径> <输出.json>：对那个 bundle 跑拿掉隔离属性（D150）
            write(["removed": MCPSetup.removeQuarantine(in: URL(fileURLWithPath: args[1]))], to: args[2])
        case "openlink":   // openlink <shiyin://open?…>：等于点了 AI 工具给的会议链接（design §44.5），不拉到前面
            if let url = URL(string: args[1]), let target = MeetingLink.parse(url) {
                model.openMeetingLink(target.meetingId, seconds: target.seconds, activate: false)
            }
        case "segment-embed": segmentEmbed(audio: args[1], spans: args[2], output: args[3], batched: args.count > 4 ? Int(args[4]) : nil)   // design §6.3.2
        case "correct-eval": correctEval(input: args[1], options: args[2], output: args[3])          // design §17.4
        case "detect-eval": detectEval(audio: args[1], start: Double(args[2]) ?? 0, output: args[3])  // design §18.8
        case "checktranscript": model.selection = id; model.checkTranscript()
        case "correction":   // correction accept|reject|revert <校正 id>
            if let cid = Int64(args[2]) {
                switch args[1] {
                case "accept": model.acceptCorrection(cid)
                case "reject": model.rejectCorrection(cid)
                default: model.revertCorrection(cid)
                }
            }
        // correctiongroups <会议 id> <输出.json>：校正列「依词处理」看到的组；
        // correctiongroup <会议 id> accept|reject <第几组>：等于按那一组的「接受 N 处」「忽略」（design §21.11）
        case "correctiongroups":
            model.selection = id
            let groups = model.detail?.correctionGroups ?? []
            write(["groups": groups.map { ["original": $0[0].original, "suggestion": $0[0].suggestion, "count": $0.count,
                                           "segments": $0.map(\.segmentId)] }], to: args[2])
        case "correctiongroup":
            model.selection = id
            let groups = model.detail?.correctionGroups ?? []
            if let index = Int(args[3]), groups.indices.contains(index) {
                let ids = groups[index].compactMap(\.id)
                args[2] == "accept" ? model.acceptCorrections(ids) : model.rejectCorrections(ids)
            }
        case "corrections":  // corrections <会议 id> accept|reject：全部接受或全部忽略
            model.selection = id
            if args[2] == "accept" { model.acceptAllCorrections() } else { model.rejectAllCorrections() }
        case "editnotes":
            // editnotes <id> <会议记录 JSON>
            model.selection = id
            if let notes = try? JSONDecoder().decode(MeetingNotes.self, from: Data(args[2].utf8)) { model.saveEditedNotes(notes, meetingId: id ?? 0) }
        case "usernotes": model.selection = id; model.updateUserNotes(args[2])
        case "notesexpand": withAnimation(.easeInOut(duration: 0.15)) { model.userNotesExpanded.toggle() }   // 等于按逐字稿上面的「写笔记」（同一段动画，GitHub #66）
        // notestype <文字>：在画面上的笔记输入框（TextEditor 背后的 NSTextView）结尾打字，跟键盘打字走同一条路，
        // 屏幕上锁、窗口在别的桌面时也能用；notesvalue <输出.json>：输入框目前显示的内容（design §20.4）
        case "notestype":
            guard let textView = notesTextView() else { break }
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.insertText(args[1], replacementRange: textView.selectedRange())
        case "topichover": model.debugTopicHover = args.count > 1 ? Int(args[1]) : nil   // topichover <第几段|off>：当成滑过议题带的那一段（design §87）
        case "notesvalue": write(["found": notesTextView() != nil, "text": notesTextView()?.string ?? ""], to: args[1])
        // fieldtype <提示字> <文字>：提示字相符的单行输入框（例如「搜索逐字稿」）换成这段文字。走字段编辑器的 insertText，
        // 不经过输入法（逐字稿搜索的上一个、下一个，design §85）
        case "fieldtype":
            func find(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable, field.placeholderString == args[1] { return field }
                return view.subviews.lazy.compactMap(find).first
            }
            guard args.count > 2, let field = NSApp.windows.lazy.filter(\.isVisible).compactMap({ $0.contentView.flatMap(find) }).first,
                  field.window?.makeFirstResponder(field) == true, let editor = field.currentEditor() as? NSTextView else { break }
            editor.selectAll(nil)
            editor.insertText(args[2], replacementRange: editor.selectedRange())
        // press <标签> [第几个，从 0 开始] [结果.json]：在 app 内走辅助功能的组件树，按下标签相符的按钮。
        // 跟从外面用 AX 按的是同一条路，屏幕上锁、窗口在别的桌面时也能用
        case "metrics":   // metrics <输出.json> [reset]：性能计数（design §21.12）；加 reset 读完归零
            write(DebugMetrics.snapshot, to: args[1])
            if args.count > 2 && args[2] == "reset" { DebugMetrics.reset() }
        // 输入框（design §21.15 验证用，屏幕上锁、窗口在别的桌面时也能用）：用提示文字找 SwiftUI TextField 背后的 NSTextField
        // typefield <提示文字> <文字> [第几个]：在结尾打字；fieldvalue <提示文字> <输出.json> [第几个]；submitfield <提示文字> [第几个]：按 Return
        case "typefield":
            guard let field = textField(placeholder: args[1], index: args.count > 3 ? Int(args[3]) ?? 0 : 0) else { break }
            // 已经在打字的话不重新交焦点：每个字都 makeFirstResponder 会让整个窗口的焦点跟着更新，量打字速度时不准（GitHub #66）
            if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
            if let editor = field.currentEditor() as? NSTextView {
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                editor.insertText(args[2], replacementRange: editor.selectedRange())
            }
        case "fieldvalue":
            let field = textField(placeholder: args[1], index: args.count > 3 ? Int(args[3]) ?? 0 : 0)
            write(["found": field != nil, "text": field?.stringValue ?? ""], to: args[2])
        case "submitfield":
            guard let field = textField(placeholder: args[1], index: args.count > 2 ? Int(args[2]) ?? 0 : 0) else { break }
            field.window?.makeFirstResponder(field)
            field.currentEditor()?.insertNewline(nil)
        case "editsegment": model.debugEditSegment = id   // editsegment <段落 id>：等于点那一段开始编辑
        case "settingsaction": model.debugSettingsAction = Array(args.dropFirst())   // settingsaction pickmodel | savekey <key>（设置页要开着）
        // voiceprint-eval <设置.json> <输出.json>：设置是 [{"file": 音档, "name": 名称}]；每个文件跑说话者识别，
        // 输出每位说话者的声纹、说话秒数、说话的时段，用来跟 AMI 标注比对、决定门槛（design §21.4.1）
        // 设置的每一项可以加 threshold、minSpeakers、numSpeakers（字符串）换分群设置，比较分出几个人；dump（路径）倒出每个片段的声纹
        // model：standard、nemotron（R87，design §61.2；没写时用标准的）
        case "voiceprint-eval":
            let config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1])))) as? [[String: String]] ?? []
            let output = args[2]
            Task {
                var results: [[String: Any]] = []
                for item in config {
                    guard let file = item["file"] else { continue }
                    let started = Date()
                    do {
                        let samples = try await AudioDecoder.decode(URL(fileURLWithPath: file))
                        var clustering: OfflineDiarizerConfig.Clustering?
                        if item["threshold"] != nil || item["minSpeakers"] != nil || item["numSpeakers"] != nil {
                            var c = OfflineDiarizerConfig.Clustering.community
                            if let t = item["threshold"].flatMap(Double.init) { c.threshold = t }
                            c.minSpeakers = item["minSpeakers"].flatMap(Int.init)
                            c.numSpeakers = item["numSpeakers"].flatMap(Int.init)
                            clustering = c
                        }
                        // 短句的实验：zeroVote（重新嵌入没人认领的片段，最短秒数）、minSegment（算声纹的最短秒数）、step（窗口步距比例）
                        var config: OfflineDiarizerConfig?
                        if item["zeroVote"] != nil || item["minSegment"] != nil || item["step"] != nil || item["legacy"] != nil {
                            // legacy：改之前的设置（FluidAudio 的默认），跟现在比
                            var c = item["legacy"] != nil ? OfflineDiarizerConfig(clustering: clustering ?? .community, exposeChunkEmbeddings: true)
                                : Diarizer.config(clustering: clustering ?? .community)
                            if let v = item["zeroVote"].flatMap(Double.init) { c.zeroVoteReembed = .init(enabled: true, minDurationSeconds: v) }
                            if let v = item["minSegment"].flatMap(Double.init) { c.embedding.minSegmentDurationSeconds = v }
                            if let v = item["step"].flatMap(Double.init) { c.segmentation.stepRatio = v }
                            config = c
                        }
                        let diarization = try await Diarizer.diarize(samples: samples, minSpeakers: item["minSpeakers"].flatMap(Int.init),
                                                                     clustering: clustering, config: config,
                                                                     model: Diarizer.Model(rawValue: item["model"] ?? "") ?? .standard) { _ in }
                        // dump：<路径>.f32 是每个片段的声纹（256 个 Float32 一笔），<路径>.json 是对应的群、片段、片段里的说话者
                        if let dump = item["dump"] {
                            var floats: [Float] = []
                            for chunk in diarization.chunks { floats += chunk.embedding256 }
                            try floats.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: dump + ".f32"))
                            write(["cluster": diarization.chunks.map(\.speakerId), "chunk": diarization.chunks.map(\.chunkIndex),
                                   "local": diarization.chunks.map(\.speakerIndex), "start": diarization.chunks.map(\.startTimeSeconds),
                                   "end": diarization.chunks.map(\.endTimeSeconds)], to: dump + ".json")
                        }
                        // Nemotron-3 的说话者不一定有声纹（§61.2）：说过话的都列
                        let numbers = Set(diarization.turns.map(\.speaker)).union(diarization.voiceprints.keys).sorted()
                        let speakers: [[String: Any]] = numbers.map { number in
                            ["number": number, "seconds": diarization.speechSeconds[number] ?? 0,
                             "embedding": diarization.voiceprints[number] ?? [],
                             "turns": diarization.turns.filter { $0.speaker == number }.map { [$0.start, $0.end] }]
                        }
                        results.append(["name": item["name"] ?? file, "seconds": Double(samples.count) / AudioDecoder.sampleRate,
                                        "model": diarization.model.rawValue,
                                        "elapsed": Date().timeIntervalSince(started), "speakers": speakers,
                                        "collisionRate": diarization.quality?.collisionRate ?? -1,
                                        "multiSpeakerChunks": diarization.quality?.multiSpeakerChunks ?? -1,
                                        "cohesion": diarization.quality?.cohesion ?? -1,
                                        "mergeRisk": diarization.quality?.mergeRisk ?? -1])
                    } catch {
                        results.append(["name": item["name"] ?? file, "error": error.localizedDescription])
                    }
                    write(["done": results.count, "total": config.count, "results": results], to: output)
                }
            }
        case "windowsize":   // windowsize <宽> <高>：把主窗口的内容区设成这个大小（点）。官网截屏用（website.md §16）：窗口在别的桌面时 AX 改不了大小，screencapture -l 照样截得到
            if let w = Double(args[1]), let h = Double(args[2]),
               let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue == "main" }) ?? NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 }) {
                window.setContentSize(NSSize(width: w, height: h))
            }
        case "windoworigin":   // windoworigin <x> <y>：把主窗口的左下角搬到屏幕上这一点（左下原点）。验证菜单在屏幕边缘的位置用（GitHub #44）
            if args.count > 2, let x = Double(args[1]), let y = Double(args[2]),
               let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue == "main" }) ?? NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 }) {
                window.setFrameOrigin(NSPoint(x: x, y: y))
            }
        case "summon":   // summon：把拾音的窗口移到目前的桌面、放到最前面（真的画面上用辅助功能测试时，窗口在别的桌面会按不到）
            for window in NSApp.windows where window.isVisible && window.frame.width > 400 {
                // preview 的窗口本来就在每个桌面：再加 moveToActiveSpace 会被 AppKit 丢例外、整个 app 当掉（2026-10-29）
                if window.collectionBehavior.contains(.canJoinAllSpaces) {
                    window.makeKeyAndOrderFront(nil)
                    continue
                }
                window.collectionBehavior.insert(.moveToActiveSpace)
                window.makeKeyAndOrderFront(nil)
                window.collectionBehavior.remove(.moveToActiveSpace)
            }
            NSApp.activate()
        case "livescroll":   // livescroll <0～1>：把录音画面的实时逐字稿卷到这个位置（0 是最上面），等于拖滚动条（design §25）
            let fraction = CGFloat(Double(args[1]) ?? 0)
            func scrollViews(_ view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            for window in NSApp.windows where window.isVisible {
                for scroll in scrollViews(window.contentView ?? NSView())
                where !(scroll.documentView is NSTextView) && !(scroll.documentView is NSTableView) {
                    guard let document = scroll.documentView else { continue }
                    let range = max(0, document.frame.height - scroll.contentView.bounds.height)
                    let y = document.isFlipped ? range * fraction : range * (1 - fraction)
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
        case "offline":   // offline on|off|system：当成没有网络、有网络、照这台电脑真的状态（R164；执行中切换，不写共用设置）
            NetworkStatus.testOverride = args.count > 1 ? (args[1] == "on" ? true : args[1] == "off" ? false : nil) : nil
        case "micpause": model.recorder.setMicPaused(args.count > 1 && args[1] == "on")   // micpause on|off：等于按录音画面的麦克风图标（design §90）
        case "livestress":   // livestress <秒> <每秒几行>：录音中一直塞长短不一（4～300 字）的假实时文字、偶尔一次好几行，未定稿的字每秒变 20 次，偶尔往上卷再回到底部（design §25）
            let seconds = Double(args[1]) ?? 60, perSecond = max(Double(args.count > 2 ? args[2] : "") ?? 3, 0.5)
            let recorder = model.recorder
            Task { @MainActor in
                let words = Array("今天的会议先确认上周的进度然后讨论下一季的预算分配和人力安排还有新产品的上市时间表")
                func sentence() -> String {
                    let length = Bool.random() ? Int.random(in: 4...30) : Int.random(in: 30...300)
                    return String((0..<length).map { _ in words.randomElement()! })
                }
                let start = Date()
                var nextLine = Date(), nextScroll = Date().addingTimeInterval(7), volatile = ""
                while Date().timeIntervalSince(start) < seconds && recorder.isRecording {
                    try? await Task.sleep(for: .milliseconds(50))
                    if Date() >= nextLine {
                        for _ in 0..<(Int.random(in: 0..<6) == 0 ? Int.random(in: 2...5) : 1) {
                            recorder.injectLive(final: volatile + sentence(), volatile: "")
                        }
                        volatile = ""
                        nextLine = Date().addingTimeInterval(1 / perSecond)
                    } else {
                        volatile += String((0..<Int.random(in: 1...8)).map { _ in words.randomElement()! })
                        recorder.injectLive(final: nil, volatile: volatile)
                    }
                    if Date() >= nextScroll {   // 往上卷一点，2 秒后回到底部（同「回到最新」前用户自己卷回去）
                        Self.handle(["livescroll", String(Double.random(in: 0.3...0.95))])
                        try? await Task.sleep(for: .seconds(2))
                        Self.handle(["livescroll", "1"])
                        nextScroll = Date().addingTimeInterval(Double.random(in: 3...9))
                    }
                }
            }
        case "axdump":   // axdump <输出.txt>：倒出辅助功能的组件树（角色、标签），找 press 要用的标签
            var lines: [String] = []
            func dump(_ element: NSAccessibilityProtocol, depth: Int) {
                guard depth < 80 else { return }
                lines.append(String(repeating: "  ", count: depth) + "\(element.accessibilityRole()?.rawValue ?? "?") label=\(element.accessibilityLabel() ?? "") title=\(element.accessibilityTitle() ?? "")")
                for child in element.accessibilityChildren() ?? [] {
                    if let child = child as? NSAccessibilityProtocol { dump(child, depth: depth + 1) }
                }
            }
            for window in NSApp.windows where window.isVisible { dump(window, depth: 0) }
            try? lines.joined(separator: "\n").write(toFile: args[1], atomically: true, encoding: .utf8)
        case "press":
            let matches = accessibilityButtons(label: args[1])
            let index = args.count > 2 ? Int(args[2]) ?? 0 : 0
            let pressed = matches.indices.contains(index) && matches[index].accessibilityPerformPress()
            if args.count > 3 { write(["found": matches.count, "pressed": pressed], to: args[3]) }
        // clickat <x> <y> [窗口 id]：在窗口里点一下（点，左上原点，含标题列；默认主窗口）。直接交给 NSWindow.sendEvent，
        // 走 AppKit、SwiftUI 正常的点击判断，窗口在别的桌面（例如用户在全屏幕的 app）也点得到，不碰用户的鼠标
        case "clickat":
            // 窗口 id 或窗口编号（确认对话框的 sheet 没有 id，用 screencapture 看到的编号）
            let target = args.count > 3 ? args[3] : "main"
            guard let x = Double(args[1]), let y = Double(args[2]),
                  let window = NSApp.windows.first(where: { $0.isVisible && ($0.identifier?.rawValue == target || "\($0.windowNumber)" == target) })
            else { break }
            let point = NSPoint(x: x, y: window.frame.height - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
            }
        // mouseat <left|right|double|move> <x> <y> <窗口 id 或编号> [菜单输出.json]：同 clickat，直接交给 NSWindow.sendEvent，
        // 不碰用户的鼠标、不用切到那个桌面（R100 自己验收）。给了输出档时，接下来打开的菜单（右键、「⋯」）把项目写出来再关掉
        case "mouseat":
            guard args.count > 4, let x = Double(args[2]), let y = Double(args[3]),
                  let window = NSApp.windows.first(where: { $0.isVisible && ($0.identifier?.rawValue == args[4] || "\($0.windowNumber)" == args[4]) })
            else { break }
            // 最后一个参数 app：走 NSApp.sendEvent（经过 app 的事件监看、NSApp.currentEvent 是这一下；自己画的菜单的右键靠它）
            let viaApp = args.last == "app"
            if args.count > 5, args[5] != "app" { captureNextMenu(to: args[5], keep: args.count > 6 ? Double(args[6]) ?? 0 : 0) }
            let point = NSPoint(x: x, y: window.frame.height - y)
            func deliver(_ event: NSEvent) { if viaApp { NSApp.sendEvent(event) } else { window.sendEvent(event) } }
            func send(_ type: NSEvent.EventType, clicks: Int) {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) {
                    deliver(event)
                }
            }
            // 从 CGEvent 产生：带按键编号（右键是 1；NSEvent.mouseEvent 做的右键按键编号是 0，SwiftUI 会当成左键点击）。
            // NSEvent(cgEvent:) 没有窗口时 locationInWindow 是屏幕座标，所以把位置放成「数值等于窗口座标」，交给 sendEvent 时落在同一点
            func sendCG(_ type: CGEventType, _ button: CGMouseButton, clicks: Int64) {
                let height = NSScreen.screens.first?.frame.height ?? 0
                guard let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: point.x, y: height - point.y),
                                       mouseButton: button) else { return }
                cg.setIntegerValueField(.mouseEventClickState, value: clicks)
                if let event = NSEvent(cgEvent: cg) { deliver(event) }
            }
            switch args[1] {
            case "rightq":
                // 右键的按下、放开排进事件队列（经过 app 的事件监看，自己画的菜单的右键靠它）
                for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            case "doubleq":
                // 双击排进事件队列（clickCount 1、2）：经过 app 的事件监看（逐字稿双击进编辑，design §79）
                for clicks in [1, 2] {
                    for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
                        if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: pressure) {
                            NSApp.postEvent(event, atStart: false)
                        }
                    }
                }
            case "clickq", "clickqcmd", "clickqshift", "clickqctrl":   // clickqctrl：⌃点一下排进队列，经过 app 的事件监看（验自己画的右键菜单，R160.16）
                // 按下、放开都排进事件队列，同真的点一下：经过手势识别、NSApp.currentEvent 是这一下，
                // 表格按下后自己从队列拿放开（直接 sendEvent 的话这些都不一样，2026-11-17 验侧栏点击卡住时发现）
                let flags: NSEvent.ModifierFlags = args[1] == "clickqcmd" ? .command : args[1] == "clickqshift" ? .shift : args[1] == "clickqctrl" ? .control : []
                for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: pressure) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            case "dragq":
                // mouseat dragq <x> <y> <窗口> <x2> <y2>：按下、分 12 步拖到 (x2, y2)、放开，都排进事件队列（SwiftUI 的拖动手势；
                // 不是拖放：beginDraggingSession 读真的光标，拖放只能用真的鼠标）
                guard args.count > 6, let x2 = Double(args[5]), let y2 = Double(args[6]) else { break }
                let end = NSPoint(x: x2, y: window.frame.height - y2)
                let steps = 12
                var events: [(NSEvent.EventType, NSPoint, Float)] = [(.leftMouseDown, point, 1)]
                for i in 1...steps {
                    let f = CGFloat(i) / CGFloat(steps)
                    events.append((.leftMouseDragged, NSPoint(x: point.x + (end.x - point.x) * f, y: point.y + (end.y - point.y) * f), 1))
                }
                events.append((.leftMouseUp, end, 0))
                for (type, location, pressure) in events {
                    if let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: pressure) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            case "right": send(.rightMouseDown, clicks: 1); send(.rightMouseUp, clicks: 1)
            case "cgright": sendCG(.rightMouseDown, .right, clicks: 1); sendCG(.rightMouseUp, .right, clicks: 1)
            case "cgleft": sendCG(.leftMouseDown, .left, clicks: 1); sendCG(.leftMouseUp, .left, clicks: 1)
            case "cgdouble":
                sendCG(.leftMouseDown, .left, clicks: 1); sendCG(.leftMouseUp, .left, clicks: 1)
                sendCG(.leftMouseDown, .left, clicks: 2); sendCG(.leftMouseUp, .left, clicks: 2)
            case "double": send(.leftMouseDown, clicks: 1); send(.leftMouseUp, clicks: 1); send(.leftMouseDown, clicks: 2); send(.leftMouseUp, clicks: 2)
            case "move": send(.mouseMoved, clicks: 0)
            default: send(.leftMouseDown, clicks: 1); send(.leftMouseUp, clicks: 1)
            }
        case "eventlog":   // eventlog <输出档|off>：把收到的鼠标、按键事件写下来（查外面送的事件有没有进来；三指拖移的事件、拖动开始了没）
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
            eventLogPath = nil
            if args[1] != "off" {
                let path = args[1]
                FileManager.default.createFile(atPath: path, contents: nil)
                eventLogPath = path
                eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .mouseMoved, .keyDown, .pressure]) { event in
                    let mouse = event.type != .keyDown
                    note("\(event.type.rawValue) win=\(event.windowNumber) loc=\(Int(event.locationInWindow.x)),\(Int(event.locationInWindow.y)) clicks=\(mouse && event.type != .pressure ? event.clickCount : 0) key=\(mouse ? -1 : Int(event.keyCode)) subtype=\(mouse ? Int(event.subtype.rawValue) : -1) pressure=\(mouse ? event.pressure : 0) buttons=\(NSEvent.pressedMouseButtons)")
                    return event
                }
            }
        case "appearance":   // appearance light|dark|system：只改这个 app 的外观（巡检浅色、深色用，不动系统设置）
            NSApp.appearance = args[1] == "light" ? NSAppearance(named: .aqua) : args[1] == "dark" ? NSAppearance(named: .darkAqua) : nil
        case "capturemenu": captureNextMenu(to: args[1])   // capturemenu <输出.json>：接下来打开的菜单写出项目后关掉（配合外面送的真的鼠标事件）
        // keyat [shift+|cmd+…]<return|delete|escape|f2|…|g> <窗口 id 或编号>：按键直接交给那个窗口（给第一回应者，同真的按键）
        case "keyat":
            guard args.count > 2, let window = NSApp.windows.first(where: { $0.isVisible && ($0.identifier?.rawValue == args[2] || "\($0.windowNumber)" == args[2]) })
            else { break }
            // 修饰键写在前面：shift+return、cmd+g、cmd+shift+g（逐字稿搜索的上一个、下一个，design §85）
            var keyName = Substring(args[1])
            var flags: NSEvent.ModifierFlags = []
            while let plus = keyName.firstIndex(of: "+"), plus != keyName.startIndex {
                switch keyName[..<plus] {
                case "shift": flags.insert(.shift)
                case "cmd": flags.insert(.command)
                case "option": flags.insert(.option)
                case "ctrl": flags.insert(.control)
                default: break
                }
                keyName = keyName[keyName.index(after: plus)...]
            }
            let (code, chars): (UInt16, String) = switch keyName {
            case "g": (5, flags.contains(.shift) ? "G" : "g")   // 真的 ⇧⌘G 送的字符是大写
            case "delete": (51, "\u{7f}")
            case "space": (49, " ")
            case "escape": (53, "\u{1b}")
            case "f2": (120, String(UnicodeScalar(NSF2FunctionKey)!))
            case "down": (125, String(UnicodeScalar(NSDownArrowFunctionKey)!))
            case "up": (126, String(UnicodeScalar(NSUpArrowFunctionKey)!))
            case "right": (124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
            case "left": (123, String(UnicodeScalar(NSLeftArrowFunctionKey)!))
            default: (36, "\r")
            }
            // 第四个参数 app：走 NSApp.sendEvent（会经过 app 的事件监看，自己画的菜单的键盘靠它）；
            // queue：排进事件队列，NSApp.currentEvent 是这一下（同 mouseat clickq；onSubmit 看 ⇧ 要这个）；
            // equiv：当成快捷键交给窗口（performKeyEquivalent，⌘G 这类；背景的 app 没有 key window，排进队列也收不到）
            let throughApp = args.count > 3 && args[3] == "app"
            let queued = args.count > 3 && args[3] == "queue"
            let equivalent = args.count > 3 && args[3] == "equiv"
            // equivcg：同 equiv，但事件由 CGEvent 做（字符照目前的键盘配置和修饰键转出来，同实体按键）
            if args.count > 3, args[3] == "equivcg" {
                if let cg = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true) {
                    var cgFlags: CGEventFlags = []
                    if flags.contains(.command) { cgFlags.insert(.maskCommand) }
                    if flags.contains(.shift) { cgFlags.insert(.maskShift) }
                    if flags.contains(.option) { cgFlags.insert(.maskAlternate) }
                    if flags.contains(.control) { cgFlags.insert(.maskControl) }
                    cg.flags = cgFlags
                    if let event = NSEvent(cgEvent: cg) {
                        log.info("keyat equivcg chars=\(event.characters ?? "", privacy: .public) ignoring=\(event.charactersIgnoringModifiers ?? "", privacy: .public)")
                        _ = window.performKeyEquivalent(with: event)
                    }
                }
                break
            }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                                isARepeat: false, keyCode: code) {
                    if equivalent { if type == .keyDown { _ = window.performKeyEquivalent(with: event) } }
                    else if queued { NSApp.postEvent(event, atStart: false) } else if throughApp { NSApp.sendEvent(event) } else { window.sendEvent(event) }
                }
            }
        // pressbutton <按钮的字> [窗口编号]：按 AppKit 的按钮（确认对话框的 NSAlert 在桌面层时 AX 看不到、clickat 点不到）
        // 侧栏按 Delete、⌘⌫／菜单列的「移到垃圾桶」背后的函数（背景的测试版收不到菜单的快捷键，R160.3 的验证）
        case "sidebardelete": model.sidebarDelete()
        case "requestdelete": model.requestDelete()
        case "errormessage":   // errormessage <文字>：等于出错，验证拾音样式的错误弹窗、叠在别的弹窗上（R160.1、design §135.6）
            model.errorMessage = args.dropFirst().joined(separator: " ")
        case "pressbutton":
            func find(_ view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title == args[1], button.isEnabled { return button }
                return view.subviews.lazy.compactMap(find).first
            }
            let windows = NSApp.windows.filter { $0.isVisible && (args.count < 3 || "\($0.windowNumber)" == args[2]) }
            windows.lazy.compactMap { $0.contentView.flatMap(find) }.first?.performClick(nil)
        case "bookmark": model.addBookmark(at: Double(args[2]) ?? 0, meetingId: id)
        // 一次好几个（R94.1）：「\n」当换行；第二个参数是群组 id 时放进那一组（看着那一组时添加，design §100.4）
        case "addterm": model.addTerms(args[1].replacingOccurrences(of: "\\n", with: "\n"), group: args.count > 2 ? Int64(args[2]) : nil)
        // 词汇表的群组（design §100.4）：glossarygroup add <名称> | rename <id> <名称> | delete <id> | set <群组 id> <词 id,…> on|off
        case "glossarygroup":
            switch args[1] {
            case "add": model.createGlossaryGroup(args[2])
            case "rename": if let id = Int64(args[2]) { model.renameGlossaryGroup(id, to: args[3]) }
            case "delete": if let id = Int64(args[2]) { model.deleteGlossaryGroup(id) }
            case "set": if let id = Int64(args[2]) { model.setGroup(id, terms: args[3].split(separator: ",").compactMap { Int64($0) }, on: args[4] == "on") }
            default: break
            }
        // 词汇页（design §110）：选几个词、在框里打字、按 Return
        case "glossaryselect":   // glossaryselect <词,…>（空的是取消选中）
            let wanted = Set((args.count > 1 ? args[1] : "").split(separator: ",").map { $0.lowercased() })
            model.glossarySelection = Set(model.glossary.filter { wanted.contains($0.term.lowercased()) }.compactMap(\.id))
        case "glossaryfind": model.glossaryQuery = args.dropFirst().joined(separator: " ")   // glossaryfind <字>（\n 写成换行）
            .replacingOccurrences(of: "\\n", with: "\n")
        case "glossaryfindsubmit":
            if case .group(let id) = model.glossaryFilter { model.submitGlossaryFind(group: id) } else { model.submitGlossaryFind(group: nil) }
        case "glossaryfilter":   // glossaryfilter all|none|<群组 id>：设置页的词汇表看哪一组
            model.glossaryFilter = args[1] == "all" ? .all : args[1] == "none" ? .ungrouped : Int64(args[1]).map { .group($0) } ?? .all
        case "glossarysort": UserDefaults.standard.set(args[1], forKey: AppSettings.glossarySortKey)   // added|recent|alpha（写进共用设置，测完 defaults delete）
        case "dismissterm": model.dismissGlossarySuggestion(args[1])
        // 词汇表导出、导入（R117），不开面板；第二个参数是群组 id 时只导出那一组、导入到那一组（design §100.4）
        case "glossaryexport":
            let group = args.count > 2 ? Int64(args[2]) : nil
            model.exportGlossary(to: URL(fileURLWithPath: args[1]), terms: group.map { id in model.glossary.filter { model.glossaryMemberships[$0.id ?? -1]?.contains(id) == true } })
        case "glossaryimport": model.importGlossary(from: URL(fileURLWithPath: args[1]), group: args.count > 2 ? Int64(args[2]) : nil)
        case "record":
            switch args[1] {
            case "start": model.startRecording()
            case "pause": model.recorder.pause()
            case "resume": model.recorder.resume()
            default: model.recorder.stop()
            }
        case "importsheet": model.requestImport(args.dropFirst().map { URL(fileURLWithPath: $0) })   // 只打开导入对话框
        case "recordstall":   // recordstall <秒数|off> [声道]：模拟录音的音源停止送资料（design §20.2）
            model.recorder.simulateStall(channel: args.count > 2 ? Int(args[2]) ?? 0 : 0, seconds: args[1] == "off" ? nil : Double(args[1]) ?? 5)
        case "recordzero":   // recordzero：麦克风那一声道照常送资料但全是 0，重新连接才恢复（看门狗看不到，靠全是 0 的重新连接）
            model.recorder.simulateZeros()
        case "recordinterrupt":   // recordinterrupt [声道]：等于音源发现设备变了，Recorder 会重新开始这个音源
            model.recorder.simulateInterruption(channel: args.count > 1 ? Int(args[1]) ?? 0 : 0)
        case "recordflap":   // recordflap <次数> [秒数]：麦克风接下来几次开始收音后都说设备变了，每次重新开始花几秒（design §50.4）
            model.recorder.simulateFlapping(times: Int(args[1]) ?? 0, seconds: args.count > 2 ? Double(args[2]) ?? 0 : 0)
        case "recordlang":   // recordlang <语言代码>：录音中换会议语言（等于按「改回」；zh、en、ja、yue、ko…）
            if let language = MeetingLanguage(rawValue: args[1]) { model.recorder.switchLanguage(to: language) }
        case "stoptimer":   // stoptimer <秒数|off>：从现在起几秒后定时停止（design §84）
            model.setStopTimer(args.count > 1 && args[1] != "off" ? Date().addingTimeInterval(Double(args[1]) ?? 0) : nil)
        case "record-sim":
            // record-sim <音档> <倍速> <both: 1/0/2/3>：2 是双声道、电脑声音那一声道全是 0（design §51.1）；
            // 3 是双声道的音档左边送麦克风、右边送电脑声音（喇叭的回音，design §97.5）；4 是只录电脑声音（一个声道，design §35.1）
            let channels = args.count > 3 ? args[3] : "0"
            model.startSimulatedRecording(file: URL(fileURLWithPath: args[1]), speed: Double(args[2]) ?? 1,
                                          both: ["1", "2", "3"].contains(channels), systemSilent: channels == "2", stereo: channels == "3",
                                          systemOnly: channels == "4")
        case "recordtext" where args.count >= 6:
            // recordtext <会议 id> <draft|review|preview> <开始> <结束> <文字>；只对模拟录音生效。
            if let id, let start = Double(args[3]), let end = Double(args[4]) {
                model.recorder.simulateTranscriptResult(meetingId: id, kind: args[2], start: start, end: end, text: args[5])
            }
        case "recordtextshow" where args.count >= 2:
            if let state = model.recorder.simulatedTranscriptState { write(state, to: args[1]) }
        case "reminders": model.selection = id; model.addActionItemsToReminders()   // reminders <会议 id>：等于按「加到提醒事项」（design §52.2）
        case "reminderdone":   // reminderdone <会议 id> <第几项，0 开始>：假的提醒事项里把那场会议的第几项设成完成
            let matching = FakeReminders.shared.entries.indices.filter { Reminders.meetingAndKey(FakeReminders.shared.entries[$0].item.url)?.meetingId == id }
            if let n = Int(args[2]), n < matching.count { FakeReminders.shared.entries[matching[n]].completed = true }
            model.refreshReminderStatus()
        case "enrollvoice":   // enrollvoice <音档> <名字>：用音档代替麦克风录「我的声音」（design §56.3）
            Task {
                do {
                    let samples = try await AudioDecoder.decode(URL(fileURLWithPath: args[1]))
                    try await model.enrollVoice(name: args[2], samples: samples)
                } catch {
                    model.errorMessage = error.localizedDescription
                }
            }
        case "enrolldelete": model.deleteEnrollment()
        case "sidebar":   // sidebar people|meetings|glossary：侧栏的「所有会议／人物／词汇」（design §60.2、§103）
            model.sidebarMode = args.count > 1 ? SidebarMode(rawValue: args[1]) ?? .meetings : .meetings
            model.reloadPeopleOverview()
        case "openglossary": model.showGlossary()   // 等于按设置页的「打开词汇表」（design §103）
        case "person":   // person <人的 id>：侧栏切到人物、选这个人
            model.sidebarMode = .people
            model.reloadPeopleOverview()
            model.selectedPerson = id
        case "hidesharing":   // hidesharing on|off：改默认值（只在内存，不写进共用设置；共用设置里有值时以它为准），套用到所有窗口（design §53）
            UserDefaults.standard.register(defaults: [AppSettings.hideFromScreenSharingKey: args[1] == "on"])
            WindowSharing.applyAll()
        case "dockicon":   // dockicon on|off：改「在 Dock 显示拾音」的默认值（只在内存，共用设置里有值时以它为准），马上重算（design §113）
            UserDefaults.standard.register(defaults: [AppSettings.showDockIconKey: args[1] == "on"])
            DockIcon.update()
        case "systempermission":   // systempermission <denied|granted|notDetermined|real>：盖掉查到的「录制系统音频」权限（design §51.1）
            SystemAudioPermission.debugOverride = SystemAudioPermission(rawValue: args[1])
        case "seek": model.player.seek(to: Double(args[1]) ?? 0, play: args.count > 2 && args[2] == "play")
        case "seekitem":   // seekitem <秒> <anchor>：等于按了记录某一条的时间点（anchor 是 summary:0、topicPoint:1:2、topic:0 这类，design §101.3）
            model.player.seek(to: Double(args[1]) ?? 0, play: false, anchor: args.count > 2 ? args[2] : nil)
        case "rate": model.player.setRate(Float(args[1]) ?? 1)
        case "playvolume": model.player.setVolume(Float(args[1]) ?? 1)   // playvolume <0～1>（design §49.3）
        case "toggle": model.player.toggle()
        case "export":
            // export <项目> <格式> <路径> [times 1/0] [speakers 1/0] [会议 id，默认目前选中的]
            let item = ExportItem(rawValue: args[1]) ?? .notes
            let url = URL(fileURLWithPath: args[3])
            let meetingId = args.count > 6 ? Int64(args[6]) : model.selection
            // 收到的每一次进度写进 <路径>.progress.json（R120、design §94）；exportcancel 取消进行中的这一个
            let values = OSAllocatedUnfairLock(initialState: [Double]())
            debugExport = Task {
                var result = "ok"
                do {
                    guard let meetingId else { throw AppModel.ExportError.meetingGone }
                    try await model.export(item, format: args[2], times: args.count <= 4 || args[4] == "1",
                                           speakers: args.count <= 5 || args[5] == "1", meetingId: meetingId, to: url,
                                           progress: { p in values.withLock { $0.append(p) } })
                } catch is CancellationError {
                    result = "cancelled"
                } catch {
                    result = "error"
                    try? "ERROR \(error.localizedDescription)".write(to: url.appendingPathExtension("error"), atomically: true, encoding: .utf8)
                }
                write(["result": result, "values": values.withLock { $0 }, "exists": FileManager.default.fileExists(atPath: url.path)],
                      to: url.path + ".progress.json")
            }
            if cancelNextExport {
                cancelNextExport = false
                debugExport?.cancel()
            }
        case "exportcancel": if args.count > 1 && args[1] == "next" { cancelNextExport = true } else { debugExport?.cancel() }
        case "exporttranscript":
            // exporttranscript <会议 id> <格式> <输出> [translate]：导出逐字稿（时间点、说话者都含），translate 时附上翻译（R132.10、design §106.8）；
            // 结果写进 <输出>.result.json（result、error）
            guard args.count > 3, let meetingId = Int64(args[1]) else { break }
            let url = URL(fileURLWithPath: args[3])
            let translate = args.count > 4 && args[4] == "translate"
            Task {
                var info: [String: Any] = ["result": "ok"]
                do {
                    let translations = translate ? try await model.exportTranslations(meetingId: meetingId, progress: { _ in }) : nil
                    try await model.export(.transcript, format: args[2], times: true, speakers: true, meetingId: meetingId, to: url,
                                           translations: translations)
                } catch {
                    info = ["result": "error", "error": error.localizedDescription]
                }
                write(info, to: url.path + ".result.json")
            }
        case "import":   // import [lang=ja] [minSpeakers=6] <文件>…（minSpeakers：导入对话框的「大约几个人」，design §26.2）
            var files = Array(args.dropFirst()), options = ImportOptions()
            while let first = files.first, first.hasPrefix("lang=") || first.hasPrefix("minSpeakers=") {
                if first.hasPrefix("lang=") { options.language = MeetingLanguage(rawValue: String(first.dropFirst(5))) ?? .zh }
                else { options.minSpeakers = Int(first.dropFirst(12)) }
                files.removeFirst()
            }
            model.requestImport(files.map { URL(fileURLWithPath: $0) })
            if model.showImportSheet { model.confirmImport(options) }
        // 会议的参考文档（design §39.7）：adddoc <会议 id> <文件>…（加到这场，同「加入文档…」选了这些档）；
        // drop <文件>…（等于拖进主窗口：文档加到选中中的会议，其他照旧导入）；removedoc <文档 id>；
        // docread <文件> <zh|en|ja> <输出.json>（只读出文字，不写数据库）；docbanner <会议 id> dismiss|resummarize（文档有变动的提示条）
        case "adddoc": if let id { model.addDocuments(args.dropFirst(2).map { URL(fileURLWithPath: $0) }, to: id) }
        case "drop": model.requestImport(args.dropFirst().map { URL(fileURLWithPath: $0) })
        // 会议中的画面（design §83.8）：screenadd <图档> [秒数]：同粘贴（录音中用当下时间；给秒数时加到选中的会议的那个时间）
        case "screenadd":
            guard args.count > 1, let image = ScreenImages.load(URL(fileURLWithPath: args[1])) else { break }
            if args.count > 2, let seconds = Double(args[2]), let id = model.selection { model.addScreens([image], at: seconds, to: id) }
            else { model.addScreensHere([image]) }
        case "screenshot": GlobalHotKey.shared.fireScreenshot()   // 同按 ⌃⌥⌘S
        case "screenmove": if args.count > 2, let screen = Int64(args[1]), let seconds = Double(args[2]) { model.moveScreen(screen, to: seconds) }
        case "screendelete": if args.count > 1, let screen = Int64(args[1]) { model.deleteScreen(screen) }
        case "screenpreview":   // screenpreview <id>：放大（Quick Look）；screenpreview off 关掉
            if args.count > 1, args[1] == "off" { model.screenPreview = nil }
            else if args.count > 1, let screen = Int64(args[1]), let document = model.detail?.screens.first(where: { $0.id == screen }) {
                model.previewScreen(document)
            }
        case "screenmenu":   // screenmenu <id> <项目>：菜单的某一项（改时间…、删除…会开弹窗）
            if args.count > 2, let screen = Int64(args[1]), let document = model.detail?.screens.first(where: { $0.id == screen }),
               let entry = model.screenMenu(document).first(where: { $0.title == args[2] }), case .action(let action) = entry.kind { action() }
        case "removedoc":
            if let docId = Int64(args[1]), let document = try? model.db.document(docId) { model.removeDocument(document) }
        case "docread":
            let url = URL(fileURLWithPath: args[1]), language = MeetingLanguage(rawValue: args[2]) ?? .zh, output = args[3]
            Task {
                let started = Date()
                let result = await Task.detached { Result { try DocumentReader.read(url, language: language) } }.value
                switch result {
                case .success(let r):
                    write(["kind": r.kind.rawValue, "pages": r.pages, "ocr": r.ocr, "seconds": Date().timeIntervalSince(started)], to: output)
                case .failure(let error):
                    write(["error": error.localizedDescription], to: output)
                }
            }
        case "docbanner":
            model.selection = id
            if args.count > 2, args[2] == "dismiss" { model.dismissDocumentsChanged() } else { model.resummarize() }
        case "copy":   // copy [plain|md|mindmap]
            if args.count > 1 && args[1] == "mindmap" { model.copyMindMap() }
            else { model.copyNotes(args.count > 1 && args[1] == "plain" ? .plain : args.count > 1 && args[1] == "md" ? .markdown : .rich) }
        case "search": model.searchQuery = args.count > 1 ? args[1] : ""
        case "rebuildsearch": model.rebuildSearchIndex()   // 等于设置「高级」的「重建搜索索引」（在背景做，design §118.3）
        case "openhit": if let index = Int(args[1]), model.searchResults.indices.contains(index) { model.openSearchHit(model.searchResults[index]) }
        case "model" where args.count > 2 && args[2] == "nemotron":   // model start|delete nemotron（R87，FluidAudio 下载）
            args[1] == "start" ? model.models.prepareNemotron() : args[1] == "delete" ? model.models.deleteNemotron() : ()
        case "model":   // model start|pause|delete [breeze|japanese|languageDetection|qwen]（qwen 是两个档一起）
            let which = ModelStore.Model(rawValue: args.count > 2 ? args[2] : "") ?? .breeze
            args[1] == "start" ? model.models.startAll(which) : args[1] == "pause" ? model.models.pauseAll(which) : model.models.deleteAll(which)
        case "qwenchunks":   // qwenchunks <录音> <输出.json> [最长秒数] [any] [mixed]：先识别说话者再照 §32.4 分段，倒出片段、切点、能量中位数（验证分段规则）
            qwenChunks(audio: args[1], output: args[2], maxSeconds: args.count > 3 ? Double(args[3]) ?? QwenEngine.maxChunkSeconds : QwenEngine.maxChunkSeconds,
                       anyChange: args.contains("any"), splitMixed: args.contains("mixed"))
        case "s2tw":    // s2tw <输入.txt> <输出.txt>：简体转台湾繁体（design §32.5），验证跟原型工具的结果相同
            if let text = try? String(contentsOfFile: args[1], encoding: .utf8) {
                try? ChineseScript.toTaiwan(text).write(toFile: args[2], atomically: true, encoding: .utf8)
            }
        case "t2s":    // t2s <输入.txt> <输出.txt>：繁体转大陆简体（design §45），验证跟 scripts/dev/t2s.py 的结果相同
            if let text = try? String(contentsOfFile: args[1], encoding: .utf8) {
                try? ChineseScript.toSimplified(text).write(toFile: args[2], atomically: true, encoding: .utf8)
            }
        case "diarizer": model.models.prepareDiarizer()
        case "modelurl":   // modelurl <模型> <网址>：改从别的网址下载；网址给 - 就改回原本的
            if let which = ModelStore.Model(rawValue: args[1]) { model.models.debugURLs[which] = args[2] == "-" ? nil : URL(string: args[2]) }
        case "llmurl":     // llmurl <anthropic|openai|gemini|openaiCompatible> <网址>：API 改送到本机的假服务器；网址给 - 就改回原本的
            if let provider = LLMProvider(rawValue: args[1]) { LLMClient.debugBaseURLs[provider] = args[2] == "-" ? nil : args[2] }
        // 分享会议（design §99.6）：share <会议 id> <JSON 选项> <输出.json>（JSON：emails、link、days、contents；同按「分享」）、
        // shareinfo <会议 id> <输出.json>、sharedwithme <输出.json>、shareimport <分享 id>、shareopen <shiyin://share?…>（会跳确认）、
        // shareupdate <会议 id>、sharecancel（同分享窗口进度旁的「取消」）、sharestop <会议 id>、shareselect <分享 id>（侧栏点那一场）、
        // shareopensheet <会议 id> [email]（email：直接打开「用 email 寄出」那一页）
        case "share":
            guard let id, args.count > 3, let data = args[2].data(using: .utf8), let options = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            let c = options["contents"] as? [String: Bool] ?? [:]
            let contents = EnterpriseShares.Contents(audio: c["audio"] ?? true, userNotes: c["userNotes"] ?? true, documents: c["documents"] ?? true)
            model.errorMessage = nil
            model.shareTask = Task {
                let back = await model.shareMeeting(id, emails: options["emails"] as? [String] ?? [], link: options["link"] as? String, password: options["password"] as? String,
                                                    days: options["days"] as? Int, contents: contents, viewOnly: options["viewOnly"] as? Bool ?? false)
                write(["ok": model.shareId(id) != nil, "error": model.errorMessage ?? "", "shareId": model.shareId(id) ?? "", "notAdded": back], to: args[3])
            }
        case "sharecancel": model.shareTask?.cancel()
        case "shareinfo":
            guard let id, args.count > 2 else { break }
            Task {
                await model.loadShareDetail(id)
                let d = model.shareDetails[id]
                write(["shareId": model.shareId(id) ?? "", "version": d?.version ?? 0, "recipients": d?.recipients.map { ["email": $0.email, "opened": $0.openedAt != nil, "imported": $0.importedAt != nil] } ?? [],
                       "link": d?.link?.url ?? "", "access": d?.link?.access ?? "", "expiresAt": d?.expiresAt ?? "", "uploading": d?.uploading ?? false,
                       "viewOnly": d?.viewOnly ?? false,
                       "contents": ["audio": d?.contents.audio ?? false, "userNotes": d?.contents.userNotes ?? false, "documents": d?.contents.documents ?? false]], to: args[2])
            }
        case "sharedwithme":
            Task {
                await model.refreshSharedWithMe()
                write(["items": model.sharedWithMe.map { ["id": $0.id, "title": $0.title, "from": $0.from.email, "version": $0.version, "importedVersion": $0.importedVersion ?? 0, "isNew": $0.isNew] }], to: args[1])
            }
        // shareimport <分享 id> [replace|copy]：之前导入过时，replace 取代、copy 另存一份（没给就跳出问的窗口）
        case "shareimport":
            if let item = model.sharedWithMe.first(where: { $0.id == args[1] }) {
                let replace: Bool? = args.count > 2 ? args[2] == "replace" : nil
                Task { await model.importShared(item, replace: replace) }
            }
        case "shareopen": if let url = URL(string: args[1]) { Task { await model.openShareLink(url) } }
        case "shareupdate": if let id { model.shareTask = Task { await model.updateShareContents(id) } }
        case "sharestop": if let id { Task { await model.stopSharing(id) } }
        // sharelink <会议 id> <company|team|password|public|none> [密码]：同分享窗口改链接的权限、改密码（R137.1）
        case "sharelink": if let id, args.count > 2 { Task { await model.setShareLink(id, access: args[2] == "none" ? nil : args[2], password: args.count > 3 ? args[3] : nil) } }
        case "shareviewonly": if let id, args.count > 2 { Task { await model.setShareViewOnly(id, args[2] == "on") } }   // shareviewonly <会议 id> on|off（R137.2）
        case "shareselect": model.selectShared(args[1])
        case "shareopensheet": if let id { model.shareTarget = ShareTarget(meetingId: id, email: args.count > 2 && args[2] == "email") }
        // shareemail <会议 id> <pdf,docx,shiyin> <输出.json>：做好「用 email 寄出」的附件、不开邮件 app（R125.11）
        case "shareemail":
            guard let id, args.count > 3, let meeting = try? model.db.meeting(id) else { break }
            let items = Set(args[2].split(separator: ",").compactMap { EmailAttachment(rawValue: String($0)) })
            Task {
                do {
                    let files = try await model.emailAttachments(id, items: items)
                    write(["subject": EmailDraft.subject(meeting), "body": EmailDraft.body(meeting, package: items.contains(.shiyin)),
                           "files": files.map { ["name": $0.lastPathComponent,
                                                 "bytes": ((try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? NSNumber)?.intValue ?? 0] }],
                          to: args[3])
                } catch {
                    write(["error": error.localizedDescription], to: args[3])
                }
            }
        case "activity":
            // 动态（design §123.5）：activity <输出.json>（内容、红点）、activity open|close（打开、关掉铃铛的 popover）
            switch args[1] {
            case "open": model.showActivity = true
            case "close": model.showActivity = false
            default:
                let activity = ActivityLog.shared
                write(["hasUnseen": activity.hasUnseen, "showActivity": model.showActivity,
                       "lastSeen": activity.lastSeen == .distantPast ? "" : ISO8601DateFormatter().string(from: activity.lastSeen),
                       "items": activity.items.map { item -> [String: Any] in
                           let meeting = item.meetingId.flatMap { try? model.db.meeting($0) }
                           let text = item.display(meeting: meeting)
                           return ["id": item.id, "kind": item.kind.rawValue, "title": text.title, "detail": text.detail,
                                   "meetingId": item.meetingId ?? 0, "unseen": item.date > activity.lastSeen,
                                   "level": item.announcement?.level.rawValue ?? "", "url": item.announcement?.url?.absoluteString ?? ""]
                       }], to: args[1])
            }
        case "announcements":
            // announcements fetch：马上跟服务器拿一次公告（不管 60 秒）
            Task { await ActivityLog.shared.refreshAnnouncements(force: true) }
        case "icloud":
            // iCloud 同步（design §124.6）：on（记下来，接着用 cloud enable [all] 打开同步）、off、refresh、state <输出.json>、
            // resetzone <输出.json>（删掉整个 zone：测试用的 zone 测完清掉；用 SHIYIN_ICLOUD_ZONE 换 zone）
            let icloud = ICloudSync.shared
            switch args[1] {
            case "on": icloud.setOn(true); CloudRecords.icloud.refreshCounts()
            case "off": CloudRecords.icloud.disable(); icloud.setOn(false)
            case "refresh": Task { await icloud.refresh() }
            case "resetzone":
                let output = args[2]
                Task {
                    var result: [String: Any] = ["zone": ICloudSync.zoneName]
                    do { try await icloud.store?.deleteZone(); result["ok"] = true } catch { result["error"] = error.localizedDescription }
                    write(result, to: output)
                }
            default:
                let status = switch icloud.status {
                case .available: "available"
                case .checking: "checking"
                case .noAccount: "noAccount"
                case .restricted: "restricted"
                case .temporarilyUnavailable: "temporarilyUnavailable"
                case .unsupportedBuild: "unsupportedBuild"
                case .failed(let message): "failed: \(message)"
                }
                write(["on": icloud.isOn, "status": status, "supported": ICloudSync.supported, "zone": ICloudSync.zoneName,
                       "account": icloud.account ?? "", "cloudAccount": CloudRecords.icloud.account ?? ""], to: args[2])
            }
        case "cloud", "cloudsrv":
            // 云端记录（design §117）：enable [all]、disable、sync <输出.json>（跑一轮再写状态）、state <输出.json>、
            // add <会议 id>、exclude <会议 id>、wipe（删掉云端上的全部）。
            // cloud 是 iCloud 同步打开时的 iCloud、不然是云端记录；cloudsrv 一定是云端记录（两个一起开时，design §124.7）
            let cloud = args[0] == "cloud" && ICloudSync.shared.isOn ? CloudRecords.icloud : CloudRecords.server
            switch args[1] {
            case "enable": cloud.enable(all: args.count > 2 && args[2] == "all")
            case "disable": cloud.disable()
            case "sync": let output = args[2]; Task { await cloud.sync(); write(cloud.debugState(model), to: output) }
            case "state": write(cloud.debugState(model), to: args[2])
            case "add": cloud.add(Int64(args[2]) ?? -1)
            case "exclude": Task { try? await CloudRecords.exclude(Int64(args[2]) ?? -1) }
            case "wipe": Task { try? await cloud.deleteRemote() }
            // 模拟编辑：title <会议 id> <标题>、segment <会议 id> <第几段，从 0> <文字>
            case "title":
                if var meeting = try? model.db.meeting(Int64(args[2]) ?? -1) {
                    meeting.title = args[3]
                    meeting.titleLocked = true
                    model.perform { try model.db.updateMeeting(meeting) }
                }
            case "folder":   // folder <会议 id> <文件夹名称>：放进文件夹（没有就建）
                model.perform {
                    let folder = try model.db.createFolder(args[3])
                    try model.db.setFolder([Int64(args[2]) ?? -1], folderId: folder)
                }
            case "segment":
                if let segment = try? model.db.segments(Int64(args[2]) ?? -1).dropFirst(Int(args[3]) ?? 0).first {
                    model.perform { try model.db.updateSegmentText(segment.id!, text: args[4]) }
                }
            default: break
            }
        case "mainmenu":
            // mainmenu <菜单标题> <输出.json>：菜单列那个菜单现在的项目（标题、能不能按）；mainmenu <菜单标题> pick <项目>：按那一项（同从菜单列选）
            guard args.count > 2, let menu = NSApp.mainMenu?.items.first(where: { $0.title == args[1] })?.submenu else { break }
            // 同打开菜单：SwiftUI 的菜单内容在要打开时才更新
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.delegate?.menuWillOpen?(menu)
            menu.update()
            if args[2] == "pick", args.count > 3 {
                if let index = menu.items.firstIndex(where: { $0.title == args[3] }), menu.items[index].isEnabled { menu.performActionForItem(at: index) }
            } else {
                // 子菜单（文件夹的「移到…」，R153）写成「移到… ▸ 项目」
                func lines(_ menu: NSMenu, _ prefix: String) -> [String] {
                    menu.items.flatMap { item -> [String] in
                        let line = prefix + (item.isSeparatorItem ? "——" : item.title + (item.isEnabled ? "" : "（禁用）") + (item.state == .on ? "（✓）" : ""))
                        guard let sub = item.submenu else { return [line] }
                        sub.delegate?.menuNeedsUpdate?(sub)
                        sub.update()
                        return [line] + lines(sub, prefix + item.title + " ▸ ")
                    }
                }
                write(["items": lines(menu, "")], to: args[2])
            }
            menu.delegate?.menuDidClose?(menu)
        case "sharedfolder":
            // 共用文件夹（R151、design §126.4）：文件夹用名称，邮箱用逗号分开。
            // state <输出.json>、ui <文件夹>（共用的窗口）、share <文件夹> <邮箱,…> <输出.json>、add <文件夹> <邮箱,…> <输出.json>、
            // remove <文件夹> <邮箱>、stop|leave <文件夹>（直接做）、stopui|leaveui <文件夹>（打开确认）、move <会议 id> <文件夹>（同拖进去，会跳说明）、
            // sync <输出.json>（云端记录跑一轮再写 state）、rawput <会议的云端 id> <共用文件夹 id> <输出.json>（直接 PUT 一场带 sharedFolder，看 403 的处理）、
            // rawpatch <共用文件夹 id> <名称> <输出.json>（直接改名，成员送是 not_owner）
            let emails = { (text: String) in text.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
            let result = { (path: String, error: Error?) in
                write(["ok": error == nil, "error": error?.localizedDescription ?? "", "status": "\(EnterpriseServer.shared.status)"], to: path)
            }
            switch args[1] {
            case "state": write(sharedFolderState(model), to: args[2])
            case "sync": let output = args[2]; Task { await CloudRecords.server.sync(); write(sharedFolderState(model), to: output) }
            case "ui": if let folder = named(args[2]) { model.openSharing(folder) }
            case "share":
                guard let folder = named(args[2]) else { break }
                let output = args[4]
                Task { do { try await model.shareFolder(folder, emails: emails(args[3])); result(output, nil) } catch { result(output, error) } }
            case "add":
                guard let folder = named(args[2]) else { break }
                let output = args[4]
                Task { do { try await model.addSharedFolderMembers(folder, emails: emails(args[3])); result(output, nil) } catch { result(output, error) } }
            case "remove": if let folder = named(args[2]) { Task { await model.removeSharedFolderMember(folder, email: args[3]) } }
            case "stop": if let folder = named(args[2]) { Task { await model.stopSharingFolder(folder) } }
            case "leave": if let folder = named(args[2]) { Task { await model.leaveSharedFolder(folder) } }
            case "stopui": if let folder = named(args[2]) { model.confirmation = .stopSharingFolder(folder) }
            case "leaveui": if let folder = named(args[2]) { model.confirmation = .leaveFolder(folder) }
            case "move": if let meeting = Int64(args[2]), let folder = named(args[3]) { model.moveToFolder([meeting], folderId: folder) }
            case "rawput":
                let output = args[4]
                Task {
                    do {
                        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shiyin-debug-\(UUID().uuidString).shiyin")
                        try Data("x".utf8).write(to: file)
                        defer { try? FileManager.default.removeItem(at: file) }
                        _ = try await ServerRecordsRemote().put(args[2], base: 0, meta: ["title": "debug"], content: file, audio: .none, sharedFolder: args[3])
                        result(output, nil)
                    } catch { result(output, error) }
                }
            case "rawpatch":
                let output = args[4]
                Task { do { _ = try await SharedFolders.update(id: args[2], name: args[3]); result(output, nil) } catch { result(output, error) } }
            default: break
            }
        case "enterprise":
            // 企业服务器（design §36.7）：login <网址> <邮箱> <输出.json>（服务器开发用的登录，不经过浏览器）、logout、expire（access token 立刻过期）、
            // local <会议 id>（等于按「改在这台电脑转录」）。登录会写进共用的设置（网址、账号），测完用 defaults delete 清掉
            switch args[1] {
            case "login":
                let output = args[4]
                Task {
                    do {
                        try await EnterpriseServer.shared.debugDevSignIn(args[2], email: args[3])
                        write(["ok": true, "state": EnterpriseServer.shared.debugState], to: output)
                    } catch {
                        write(["ok": false, "error": error.localizedDescription], to: output)
                    }
                    model.refreshEnvironment()
                }
            case "signup":   // signup <网址> <邮箱> <密码> <输出.json>：云端版的建立账号（不经过浏览器）
                let output = args[5]
                Task {
                    do {
                        try await EnterpriseServer.shared.debugSignUp(args[2], email: args[3], password: args[4])
                        write(["ok": true, "state": EnterpriseServer.shared.debugState], to: output)
                    } catch {
                        write(["ok": false, "error": error.localizedDescription], to: output)
                    }
                    model.refreshEnvironment()
                }
            case "logout": Task { await EnterpriseServer.shared.signOut(); model.refreshEnvironment() }
            case "expire": EnterpriseServer.shared.debugExpireAccess()
            case "glossary": Task { await EnterpriseServer.shared.refreshGlossary() }   // 重新拿公司词汇表（R53）
            case "refresh": Task { await EnterpriseServer.shared.refreshInfo(); model.refreshEnvironment() }   // 重新读服务器的信息（R51.5、R50.9）
            case "join":   // join <shiyin://join?server=…>：等于点了加入链接（会跳出确认，出现在用户画面上）
                if let url = URL(string: args[2]) { Task { await EnterpriseJoin.handle(url) } }
            case "local": model.runner.transcribeLocally(meetingId: Int64(args[2]) ?? -1)
            case "info":   // info <网址> <输出.json>：只读服务器的 /api/v1/info、写出解析结果，不改账号和设置（本地 MCP 的 mcp 字段，design §44.6）
                let output = args[3]
                Task {
                    guard let url = EnterpriseServer.normalized(args[2]) else { write(["ok": false, "error": "bad url"], to: output); return }
                    do {
                        let info = try await EnterpriseServer.shared.fetchInfo(url)
                        write(["ok": true, "name": info.name, "llm": info.llm, "mcp": info.mcp.map { $0 as Any } ?? NSNull()], to: output)
                    } catch {
                        write(["ok": false, "error": error.localizedDescription], to: output)
                    }
                }
            default: break
            }
        case "llmkey":   // llmkey <account> <key>：只放内存
            Keychain.debugKeys[args[1]] = args[2] == "-" ? nil : args[2]
            Keychain.debugForget(args[1])
            Keychain.generation += 1   // 等于存了新的 key：解除暂停（design §34.4）
            model.refreshSummarizerProblem()
        case "keychainsim":   // keychainsim <account> denied|duplicate|-：模拟钥匙串回「拒绝」「已经有旧的」（design §22.1）
            Keychain.debugSimulated[args[1]] = args[2] == "-" ? nil : args[2]
            Keychain.debugForget(args[1])
        case "keychainprobe": write(Keychain.debugProbe(args[1]), to: args[2])   // keychainprobe <account> <输出.json>：新旧位置、读不读得到（不含 key，design §112.4）
        case "keychainreads": write(["reads": Keychain.debugReads], to: args[1])   // keychainreads <输出.json>：查钥匙串的次数
        case "llmprovider":   // llmprovider <整理工具> [模型] [思考强度]：只放内存，不改共用的设置；给 - 改回设置
            if args[1] == "-" {
                AppSettings.debugProvider = nil
                AppSettings.debugModel = nil
                AppSettings.debugThinkingEffort = nil
            } else {
                AppSettings.debugProvider = LLMProvider(rawValue: args[1])
                AppSettings.debugModel = args.count > 2 ? (args[2] == "-" ? nil : args[2]) : nil
                AppSettings.debugThinkingEffort = args.count > 3 ? ThinkingEffort(rawValue: args[3]) : nil
            }
            model.refreshSummarizerProblem()
        case "summarizer":   // summarizer <输出.json>：整理工具准备好了没、登录缓存、暂停（design §34.6）
            let problem = AppSettings.summarizerProblem
            write(["provider": AppSettings.provider.rawValue,
                   "model": AppSettings.model,
                   "thinkingEffort": AppSettings.thinkingEffort.rawValue,
                   "ready": problem == nil,
                   "problem": problem.map { String(describing: $0) } ?? "",
                   "message": problem?.message ?? "",
                   "action": problem?.actionTitle ?? "",
                   "shown": model.summarizerProblem.map { String(describing: $0) } ?? "",
                   "loggedIn": ["claude": CLILoginCache.loggedIn(.claude).map { $0 ? "yes" : "no" } ?? "unknown",
                                "codex": CLILoginCache.loggedIn(.codex).map { $0 ? "yes" : "no" } ?? "unknown",
                                "agy": CLILoginCache.loggedIn(.agy).map { $0 ? "yes" : "no" } ?? "unknown",
                                "antigravity": CLILoginCache.loggedIn(.agy).map { $0 ? "yes" : "no" } ?? "unknown"]], to: args[1])
        case "loginrefresh":   // loginrefresh：重新查 claude、codex、agy 的登录状态
            Task {
                await CLILogin.refresh(.claude)
                await CLILogin.refresh(.codex)
                await CLILogin.refresh(.agy)
            }
        case "listmodels":  // listmodels <整理工具> <结果.json>：设置页「选择」用的模型清单
            if let provider = LLMProvider(rawValue: args[1]) {
                Task { write(["models": await LLMClient.listModels(provider)], to: args[2]) }
            }
        case "refreshmodels": model.refreshEnvironment()
        case "verifymodel":
            // verifymodel <文件> <结果.json>：用下载完成时同一个函数验证 SHA-256
            let ok = (try? ModelStore.verify(URL(fileURLWithPath: args[1]))) ?? false
            write(["valid": ok], to: args[2])
        case "state": write(state(), to: args[1])
        case "snapshot": snapshot(to: args[1], scheme: args.count > 2 ? args[2] : "light", target: args.count > 3 ? args[3] : "detail")
        case "filter": model.filter = args.count > 1 ? args[1] : ""
        // 文件夹（R9.2）：名称用「-」表示空的
        case "folder":   // folder <会议 id> <文件夹名称|->：没有这个文件夹就建一个（同以前）
            if let id {
                if args[2] == "-" { model.moveToFolder(id, folderId: nil) }
                else if let folder = named(args[2]) { model.moveToFolder(id, folderId: folder) }
                else { model.moveToNewFolder([id], name: args[2]) }
            }
        case "folderfilter": model.folderFilter = args.count > 1 && args[1] != "-" ? named(args[1]) : nil
        case "renamefolder": if let folder = named(args[1]) { model.renameFolder(folder, to: args[2]) }
        case "deletefolder": if let folder = named(args[1]) { model.deleteFolder(folder) }
        // 更新（R10.6）
        case "setupdateurl": UserDefaults.standard.set(args.count > 1 && args[1] != "-" ? args[1] : nil, forKey: Updater.urlKey)
        case "checkupdate": Task { await model.updater.check(userInitiated: true) }
        case "checksignature":   // checksignature <app> <输出.json> [Team ID]：新版的签名过不过（design §112.3）；Team ID 换成别的可以确认真的有比
            do {
                try Updater.checkSignature(URL(fileURLWithPath: args[1]), team: args.count > 3 ? args[3] : Updater.developerTeamID)
                write(["ok": true], to: args[2])
            } catch { write(["ok": false, "error": error.localizedDescription], to: args[2]) }
        case "quitprompt":   // quitprompt <输出.json>：现在结束拾音的话会问什么（不真的结束；design §12 的下载中提醒）
            let prompt = AppDelegate.terminationPrompt()
            write(["prompt": prompt != nil, "title": prompt?.title ?? "", "info": prompt?.info ?? ""], to: args[1])
        case "installupdate":   // 等于在设置页按「下载并更新到」：install 自己会收起主窗口的询问（开着时 app 结束不了，替换会被取消）
            if case .available(let manifest) = model.updater.state {
                Task { await model.updater.install(manifest, model: model) }
            }
        case "dismissupdate": model.updater.prompt = nil
        // 匿名使用统计（design §30.7）：DEBUG 版只在这里设了网址才累计、送出
        case "usageurl":   // usageurl <网址|off>：只在内存设统计网址
            UsageStats.debugURL = args.count > 1 && args[1] != "off" ? args[1] : nil
            UsageStats.shared.touch()
        case "usage": write(UsageStats.shared.debugSnapshot(), to: args[1])   // usage <输出.json>：目前的文件和下一份要送的
        case "usageage": UsageStats.shared.debugAge(days: Int(args[1]) ?? 1)   // usageage <天数>：把今天的汇总改成几天前
        case "usagesend": Task { await UsageStats.shared.sendPending() }
        // 全域快捷键（R11.3）：不能送按键，用这个模拟按下
        case "hotkey":   // hotkey [bookmark|mic]：模拟按下 ⌃⌥⌘R（或 ⌃⌥⌘B、⌃⌥⌘M）
            switch args.count > 1 ? args[1] : "" {
            case "bookmark": GlobalHotKey.shared.fireBookmark()
            case "mic": GlobalHotKey.shared.fireMic()
            default: GlobalHotKey.shared.fire()
            }
        case "hotkeyenable": GlobalHotKey.shared.setEnabled(args[1] == "1")
        // 点通知后的动作（系统的点击没办法模拟，直接调用同一个处理函数）
        case "opennotification": if let id { model.notifier.onOpen?(id) }
        // exportsheet 1 [<项目> <格式> [<存档路径>]]：打开导出对话框、选好项目和格式；给了存档路径时「存档…」不开存档面板、
        // 直接写到那里（截导出中的对话框、验 ✕ 和 Esc 取消，design §94）。exportsheet 0：关掉（同按 ✕）
        case "exportsheet":
            if args.count < 2 || args[1] == "1" {
                ExportSheet.debugChoice = args.count > 3 ? (ExportItem(rawValue: args[2]) ?? .notes, args[3]) : nil
                ExportSheet.debugSaveURL = args.count > 4 ? URL(fileURLWithPath: args[4]) : nil
                model.openExportSheet()
            } else { model.showExportSheet = false }
        // quit：照正常流程结束拾音（录音中、有工作时等于在确认对话框按「结束」）
        case "quit":
            confirmQuit = true
            NSApp.terminate(nil)
        // benchsave <会议 id> <段数> <输出.json>：存一份假的逐字稿，量 saveTranscript 花多久（design §20.11）
        case "benchsave":
            guard let meetingId = id, let count = Int(args[2]) else { return }
            let segments = (0..<count).map { i in
                Segment(meetingId: meetingId, seq: i, start: Double(i), end: Double(i + 1), text: "测试段落 \(i) Kubernetes 部署",
                        lowConfidence: false, speaker: nil, kind: "final")
            }
            let start = Date()
            do {
                try model.db.saveTranscript(meetingId, segments: segments, duration: count, speakerCount: 0)
                write(["seconds": Date().timeIntervalSince(start)], to: args[3])
            } catch {
                write(["error": "\(error)"], to: args[3])
            }
        // epipe <输出.json>：子程序没读完输入就结束（design §20.1）。拾音不能被 SIGPIPE 结束
        case "epipe":
            let path = args[1]
            var current = sigaction()
            sigaction(SIGPIPE, nil, &current)
            let ignored = unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self) == 1   // SIG_IGN
            Task {
                do {
                    let result = try await Subprocess(URL(fileURLWithPath: "/usr/bin/true"), []).run(input: Data(count: 1 << 20))
                    write(["status": Int(result.status), "survived": true, "sigpipeIgnored": ignored], to: path)
                } catch {
                    write(["error": error.localizedDescription, "survived": true, "sigpipeIgnored": ignored], to: path)
                }
            }
        // 麦克风权限被拒时的提醒（R1.8）：真的拒绝要用户操作，这里只看画面
        case "permdenied": model.recorder.permissionDenied = args.count < 2 || args[1] == "1"
        case "info": model.selection = id; model.updateInfo(title: args[2], date: args[3], participants: args[4])
        case "closewindow":
            let prefix = args.count > 1 ? args[1] : "main"
            NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix(prefix) == true }.forEach { $0.close() }
        case "openwindow": model.openWindowById?(args[1])
        case "windowlevel":   // windowlevel <窗口 id 开头> desktop|normal：放到桌面层（被所有窗口盖住，screencapture -l 照样截得到），不出现在用户的画面上
            let level = args.count > 2 && args[2] == "desktop" ? NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow))) : .normal
            NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix(args[1]) == true }.forEach { $0.level = level }
        // windowshot <窗口 id 或编号> <输出.png>：app 自己把窗口的内容画成图（屏幕上锁、窗口在桌面层或别的桌面也画得出来，
        // 输入框这些 AppKit 组件照样画；snapshot 的 ImageRenderer 画不出来）
        case "windowshot":
            guard args.count > 2, let window = NSApp.windows.first(where: { $0.identifier?.rawValue == args[1] || "\($0.windowNumber)" == args[1] }),
                  let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { break }
            view.cacheDisplay(in: view.bounds, to: rep)
            // 画出来的内容没有窗口的底色（材质、背景是窗口服务器画的），先铺上窗口的底色再叠上去
            let output = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            output.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: output)
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
            }
            rep.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            try? output.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[2]))
        case "exportui": model.openExportSheet()   // 等于按工具列的「导出」
        case "togglesidebar":   // togglesidebar [show|hide]：等于按工具列的侧栏按钮（不用座标点，工具列的按钮位置会跟着画面变）
            guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) else { break }
            func split(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first }
            guard let controller = window.contentView.flatMap(split)?.delegate as? NSSplitViewController,
                  let sidebar = controller.splitViewItems.first else { break }
            let want = args.count > 1 ? args[1] == "show" : sidebar.isCollapsed
            if want == sidebar.isCollapsed { controller.toggleSidebar(nil) }
        case "mousehold": model.debugMouseHeld = args.count > 1 && args[1] == "on"   // mousehold on|off：当成左键按着（选中会议时先不换会议页，design §77）
        case "setkey": try? Keychain.set(args[1], args[2])          // setkey anthropic|openai <key>
        case "delkey": Keychain.delete(args[1])
        case "settings": model.openWindowById?(SettingsPage.windowID)
        case "preview":   // preview <settings|onboarding [步骤]|import|rename|stoptimer|menubar|askall|activity> [front] [height=<点>]（import：导入对话框；rename：说话者的改名小窗口，design §26.2、§24.2）
            // 设置窗口要 app 在前景才打得开；这里把画面放进桌面层的无边框窗口（被所有窗口盖住；
            // 屏幕外的窗口截不到），不抢前景，再用 screencapture -l 截（closewindow <settings|onboarding>-preview 关掉）。
            // preview detail：目前选中的会议页（量长会议的性能用，design §21.12：不在画面上的窗口 SwiftUI 不更新）
            let onboarding = args.count > 1 && args[1] == "onboarding"
            let detailPage = args.count > 1 && args[1] == "detail"
            // preview settings <页面代号或 0～10>：预览窗口一开始停在那一页（provider、templates、recording、transcription、models、
            // speakers、glossary、general、ai、enterprise、status，R108）
            let settingsPreview = args.count > 1 && args[1] == "settings"
            let pageArg = args.count > 2 && !args[2].hasPrefix("height=") && args[2] != "front" ? args[2] : ""
            SettingsView.previewPage = settingsPreview
                ? SettingsPage(rawValue: pageArg) ?? Int(pageArg).flatMap { SettingsPage.allCases.indices.contains($0) ? SettingsPage.allCases[$0] : nil } ?? .provider
                : nil
            // height=<点>：设置页要看下面的段落时拉高（桌面层的窗口卷不了）
            let height = args.first { $0.hasPrefix("height=") }.flatMap { Double($0.dropFirst(7)) }
            SettingsView.previewHeight = height.map { CGFloat($0) }
            let size = detailPage ? NSSize(width: 1100, height: 760)
                : settingsPreview ? NSSize(width: 820, height: height ?? 620) : NSSize(width: 640, height: height ?? 560)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            // 加 front：放在一般窗口层（会出现在用户画面上），辅助功能才看得到、按得到里面的按钮
            let front = args.contains("front")
            window.level = front ? .normal : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
            window.collectionBehavior = front ? [.canJoinAllSpaces] : [.canJoinAllSpaces, .stationary]
            window.identifier = NSUserInterfaceItemIdentifier(onboarding ? "onboarding-preview" : detailPage ? "detail-preview" : "settings-preview")
            window.title = window.identifier!.rawValue
            window.isReleasedWhenClosed = false
            // editinfo、replace：会议页里自己打开的弹窗（编辑会议信息、用词修正，design §80），用目前选中的会议
            if args.count > 1, ["import", "rename", "editinfo", "replace", "rediarize", "noteseditor", "stoptimer", "menubar", "askall", "account", "cloudenable", "activity",
                                "sharedfolder", "sharedmove", "floatmenu"].contains(args[1]) {
                window.identifier = NSUserInterfaceItemIdentifier("\(args[1])-preview")
                window.title = window.identifier!.rawValue
                let view: AnyView = switch args[1] {
                case "import": AnyView(ImportSheet(urls: [URL(fileURLWithPath: "/tmp/周会 0827.m4a")]).environment(model))   // l10n-skip
                case "cloudenable": AnyView(CloudEnableSheet(cloud: ICloudSync.shared.isOn ? .icloud : .server).environment(model))   // 第一次打开的说明（design §117.5）
                // 共用文件夹（design §126.4）：preview sharedfolder <文件夹>、preview sharedmove <文件夹>（目前选中的会议移进去的说明）
                case "sharedfolder":
                    if args.count > 2, let folder = named(args[2]) { AnyView(SharedFolderSheet(folderId: folder).environment(model)) } else { AnyView(EmptyView()) }
                case "sharedmove":
                    if args.count > 2, let folder = named(args[2]), let id = model.selection {
                        AnyView(SharedFolderMoveSheet(prompt: SharedMovePrompt(ids: [id], folderId: folder)).environment(model))
                    } else { AnyView(EmptyView()) }
                case "activity": AnyView(ActivityPanel().environment(model))   // 铃铛的动态（design §123.4；真的是 popover，截不到）
                // 自己画的菜单（R153、design §128.5）：preview floatmenu folder <文件夹>（「⋯」）、move <文件夹>（「移到…」的子菜单）、
                // meeting（选到的会议的「移到文件夹」子菜单）。真的菜单开在用户的画面上，截屏用这个
                case "floatmenu":
                    {
                        let kind = args.count > 2 ? args[2] : "folder"
                        let folder = args.count > 3 ? named(args[3]) : nil
                        func submenu(_ entries: [MenuEntry], _ title: String) -> [MenuEntry] {
                            for entry in entries where entry.title == title { if case .submenu(let items) = entry.kind { return items } }
                            return []
                        }
                        let entries: [MenuEntry] = switch kind {
                        case "move": folder.map { submenu(model.folderMenu($0), String(localized: "移到")) } ?? []
                        case "meeting": model.selection.map { submenu(model.meetingMenu([$0]), String(localized: "移到文件夹")) } ?? []
                        default: folder.map { model.folderMenu($0) } ?? []
                        }
                        return AnyView(FloatingMenuView(state: FloatingMenuState(entries: entries) {}).environment(model))
                    }()
                case "editinfo":
                    if let meeting = model.detail?.meeting { AnyView(EditInfoForm(meeting: meeting) {}.environment(model)) } else { AnyView(EmptyView()) }
                case "replace": AnyView(ReplaceSheet(initialFind: "Lumeo").environment(model))
                case "stoptimer": AnyView(StopTimerSheet().environment(model))   // 定时停止的「指定时间…」（design §84）
                case "menubar": AnyView(MenuBarContent().environment(model).tint(.celadon))   // 菜单列的小窗口（snapshot 画不出里面的 Menu）
                case "noteseditor":   // 编辑会议记录（记录标签页的「编辑」，R6.6）
                    if let notes = model.detail?.notes {
                        AnyView(NotesEditor(notes: .constant(notes)) { _ in }.frame(width: 900, height: 560).environment(model))
                    } else { AnyView(EmptyView()) }
                case "askall": AnyView(AskAllView().frame(width: 640, height: 560).environment(model))   // 问所有会议的窗口（design §107）
                case "account": AnyView(AccountSheet().environment(model).tint(.celadon))   // 旧用户的账号弹窗（design §109.3）
                case "rediarize":   // 重新识别说话者（示范会议没有录音，requestRediarize 打不开）
                    { model.rediarizeMeetingId = model.selection; return AnyView(RediarizeSheet().environment(model)) }()
                // rename [说话者编号]：重命名说话者的弹窗（R160.2），用目前选中的会议
                default: AnyView(RenameSpeakerSheet(idx: args.count > 2 ? Int(args[2]) ?? 2 : 2).environment(model))
                }
                window.contentView = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
                window.setContentSize(window.contentView!.fittingSize)
            } else if detailPage {
                window.contentView = NSHostingView(rootView: AnyView(DetailPreview().environment(model)))
            } else {
                window.contentView = onboarding
                    ? NSHostingView(rootView: AnyView(OnboardingView(startStep: args.count > 2 ? Int(args[2]) ?? 0 : 0).environment(model)))
                    : NSHostingView(rootView: AnyView(SettingsView().environment(model)))
            }
            window.orderFrontRegardless()
        case "notifystatus":
            Task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                write(["authorization": settings.authorizationStatus.rawValue], to: args[1])
            }
        default: log.error("unknown debug command \(name)")
        }
    }

    /// coach prepare <title> <preparation.json> <result.json> | start <id> | append|review <id> <seconds> <text>
    /// coach analyze|stop|open|show <id> [output.json] | mark <id> <question UUID> <pending|asked|ignored>
    private static func coachCommand(_ args: [String]) {
        let model = AppModel.shared
        guard let command = args.first else { return }
        let id = args.count > 1 ? Int64(args[1]) : nil
        do {
            switch command {
            case "prepare" where args.count >= 4:
                let value = try JSONDecoder().decode(MeetingPreparation.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
                let mid = model.saveMeetingPreparation(id: nil, title: args[1], preparation: value)
                write(["id": mid ?? -1, "error": model.errorMessage ?? ""], to: args[3])
            case "start":
                guard let id, var meeting = try model.db.meeting(id) else { return }
                meeting.source = "recording"
                try model.db.updateMeeting(meeting)
                model.coach.begin(id)
                model.coach.debugRecording = true
            case "pause": model.coach.debugRecording = false
            case "resume": model.coach.debugRecording = true
            case "append" where args.count >= 4:
                guard let id else { return }
                let start = Double(args[2]) ?? 0
                try model.db.appendLiveSegment(id, start: start, end: start + 5, text: args[3])
            case "review" where args.count >= 4:
                guard let id else { return }
                let start = Double(args[2]) ?? 0
                try model.db.appendReviewedSegment(id, start: start, end: start + 5, text: args[3])
            case "analyze": if let id { model.coach.analyze(id) }
            case "stop": model.coach.stop()
            case "finish":
                model.coach.stop()
                if let id, var meeting = try model.db.meeting(id) {
                    meeting.source = "transcript"
                    try model.db.updateMeeting(meeting)
                    try model.db.pool.write { db in
                        try db.execute(sql: "UPDATE segments SET kind = 'final' WHERE meeting_id = ? AND kind = 'reviewed'", arguments: [id])
                    }
                    model.reload()
                }
            case "mark" where args.count >= 4:
                if let id, let status = CoachQuestion.Status(rawValue: args[3]) { model.markCoachQuestion(id, question: args[2], status: status) }
            case "enabled" where args.count >= 3:
                if let id { model.setCoachEnabled(id, enabled: args[2] == "1") }
            case "show" where args.count >= 3:
                guard let id else { return }
                let state = try model.db.assistance(id)
                let data = try JSONEncoder().encode(state)
                write(["state": try JSONSerialization.jsonObject(with: data), "busy": model.coach.busy,
                       "message": model.coach.message, "active": model.coach.meetingId ?? -1,
                       "reference": state?.notesReference ?? ""], to: args[2])
            case "open":
                if let id { model.selection = id; model.tab = .ask }
                else { model.openPreparation() }
            case "failrecording": if let id { try model.preservePreparationOrDelete(id); model.reload() }
            default: break
            }
        } catch { model.errorMessage = error.localizedDescription }
    }

    private static func state() -> [String: Any] {
        let model = AppModel.shared
        var out: [String: Any] = [
            "selection": model.selection ?? -1,
            // 多选、清空垃圾桶、分割会议（design §62、§64）
            "multiSelected": model.multiSelected, "showTrash": model.showTrash, "trashCount": model.trash.count,
            "confirmPurge": model.confirmPurge ?? [],
            "confirmEmptyTrash": model.confirmEmptyTrash, "splitMeetingRequest": model.splitMeetingRequest ?? -1,
            "splittingMeeting": model.applyingEdit ?? -1,
            "tab": model.tab.rawValue, "reviewExpanded": model.reviewExpanded, "userNotesExpanded": model.userNotesExpanded,
            "notesView": UserDefaults.standard.string(forKey: AppSettings.notesViewKey) ?? "list",
            "folderRules": model.folderRules.map { ["folder": model.folderName($0.folderId), "folderId": $0.folderId, "keywords": $0.keywords, "people": $0.people,
                                                    "templateId": $0.templateId ?? ""] as [String: Any] },
            "confirmRemovePerson": model.confirmRemovePerson ?? -1,
            "confirmDeleteFolder": model.folderName(model.confirmDeleteFolder),
            "renameTarget": model.renameTarget?.id ?? "",
            "editingNoteItem": model.editingNoteItem.map { "\($0)" } ?? "",
            "sidebarCollapsed": model.sidebarCollapsed.sorted(), "sidebarExpanded": model.sidebarExpanded.sorted(),
            "sidebarOrder": model.sidebarFolderItems.map(\.key), "showImportSheet": model.showImportSheet,
            "floatingMenu": FloatingMenuController.shared.debugTitles, "floatingMenuState": FloatingMenuController.shared.debugState,
            "floatingMenuWindow": FloatingMenuController.shared.debugWindowNumber, "floatingMenuLayout": FloatingMenuController.shared.debugLayout,
            "list": ["sort": model.meetingSort.rawValue, "group": model.effectiveGrouping.rawValue,
                     "filter": ["review": model.meetingFilter.needsReview, "mine": model.meetingFilter.myActionItems,
                                "person": model.meetingFilter.personId ?? -1, "template": model.meetingFilter.templateId ?? ""] as [String: Any],
                     "filterSummary": model.filterSummary, "myName": model.myName ?? "",
                     "ids": model.filteredMeetings.map(\.id),
                     "groups": model.meetingGroups.map { ["title": $0.title, "count": $0.rows.count] as [String: Any] }] as [String: Any],
            // 本地 MCP（design §44.6）：开关、启动档
            "mcp": ["enabled": AppSettings.mcpEnabled, "launcher": MCPSetup.launcherURL.path,
                    "launcherExists": FileManager.default.fileExists(atPath: MCPSetup.launcherURL.path)] as [String: Any],
            // 播放条上的议题带（design §43.3）：选中中的会议，长度同播放条
            "topicRanges": model.detail.flatMap { d in
                d.notes.map { MindMap.topicRanges(notes: $0, duration: max(model.player.duration, Double(d.meeting.durationSeconds ?? 0)),
                                                  untitled: MindMap.topicLabel(.interface)) }
            }.map { $0.map { ["branch": $0.branch, "title": $0.title, "start": $0.start, "end": $0.end] } } ?? [],
            "topicHover": model.debugTopicHover ?? -1,   // 当成滑过的议题带那一段（design §87），没有是 -1
            // 会议的参考文件（design §39.7）：选中中的会议
            "documents": (model.detail?.documents ?? []).map { d -> [String: Any] in
                let use = model.detail?.documentUse[d.id ?? 0]
                return ["id": d.id ?? 0, "name": d.name, "kind": d.kind, "file": d.file, "pages": d.pageTexts.count, "ocr": d.ocr,
                        "chars": d.pageTexts.reduce(0) { $0 + $1.count },
                        "includedPages": use?.includedPages ?? 0, "truncated": use?.truncated ?? false]
            },
            "readingDocuments": Dictionary(uniqueKeysWithValues: model.readingDocuments.map { (String($0.key), $0.value) }),
            "documentsChanged": model.documentsChanged.sorted(),
            // 会议中的画面（design §83.8）：选中中的会议
            "screens": (model.detail?.screens ?? []).map { s -> [String: Any] in
                ["id": s.id ?? 0, "at": s.at ?? 0, "file": s.file, "reading": model.readingScreens.contains(s.id ?? 0),
                 "chars": s.screenText.count, "text": String(s.screenText.prefix(80)),
                 "exists": FileManager.default.fileExists(atPath: s.fileURL.path)]
            },
            "screensChanged": model.screensChanged.sorted(),
            "screenshotProblem": model.screenshotProblem.map { "\($0)" } ?? "",
            "screenPreview": model.screenPreview?.lastPathComponent ?? "",
            "movingScreen": model.movingScreen ?? 0,
            "screenshotHotKey": GlobalHotKey.shared.isScreenshotRegistered,
            // 选中的会议：说话者的名字、来源、建议、最像的几位认识的人（R33，「自动」名字的菜单）
            "speakers": (model.detail?.speakers ?? [:]).keys.sorted().map { idx -> [String: Any] in
                ["idx": idx, "name": model.detail?.speakers[idx] ?? "", "source": model.detail?.speakerSources[idx] ?? "",
                 "suggestion": model.detail?.speakerSuggestions[idx]?.name ?? "", "candidates": model.detail?.speakerCandidates[idx] ?? []]
            },
            "glossary": model.glossary.map(\.term),
            "glossarySuggestions": model.glossarySuggestions.map { ["term": $0.term, "source": $0.sourceLabel] },
            "glossarySelection": model.glossary.filter { model.glossarySelection.contains($0.id ?? -1) }.map(\.term),
            "glossaryFind": model.glossaryQuery,
            "glossaryFindHint": model.glossaryFindHint(model.glossaryQuery) ?? "",
            "environment": model.environment.items.map { ["name": $0.name, "ok": $0.ok, "detail": $0.detail, "fix": $0.fix] },
            "meetings": model.meetings.map { ["id": $0.id, "title": $0.meeting.displayTitle, "date": $0.meeting.meetingDate,
                                               "status": model.status($0).label, "audio": $0.meeting.audioFile,
                                               "template": $0.meeting.templateId, "folder": model.folderName($0.meeting.folderId), "folderId": $0.meeting.folderId.map { $0 as Any } ?? NSNull()] },
            "queuedCount": model.queuedCount,
            "transcribeQueue": model.transcribeQueue,
            "glossaryGroups": model.glossaryGroups.map { group in
                ["id": group.id ?? 0, "name": group.name, "terms": model.glossaryMemberships.values.count { $0.contains(group.id ?? 0) }] as [String: Any]
            },
            "filteredCount": model.filteredMeetings.count,
            "menuBarSymbol": model.menuBarSymbol,
            "micStatus": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
            "openMainWindowReady": model.openMainWindow != nil,
            "detailMeeting": model.detail?.meeting.id ?? -1,
            "applyingEdit": model.applyingEdit ?? -1,
            "editingMeeting": model.editingMeeting ?? -1,
            "editor": MeetingEditor.debugCurrent.map { e -> [String: Any] in
                ["start": e.start, "end": e.end, "deleted": e.deleted.map { [$0.lowerBound, $0.upperBound] }, "cut": e.cut ?? -1,
                 "playhead": e.playhead, "zoom": e.zoom, "total": e.total, "isPlaying": e.isPlaying, "hasChanges": e.hasChanges,
                 "planDuration": e.plan.duration, "preview": e.debugPreview, "pieces": e.plan.pieces.map { [$0.meetingId, $0.start, $0.end] as [Any] }]
            } ?? [:],
            "meetingEdit": model.detail.flatMap { try? model.db.editRecord($0.meeting.id!) }.map { r -> [String: Any] in
                ["audioFile": r.audioFile, "daysLeft": r.daysLeft(), "splitInto": r.splitIds, "mergedFrom": r.mergedIds, "editedAt": r.editedAt]
            } ?? [:],
            // 侧栏的表格（拖动，design §77）：直直往上下拖会不会开始拖动
            "sidebarTables": NSApp.windows.filter { $0.identifier?.rawValue == "main" }.flatMap { window -> [[String: Any]] in
                func tables(_ view: NSView) -> [NSTableView] { (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables) }
                return window.contentView.map(tables)?.map {
                    ["class": String(describing: type(of: $0)), "verticalMotionCanBeginDrag": $0.verticalMotionCanBeginDrag,
                     "allowsMultipleSelection": $0.allowsMultipleSelection, "rows": $0.numberOfRows]
                } ?? []
            },
            "running": model.runner.running.map { lane, r in
                ["lane": lane.rawValue, "job": r.job.id ?? 0, "kind": r.job.kind.rawValue, "stage": r.stage, "progress": r.progress ?? -1,
                 "remaining": r.remaining ?? -1, "server": r.server.map { ["text": $0.text, "waiting": $0.waiting, "queued": $0.queued] } as Any] },
            "enterprise": EnterpriseServer.shared.debugState,
            // 找到的 claude、codex、agy：用户自己装的，或桌面版附的（design §37.4）
            "tools": ["claude": Paths.locateTool("claude").map { ["path": $0.url.path, "desktopApp": $0.desktopApp ?? ""] } as Any,
                      "codex": Paths.locateTool("codex").map { ["path": $0.url.path, "desktopApp": $0.desktopApp ?? "",
                                                                "extraPath": $0.extraPath] } as Any,
                      "agy": Paths.locateTool("agy").map { ["path": $0.url.path, "desktopApp": $0.desktopApp ?? ""] } as Any,
                      "claudeDesktop": DesktopApps.hasClaude],
            "transcriptionEngine": AppSettings.transcriptionEngine,
            "textSize": TextSize.level,   // 会议内容的文字大小（design §38.5）
            // 实时逐字稿翻译（design §106.4）
            "liveTranslation": { () -> [String: Any] in
                let t = model.liveTranslator
                let status: String = switch t.status {
                case .unavailable: "unavailable"
                case .needsDownload: "needsDownload"
                case .ready: "ready"
                case .failed(let reason): "failed: \(reason)"
                }
                return ["enabled": AppSettings.liveTranslation, "status": status, "translated": t.translations.count, "pending": t.pendingCount,
                        "available": LiveTranslator.pair(for: model.recorder.language) != nil, "volatile": t.volatile?.text ?? "",
                        "asked": AppSettings.liveTranslationAsked, "display": AppSettings.translationDisplay.rawValue,
                        "offer": !AppSettings.liveTranslationAsked && model.recorder.isRecording && LiveTranslator.pair(for: model.recorder.language) != nil && t.status != .unavailable]
            }(),
            // 麦克风暂停的时段、⌃⌥⌘M（design §90.2）：end 是 -1 表示还没继续
            "micPauses": { () -> [String: Any] in
                let live: [[Double]] = model.recorder.micPauses.map { [$0.start, $0.end ?? -1] }
                let detail: [[Double]] = (model.detail?.micPauses ?? []).map { [$0.start, $0.end ?? -1] }
                return ["live": live, "detail": detail, "hotkey": GlobalHotKey.shared.isMicRegistered]
            }(),
            // 字幕窗口（design §106.5、§106.8）
            "subtitle": ["visible": SubtitlePanel.shared.isVisible, "modelVisible": model.subtitlesVisible,
                         "frame": SubtitlePanel.shared.frame.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? [],
                         "lines": SubtitleLine.lines(model).map { ["primary": $0.primary, "secondary": $0.secondary ?? "", "volatile": $0.volatile] as [String: Any] },
                         "hotkey": GlobalHotKey.shared.isSubtitleRegistered],
            // 会议页逐字稿的翻译（design §106.8）
            "transcriptTranslation": { () -> [String: Any] in
                let t = model.transcriptTranslation
                let status: String = switch t.status {
                case .unavailable: "unavailable"
                case .needsDownload: "needsDownload"
                case .ready: "ready"
                case .failed(let reason): "failed: \(reason)"
                }
                return ["meetingId": t.meetingId ?? -1, "done": t.done, "total": t.total, "status": status, "cached": t.texts.count,
                        "downloading": t.downloadConfiguration != nil]
            }(),
            // 提醒事项（design §52.2）：假的列表里的每一项、目前这场会议的状态
            "reminders": FakeReminders.shared.entries.map { entry -> [String: Any] in
                ["title": entry.item.title, "notes": entry.item.notes, "url": entry.item.url.absoluteString, "completed": entry.completed,
                 "due": entry.item.due.map { "\($0.year ?? 0)-\($0.month ?? 0)-\($0.day ?? 0)" } ?? ""]
            },
            "reminderStatus": model.reminderStatus,
            "island": RecordingIsland.shared.debugInfo,   // 录音岛（design §57.3）
            // 人物页（design §60.2）
            "sidebarMode": model.sidebarMode.rawValue, "selectedPerson": model.selectedPerson ?? -1,
            "peopleOverview": model.peopleOverview.map { ["id": $0.id, "name": $0.name, "meetings": $0.meetingCount,
                                                          "last": $0.lastMeetingDate ?? "", "me": $0.isMe] },
            // 我的声音（design §56.3）
            "selfPerson": ((try? model.db.enrollment()) ?? nil).map { ["id": $0.personId, "name": $0.name, "createdAt": $0.createdAt] } as Any,
            "remindersAccess": Reminders.store.access.rawValue,
            "player": ["loaded": model.player.isLoaded, "playing": model.player.isPlaying, "anchor": model.player.anchor ?? "",
                       "time": model.player.currentTime, "duration": model.player.duration, "rate": model.player.rate,
                       "mixing": model.player.isMixing,
                       "mix": ChannelMix.stats.withLock { ["frames": $0.frames, "sourcePeaks": $0.sourcePeaks, "mixedPeak": $0.mixedPeak] }],
            "recorder": ["recording": model.recorder.isRecording, "paused": model.recorder.isPaused, "micPaused": model.recorder.micPaused,
                         "meetingId": model.recorder.meetingId ?? -1, "elapsed": model.recorder.elapsed,
                         "micLevel": model.recorder.micLevel, "systemLevel": model.recorder.systemLevel,
                         "liveLines": model.recorder.liveLines.count, "volatile": model.recorder.volatileText,
                         "liveStatus": model.recorder.liveStatus, "permissionDenied": model.recorder.permissionDenied,
                         "levelCheck": model.recorder.levelCheck,   // 收音提醒（design §26.1）
                         "permissionRestarts": model.recorder.permissionRestarts,   // 允许了权限而重新接上电脑声音（design §51.1）
                         "systemSilent": model.recorder.systemSilent,
                         "idle": model.recorder.idleInfo,   // 忘了停止录音（design §35）
                         "stopTimer": model.recorder.stopTimerInfo,   // 定时停止（design §84）
                         "failure": model.recorder.failureMessage ?? "", "language": model.recorder.language.rawValue,
                         "languageSwitch": model.recorder.languageSwitch.map { "\($0.from.rawValue)→\($0.to.rawValue)" } ?? "",
                         "deviceWarning": model.recorder.deviceWarning ?? "",
                         "restarts": model.recorder.restartInfo,   // 重新连接的节奏（design §50.4）
                         "capture": model.recorder.captureInfo,   // 各声道实际的采样速度、电脑声音的格式（design §50.4）
                         // 麦克风（design §38.7）
                         "micDevice": model.recorder.micDevice.map { ["name": $0.name, "uid": $0.uid, "bluetooth": $0.isBluetooth] } as Any,
                         "micHint": model.recorder.micHint.map { ["text": $0.text, "builtIn": $0.builtIn?.name ?? ""] } as Any,
                         // 录音中提问（design §129.3）：右栏的标签页、问答、卷到哪一句、不能问的原因
                         "sideTab": model.recordingSideTab.rawValue,
                         "liveQuestions": liveQuestionsInfo(model),
                         "liveJump": model.liveJump.flatMap { jump in model.recorder.liveLines.first { $0.id == jump.line }?.start } ?? -1,
                         "liveAskReason": model.liveAskUnavailableReason ?? ""],
            "microphones": ["inputs": MicrophoneMonitor.shared.inputs.map { ["name": $0.name, "uid": $0.uid, "bluetooth": $0.isBluetooth,
                                                                            "builtIn": $0.isBuiltIn] },
                            "default": MicrophoneMonitor.shared.defaultInput?.uid ?? "", "setting": AppSettings.inputDeviceUID],
            "languages": ["defaultMeeting": AppSettings.defaultMeetingLanguage.rawValue, "interface": MeetingLanguage.interface.rawValue,
                          "interfaceScript": MeetingLanguage.interfaceCode, "chineseScript": "simplified",
                          "preferred": Locale.preferredLanguages.first ?? ""],
            "models": ["breeze": "\(model.models.state)", "japanese": "\(model.models.state(.japanese))",
                       "qwen": "\(model.models.combinedState(.qwen))",
                       "languageDetection": "\(model.models.state(.languageDetection))", "diarizer": "\(model.models.diarizerState)",
                       "nemotron": "\(model.models.nemotronState)", "diarizationModel": AppSettings.diarizationModel.rawValue,
                       "source": AppSettings.modelSource.rawValue, "connectivityFailed": model.models.connectivityFailed,
                       "diarizerFilesComplete": DiarizerFiles.isComplete()],
            "exportMeeting": model.exportMeetingId as Any,
            "search": ["query": model.searchQuery, "searched": model.searchedQuery, "rebuilding": model.rebuildingSearch, "results": model.searchResults.map { ["meeting": $0.meetingId, "kind": $0.kind.rawValue, "ref": $0.ref, "snippet": $0.snippet] }],
            "trash": model.trash.map { $0.id },
            "dialogs": AppDialog.openIds,   // 开着的拾音样式弹窗（R160.1）
            "pendingDialogs": AppDialog.pendingIds,   // 等主窗口出现才打开的
            "renamingSpeaker": model.renamingSpeaker ?? -1,
            "templates": model.templates.map { $0.id },
            "folders": model.folders.map { ["name": $0.name, "count": $0.count, "id": $0.id, "shared": model.folderSharing($0.id),
                                             "sharedOthers": model.folderRecord($0.id)?.sharedOthers ?? 0,
                                             "parent": model.folderTree.parent($0.id) ?? NSNull(), "path": model.folderPathText($0.id)] },
            "folderFilter": model.folderName(model.folderFilter),
            "update": ["state": model.updater.state.label, "prompt": model.updater.prompt?.version ?? "",
                       "received": model.updater.progress?.received ?? -1, "total": model.updater.progress?.total ?? -1,
                       "progressText": model.updater.progress?.text ?? "",
                       "version": Updater.currentVersion, "feed": Updater.feedURLString],
            "hotkey": ["registered": GlobalHotKey.shared.isRegistered, "status": Int(GlobalHotKey.shared.status),
                       "bookmarkRegistered": GlobalHotKey.shared.isBookmarkRegistered],
            "notifications": model.notifier.recent,
            "notificationSounds": model.notifier.sounds,
            "filteredIds": model.filteredMeetings.map(\.id),
            "highlightSegment": model.highlightSegment ?? -1,
            "errorMessage": model.errorMessage ?? "",
            "noticeMessage": model.noticeMessage ?? "",
            "helperResult": model.helperResult.map { ["meetingId": $0.meetingId, "text": $0.text] } as Any,
            "reviewFinished": model.reviewFinished.sorted(),
            // 版本记录（design §89）：选中中的会议，目前的在最前面；viewingNotesVersion 是正在看的那一版（-1 是目前的）
            "notesHistory": model.selection.flatMap { try? model.db.notesHistory($0) }.map { $0.map { e -> [String: Any] in
                ["versionId": e.versionId ?? -1, "templateId": e.templateId ?? "", "label": model.notesVersionLabel(e),
                 "time": e.time ?? "", "title": e.notes.title]
            } } ?? [],
            "viewingNotesVersion": model.viewingNotes?.versionId ?? -1,   // 记录顶部可以显示「待确认都处理完了」的会议（design §88）
            // 在 Dock 显示拾音（design §113）：policy 0 是 regular（Dock 有图标）、1 是 accessory
            "dockIcon": ["policy": NSApp.activationPolicy().rawValue, "openWindow": DockIcon.hasOpenWindow, "setting": AppSettings.showDockIcon],
            // 正在用麦克风的别的 app（design §45.2；MeetingDetector 读 Core Audio 的程序对象）
            "microphoneUser": model.meetingDetector.microphoneUser()?.name ?? "",
            // 提问标签页上列着的问答是哪几场的（整个 app 只有一份，换会议时不能被别场的回答盖掉）
            "meetingQuestions": model.meetingQuestions.map { ["meeting": $0.meetingId ?? -1, "question": $0.question] },
            // 窗口的最小尺寸（SwiftUI 依内容算的）：录音中卡住的调查用；sharing 是分享画面时藏不藏（0 none、1 readOnly，design §53）
            "windows": NSApp.windows.map { ["id": $0.identifier?.rawValue ?? "", "title": $0.title, "visible": $0.isVisible,
                                            "minWidth": $0.contentMinSize.width, "minHeight": $0.contentMinSize.height,
                                            "minSizeW": $0.minSize.width, "minSizeH": $0.minSize.height,
                                            "width": $0.frame.width, "height": $0.frame.height,
                                            "number": $0.windowNumber, "sharing": $0.sharingType.rawValue,
                                            "class": String(describing: type(of: $0)), "panel": $0 is NSPanel, "titled": $0.styleMask.contains(.titled),
                                            "miniaturized": $0.isMiniaturized,
                                            // 最大尺寸可能是无限大（录音岛），JSON 写不进去会当掉：写 -1
                                            "resizable": $0.styleMask.contains(.resizable), "maxW": finite($0.maxSize.width), "maxH": finite($0.maxSize.height),
                                            "contentMaxW": finite($0.contentMaxSize.width), "contentMaxH": finite($0.contentMaxSize.height)] },
        ]
        if let status = model.detailStatus { out["detailStatus"] = status.label }
        if let detail = model.detail {
            out["transcribedWith"] = detail.meeting.transcribedWith
            out["canUpgradeTranscript"] = model.canUpgradeTranscript(detail.meeting)   // design §21.17
            out["minSpeakers"] = detail.meeting.minSpeakers ?? 0   // design §23
            out["showRediarizeSheet"] = model.showRediarizeSheet
            out["speakerCheck"] = detail.meeting.speakerCheck ?? -1   // design §24.6
            out["showsSpeakerHint"] = detail.showsSpeakerHint
            out["speakerUndo"] = (try? model.db.speakerUndoLabel(detail.meeting.id!)) ?? ""
            out["manualSegments"] = detail.segments.filter(\.speakerManual).count
        }
        return out
    }

    /// 提示文字是 placeholder 的输入框（依画面上的顺序）
    private static func textField(placeholder: String, index: Int) -> NSTextField? {
        var found: [NSTextField] = []
        func walk(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable,
               field.placeholderString == placeholder || field.placeholderAttributedString?.string == placeholder {
                found.append(field)
            }
            view.subviews.forEach(walk)
        }
        for window in NSApp.windows where window.isVisible { window.contentView.map(walk) }
        return found.indices.contains(index) ? found[index] : nil
    }

    /// 所有看得到的窗口里，标签或标题等于 label 的按钮（依组件树的顺序）
    private static func accessibilityButtons(label: String) -> [NSAccessibilityProtocol] {
        var found: [NSAccessibilityProtocol] = []
        func walk(_ element: NSAccessibilityProtocol, depth: Int) {
            guard depth < 80 else { return }
            if element.accessibilityRole() == .button,
               element.accessibilityLabel() == label || element.accessibilityTitle() == label {
                found.append(element)
            }
            for child in element.accessibilityChildren() ?? [] {
                if let child = child as? NSAccessibilityProtocol { walk(child, depth: depth + 1) }
            }
        }
        for window in NSApp.windows where window.isVisible { walk(window, depth: 0) }
        return found
    }

    /// 主窗口里可以编辑的 NSTextView（笔记标签页、录音画面的笔记输入框）
    private static func notesTextView() -> NSTextView? {
        func find(_ view: NSView) -> NSTextView? {
            if let textView = view as? NSTextView, textView.isEditable, !textView.isFieldEditor { return textView }
            for subview in view.subviews { if let found = find(subview) { return found } }
            return nil
        }
        return NSApp.windows.lazy.filter(\.isVisible).compactMap { $0.contentView.flatMap(find) }.first
    }

    /// 下一个开始追踪的菜单（右键菜单、「⋯」）：项目写到 path（子菜单展开成「父 ▸ 子」），然后关掉，不留在用户画面上
    private static var menuObserver: NSObjectProtocol?
    private static var eventMonitor: Any?
    private static var eventLogPath: String?
    private static let eventLogStart = ProcessInfo.processInfo.systemUptime

    /// eventlog 开着时写一行（拖动开始了没这类，事件以外的东西也写进同一份）
    static func note(_ text: String) {
        guard let path = eventLogPath else { return }
        let line = String(format: "%.3f ", ProcessInfo.processInfo.systemUptime - eventLogStart) + text + "\n"
        if let handle = FileHandle(forWritingAtPath: path) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
    }
    /// keep：菜单留着几秒再关（给外面截屏）
    /// 接下来打开的菜单（右键、「⋯」）直接选标题是 title 的那一项（子菜单用「移到文件夹 ▸ 客户」），等于用户点了它
    private static func pickNextMenu(_ title: String) {
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu, menu.supermenu == nil, menu != NSApp.mainMenu else { return }
            if let observer = menuObserver { NotificationCenter.default.removeObserver(observer); menuObserver = nil }
            nonisolated(unsafe) let tracked = menu
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    tracked.update()
                    var current: NSMenu? = tracked
                    let path = title.components(separatedBy: " ▸ ")
                    for (i, part) in path.enumerated() {
                        guard let m = current, let index = m.items.firstIndex(where: { $0.title == part }) else { break }
                        if i == path.count - 1 {
                            tracked.cancelTracking()
                            m.performActionForItem(at: index)
                        } else {
                            m.items[index].submenu?.update()
                            current = m.items[index].submenu
                        }
                    }
                    tracked.cancelTracking()
                }
            }
        }
    }

    private static func captureNextMenu(to path: String, keep: Double = 0) {
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu, menu.supermenu == nil, menu != NSApp.mainMenu else { return }
            if let observer = menuObserver { NotificationCenter.default.removeObserver(observer); menuObserver = nil }
            func titles(_ m: NSMenu, _ prefix: String) -> [String] {
                m.items.flatMap { item -> [String] in
                    let hidden = item.isHidden ? "（隐藏）" : ""
                    if item.isSeparatorItem { return [prefix + "——" + hidden] }
                    let header = item.isSectionHeader ? "【段落】" : ""
                    let line = prefix + header + item.title + (item.isEnabled ? "" : "（禁用）") + (item.state == .on ? "（✓）" : "") + hidden
                    return [line] + (item.submenu.map { titles($0, prefix + item.title + " ▸ ") } ?? [])
                }
            }
            // SwiftUI 的菜单内容在开始追踪时才补齐，等一下再读（菜单追踪时主线程在 event tracking 模式，要排在 common）
            nonisolated(unsafe) let tracked = menu
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    tracked.update()
                    write(["items": titles(tracked, "")], to: path)
                    if keep > 0 {
                        let timer = Timer(timeInterval: keep, repeats: false) { _ in MainActor.assumeIsolated { tracked.cancelTracking() } }
                        RunLoop.main.add(timer, forMode: .common)
                    } else {
                        tracked.cancelTracking()
                    }
                }
            }
        }
    }

    /// 无限大、NaN 写成 -1（JSONSerialization 遇到会丢 Objective-C 例外，整个 app 当掉）
    private static func finite(_ x: CGFloat) -> CGFloat { x.isFinite ? x : -1 }

    /// state 的 recorder.liveQuestions（design §129.3）：题数、状态（none／answering／answered）、最后一题
    private static func liveQuestionsInfo(_ model: AppModel) -> [String: Any] {
        let list = model.liveQuestions
        let answering = if case .live = model.asking { true } else { false }
        var info: [String: Any] = ["count": list.count, "status": answering ? "answering" : list.isEmpty ? "none" : "answered"]
        if let last = list.last {
            let answer = last.decoded
            info["last"] = ["question": last.question, "found": answer?.found ?? false, "answer": answer?.answer ?? "",
                            "citations": answer?.citations.map(\.time) ?? []] as [String: Any]
        }
        return info
    }

    /// sharedfolder state：文件夹（共用的状态、同事放的场数）、上一次 GET shared、开着的窗口和说明、通知
    /// folderstate（R153、design §128.5）：每个文件夹的 id、名称、上层、完整路径、层、子树高度、场数（直接放的、含子文件夹的）、
    /// 展开了没、「⋯」菜单的项目；侧栏「文件夹」那一段看得到的行（全角空白缩进）、选到的会议的菜单、依文件夹分组的组、
    /// 只看文件夹时列表的会议、开着的确认、说明
    private static func folderState(_ model: AppModel) -> [String: Any] {
        let tree = model.folderTree
        func total(_ id: Int64) -> Int {
            let scope = tree.subtree(id)
            return model.meetings.filter { $0.meeting.folderId.map(scope.contains) == true }.count
        }
        let lines = model.sidebarFolderLines.flatMap { line -> [String] in
            switch line {
            case .folder(let item):
                let expanded = model.isRowExpanded(item.key)
                return [MenuEntry.indented((expanded ? "▾ " : "▸ ") + item.name, item.depth)]
            case .peek(let folderId, let depth):
                let rows = model.peekRows(folderId: folderId), total = model.folderTotal(folderId)
                let showAll = total > min(rows.count, 5) ? [MenuEntry.indented("顯示全部 \(total) 場", depth + 1)] : []   // l10n-skip
                if rows.isEmpty { return tree.hasChildren(folderId) ? showAll : [MenuEntry.indented("（沒有會議）", depth + 1)] }   // l10n-skip
                return rows.prefix(5).map { MenuEntry.indented("· " + $0.meeting.displayTitle, depth + 1) } + showAll
            }
        }
        return [
            "folders": tree.sortedByPath().compactMap { id -> [String: Any]? in
                guard let f = tree.folder(id) else { return nil }
                return ["id": id, "name": f.name, "parent": tree.parent(id) ?? NSNull(), "path": tree.pathText(id), "depth": tree.depth(id),
                        "height": tree.height(id), "shared": f.shared, "cloudId": f.cloudId ?? "",
                        "count": model.meetings.filter { $0.meeting.folderId == id }.count, "total": total(id),
                        "expanded": model.isRowExpanded(AppModel.folderKey(id)), "canAddSubfolder": model.canAddSubfolder(id),
                        "canShare": model.canShareFolder(id), "menu": MenuEntry.debugTitles(model.folderMenu(id))]
            },
            "sidebar": lines,
            "sidebarOrder": model.sidebarFolderItems.map(\.key),
            "selection": model.selection ?? NSNull(),
            "meetingMenu": model.selection.map { MenuEntry.debugTitles(model.meetingMenu([$0])) } ?? [],
            "grouping": model.effectiveGrouping.rawValue,
            "groups": model.meetingGroups.map { ["id": $0.id, "title": $0.title, "rows": $0.rows.map(\.id)] as [String: Any] },
            "folderFilter": model.folderFilter ?? NSNull(),
            "folderFilterPath": model.folderPathText(model.folderFilter),
            "filtered": model.filteredMeetings.map(\.id),
            "meetings": model.meetings.map { ["id": $0.id, "title": $0.meeting.displayTitle, "folderId": $0.meeting.folderId ?? NSNull(),
                                              "folderPath": model.folderPathText($0.meeting.folderId)] as [String: Any] },
            "rename": model.renameTarget.map { "\($0)" } ?? "",
            "confirmation": model.activeConfirmation.map { ["title": $0.title, "message": $0.message] } ?? [:],
            "noticeMessage": model.noticeMessage ?? "",
            "errorMessage": model.errorMessage ?? "",
        ]
    }

    private static func sharedFolderState(_ model: AppModel) -> [String: Any] {
        let cloud = CloudRecords.server
        return [
            "canShare": model.canShareFolders,
            "cloudEnabled": cloud.enabled,
            "folders": model.folderList.map { f -> [String: Any] in
                ["id": f.id ?? -1, "name": f.name, "cloudId": f.cloudId ?? "", "shared": f.shared, "sharedOthers": f.sharedOthers,
                 "meetings": model.meetings.filter { $0.meeting.folderId == f.id }.map(\.meeting.displayTitle),
                 "web": model.sharedFolderWebURL(f.id)?.absoluteString ?? ""]
            },
            "remote": cloud.sharedFolders.values.map { r -> [String: Any] in
                ["id": r.id, "name": r.name, "owner": r.isOwner, "ownerEmail": r.owner.email, "members": r.members.map(\.email),
                 "mine": r.mine, "others": r.others, "webUrl": r.webPath]
            },
            "sharing": model.sharingFolder.map { model.folderName($0.id) } ?? "",
            "movePrompt": model.sharedMovePrompt.map { ["ids": $0.ids, "folder": model.folderName($0.folderId)] } ?? [:],
            "cloudEnablePrompt": model.cloudEnablePrompt != nil,
            "confirmation": model.activeConfirmation.map { ["title": $0.title, "message": $0.message] } ?? [:],
            "phase": "\(cloud.phase)",
            "status": "\(EnterpriseServer.shared.status)",
            "notifications": model.notifier.recent,
            "notificationSounds": model.notifier.sounds,
            "noticeMessage": model.noticeMessage ?? "",
            "errorMessage": model.errorMessage ?? "",
        ]
    }

    private static func write(_ object: [String: Any], to path: String) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    /// correct-eval <transcribe-eval 的输出.json> <设置.json> <输出.json>：用目前的整理工具跑逐字稿校正，
    /// 输出「全部接受」之后的逐字稿和所有建议（design §17.4），格式跟 transcribe-eval 一样，可以直接评分。
    /// 设置：{"language": "zh", "glossary": [...], "title": "…", "participants": [...]}
    private static func correctEval(input: String, options: String, output: String) {
        Task { @MainActor in
            let started = Date()
            var result: [String: Any] = ["input": input]
            do {
                guard let source = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: input))) as? [String: Any],
                      var segments = source["segments"] as? [[String: Any]],
                      let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: options))) as? [String: Any]
                else { throw LLMError.badOutput("bad input") }
                let language = MeetingLanguage(rawValue: settings["language"] as? String ?? "zh") ?? .zh
                let speakerName = { (s: [String: Any]) -> String? in
                    (s["speaker"] as? Int).map { language.defaultSpeaker($0) }
                }
                let context = TranscriptCorrection.Context(
                    language: language,
                    title: settings["title"] as? String ?? "", participants: settings["participants"] as? [String] ?? [],
                    speakerNames: [], glossary: settings["glossary"] as? [String] ?? [],
                    segments: segments.map { ($0["text"] as? String ?? "", speakerName($0)) })
                let suggestions = try await TranscriptCorrection.suggest(context, provider: AppSettings.provider, model: AppSettings.model,
                                                                         onStart: { _ in }, onProgress: { _ in })
                for s in suggestions {
                    if let text = segments[s.segment]["text"] as? String, let fixed = TranscriptCorrection.apply(s, to: text) {
                        segments[s.segment]["text"] = fixed
                    }
                }
                result["segments"] = segments
                result["duration"] = source["duration"]
                result["options"] = source["options"]
                result["suggestions"] = suggestions.map { ["segment": $0.segment, "original": $0.original,
                                                           "suggestion": $0.suggestion, "reason": $0.reason] }
            } catch {
                result["error"] = error.localizedDescription
            }
            result["elapsed"] = Date().timeIntervalSince(started)
            write(result, to: output + ".tmp")
            try? FileManager.default.removeItem(atPath: output)
            try? FileManager.default.moveItem(atPath: output + ".tmp", toPath: output)
        }
    }

    /// segment-embed <录音> <时段.json：[[开始, 结束], …]> <输出.json>：每一段带着前后文（10 秒的窗、遮罩只标这一段）
    /// 用 FluidAudio 的 wespeaker_v2 算声纹，给短句的实验离线比对（design §6.3.2）。模型放在缓存文件夹，不放进拾音的模型文件夹
    private static func segmentEmbed(audio: String, spans: String, output: String, batched: Int? = nil) {
        Task { @MainActor in
            let started = Date()
            var result: [String: Any] = ["audio": audio]
            do {
                let samples = try await AudioDecoder.decode(URL(fileURLWithPath: audio))
                let list = (try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: spans))) as? [[Double]]) ?? []
                // batched：用 app 的做法（SpeakerRecheck，一次三句），跟 FluidAudio 的 extractor 比
                if let batched {
                    let model = try await SpeakerRecheck.prepare()
                    result["embeddings"] = try SpeakerRecheck.embed(list.map { ($0[0], $0[1]) }, samples: samples, model: model, perCall: batched)
                    result["elapsed"] = Date().timeIntervalSince(started)
                    write(result, to: output + ".tmp")
                    try? FileManager.default.removeItem(atPath: output)
                    try? FileManager.default.moveItem(atPath: output + ".tmp", toPath: output)
                    return
                }
                let dir = URL.cachesDirectory.appending(path: "ShiyinEval/wespeaker", directoryHint: .isDirectory)
                let models = try await DiarizerModels.downloadIfNeeded(to: dir)
                let extractor = EmbeddingExtractor(embeddingModel: models.embeddingModel)
                let shape = models.segmentationModel.modelDescription.outputDescriptionsByName["segments"]?.multiArrayConstraint?.shape
                let frames = shape.map { $0[1].intValue } ?? 589
                let window = 160_000, rate = AudioDecoder.sampleRate
                var embeddings: [Any] = []
                for span in list where span.count == 2 {
                    let center = (span[0] + span[1]) / 2
                    let start = max(0, min(Int((center - 5) * rate), samples.count - window))
                    var clip = Array(samples[start..<min(samples.count, start + window)])
                    if clip.count < window { clip += [Float](repeating: 0, count: window - clip.count) }
                    let from = Double(start) / rate
                    let mask = (0..<frames).map { i -> Float in
                        let t = from + (Double(i) + 0.5) * 10 / Double(frames)
                        return t >= span[0] && t <= span[1] ? 1 : 0
                    }
                    guard mask.reduce(0, +) >= 1 else { embeddings.append(NSNull()); continue }
                    embeddings.append(try extractor.getEmbeddings(audio: clip, masks: [mask], minActivityThreshold: 0).first ?? [])
                }
                result["embeddings"] = embeddings
            } catch {
                result["error"] = "\(error)"
            }
            result["elapsed"] = Date().timeIntervalSince(started)
            write(result, to: output + ".tmp")
            try? FileManager.default.removeItem(atPath: output)
            try? FileManager.default.moveItem(atPath: output + ".tmp", toPath: output)
        }
    }

    /// transcribe-eval <录音> <设置.json> <输出.json>：用跟 app 一样的转录流程跑一次，不创建会议、不写数据库（design §17.1）。
    /// 输出写完才出现（先写暂存档再改名），评估脚本等这个文件出现就能读
    private static func transcribeEval(audio: String, options: String, output: String) {
        Task { @MainActor in
            let started = Date()
            var result: [String: Any] = ["audio": audio]
            let meter = MemoryMeter()
            do {
                let options = try JSONDecoder().decode(TranscriptionOptions.self, from: Data(contentsOf: URL(fileURLWithPath: options)))
                result["options"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(options))
                result["whisperDefaults"] = WhisperEngine.defaultParameters()   // whisper.cpp 的默认值（实验时对照用，design §17.1）
                var pipeline = TranscriptionPipeline(options: options)
                pipeline.stage = { meter.set(stage: $0) }
                if let run = try await pipeline.run(URL(fileURLWithPath: audio)) {
                    result["duration"] = run.duration
                    result["seams"] = run.seams
                    result["segments"] = run.segments.enumerated().map { i, segment -> [String: Any] in
                        ["start": segment.start, "end": segment.end, "text": segment.text,
                         "speaker": run.speakers[i] ?? NSNull(), "channel": run.channels[i] ?? NSNull(),
                         "lowConfidence": segment.lowConfidence]
                    }
                }
            } catch {
                result["error"] = error.localizedDescription
            }
            result["elapsed"] = Date().timeIntervalSince(started)
            result["memory"] = meter.stop()
            write(result, to: output + ".tmp")
            try? FileManager.default.removeItem(atPath: output)
            try? FileManager.default.moveItem(atPath: output + ".tmp", toPath: output)
        }
    }

    /// echo-eval <双声道录音> <输出.wav> <报告.json>：只跑回音消除（design §97.5）。没有回音时不写输出的音档；
    /// 报告写完才出现（先写暂存档再改名）
    private static func echoEval(audio: String, output: String, report: String) {
        Task { @MainActor in
            var result: [String: Any] = ["audio": audio]
            do {
                try? FileManager.default.removeItem(atPath: output)
                let value = try await EchoCanceller.process(URL(fileURLWithPath: audio), to: URL(fileURLWithPath: output))
                result["report"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
                result["echoFound"] = value.echoFound
            } catch {
                result["error"] = error.localizedDescription
            }
            write(result, to: report + ".tmp")
            try? FileManager.default.removeItem(atPath: report)
            try? FileManager.default.moveItem(atPath: report + ".tmp", toPath: report)
        }
    }

    private static func qwenChunks(audio: String, output: String, maxSeconds: Double, anyChange: Bool, splitMixed: Bool) {
        Task { @MainActor in
            var result: [String: Any] = ["audio": audio, "maxSeconds": maxSeconds]
            do {
                let samples = try await AudioDecoder.decode(URL(fileURLWithPath: audio))
                let diarization = try await Diarizer.diarize(samples: samples, minSpeakers: nil) { _ in }
                let chunks = QwenEngine.chunks(samples, turns: diarization.turns, maxSeconds: maxSeconds, anyChange: anyChange, splitMixed: splitMixed)
                let rate = AudioDecoder.sampleRate
                result["turns"] = diarization.turns.map { ["speaker": $0.speaker, "start": $0.start, "end": $0.end] }
                result["chunks"] = chunks.map { ["start": Double($0.range.lowerBound) / rate, "end": Double($0.range.upperBound) / rate] }
                result["median"] = samples.withUnsafeBufferPointer { QwenEngine.medianFrameEnergy($0) }
            } catch {
                result["error"] = error.localizedDescription
            }
            write(result, to: output)
        }
    }

    /// detect-eval <音档> <开始秒数> <输出.json>：从开始秒数起，跟录音时一样收集 10 秒有声音的片段做语言检测（design §18.8）
    private static func detectEval(audio: String, start: Double, output: String) {
        Task { @MainActor in
            var result: [String: Any] = ["audio": audio, "start": start]
            do {
                let samples = try await AudioDecoder.decode(URL(fileURLWithPath: audio))
                let from = min(samples.count, Int(start * AudioDecoder.sampleRate))
                let box = DetectBox()
                let collector = LanguageDetector.Collector { box.samples = $0 }
                var position = from
                while box.samples == nil && position < samples.count {
                    let end = min(samples.count, position + 1600)
                    collector.feed(Array(samples[position..<end]))
                    position = end
                }
                guard let voiced = box.samples else { throw WhisperError.empty }
                result["used"] = Double(position - from) / AudioDecoder.sampleRate
                let path = ModelStore.path(.languageDetection).path
                let probabilities = try await Task.detached { try LanguageDetector.detect(voiced, modelPath: path) }.value
                result["probabilities"] = Dictionary(uniqueKeysWithValues: probabilities.map { ($0.key.rawValue, $0.value) })
                result["detected"] = probabilities.max { $0.value < $1.value }?.key.rawValue ?? ""
            } catch {
                result["error"] = error.localizedDescription
            }
            write(result, to: output)
        }
    }

    private final class DetectBox: @unchecked Sendable { var samples: [Float]? }

    /// 屏幕锁定时没办法截窗口，改用 ImageRenderer 把画面画成图片（AppKit 组件会变成黄色占位框）
    private static func snapshot(to path: String, scheme: String, target: String) {
        let model = AppModel.shared
        let content: AnyView
        switch target {
        case "guide":
            content = AnyView(GuideView().frame(width: 680))
        case "menubar":
            content = AnyView(MenuBarContent().frame(width: 290))
        case "setup":
            content = AnyView(OnboardingView())
        case "import":
            content = AnyView(ImportSheet(urls: [URL(fileURLWithPath: "/tmp/周会 0827.m4a")]))
        case "onboarding":
            content = AnyView(OnboardingView())
        case "export":
            content = AnyView(ExportSheet())
        case "glossary":
            content = AnyView(GlossaryPage().frame(width: 760, height: 620))
        case "recording":
            guard let detail = model.detail else { return }
            content = AnyView(RecordingPanel(detail: detail).frame(width: 900, height: 520))
        case "recording-lines":
            guard model.recorder.simulatedTranscriptState != nil else { return }
            content = AnyView(VStack(alignment: .leading, spacing: 8) {
                ForEach(model.recorder.liveLines) { line in LiveTranscriptLineView(line: line, starred: false) }
            }.contentFont().padding(20).frame(width: 600, alignment: .leading))
        case "coach":
            guard let detail = model.detail else { return }
            content = AnyView(MeetingAssistancePanel(meeting: detail.meeting, recording: false).padding(20).frame(width: 620))
        case "prepared":
            guard let detail = model.detail else { return }
            content = AnyView(PreparedMeetingView(meeting: detail.meeting).frame(width: 900))
        case "replace":
            content = AnyView(ReplaceSheet(initialFind: "Lumeo"))
        case "folders":
            // 侧栏的文件夹区块（List 画不出来，用同样的列重组；子文件夹、展开的会议用侧栏同一份 SidebarFolderRows，R153）
            content = AnyView(VStack(alignment: .leading, spacing: 8) {
                Text("文件夹").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                FolderRow(name: "所有会议", count: model.meetings.count, symbol: "tray.full", selected: model.folderFilter == nil) {}
                SidebarFolderRows()
                Text(model.folderFilter.map { model.folderPathText($0) } ?? "所有会议").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
                ForEach(model.filteredMeetings) { row in MeetingRowView(row: row, status: model.status(row)) }
            }
            .padding(14).frame(width: 280))
        case "sidebar":
            content = AnyView(VStack(alignment: .leading, spacing: 0) {
                ForEach(model.filteredMeetings) { row in
                    MeetingRowView(row: row, status: model.status(row)).padding(.horizontal, 12)
                    Divider()
                }
            }.frame(width: 260))
        case let t where t.hasPrefix("speaker-"):
            // speaker-2：逐字稿只看说话者 2
            guard let detail = model.detail else { return }
            content = AnyView(SnapshotView(detail: detail, tab: .transcript, speakerFilter: Int(t.dropFirst(8))).frame(width: 900))
        default:
            guard let detail = model.detail else { return }
            content = AnyView(SnapshotView(detail: detail, tab: model.tab).frame(width: 900))
        }
        let view = content
            .environment(model)
            .environment(\.snapshotMode, true)
            .environment(\.colorScheme, scheme == "dark" ? .dark : .light)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: scheme == "dark" ? NSColor(white: 0.13, alpha: 1) : .white))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }
}

/// preview detail：跟主窗口一样的会议页，跟着 selection 换
private struct DetailPreview: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let detail = model.detail { MeetingDetailView(detail: detail) } else { Text("没有选中会议") }  // l10n-skip
    }
}

/// 截屏用：标题、状态栏、标签页内容、播放列（不含 NavigationSplitView 与工具列）
private struct SnapshotView: View {
    let detail: MeetingDetail
    let tab: DetailTab
    var speakerFilter: Int? = nil

    var body: some View {
        VStack(spacing: 0) {
            MeetingTop(detail: detail)
            Divider()
            Group {
                switch tab {
                case .summary: NotesPage(detail: detail)
                case .transcript: TranscriptTab(detail: detail, speakerFilter: speakerFilter)
                case .ask: AskTab(detail: detail)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            PlayerBar(detail: detail)
        }
        .tint(.celadon)
    }
}
#endif
