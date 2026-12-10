import SwiftUI

/// 分享窗口（R125.2～R125.4、R125.11、design §99.4；弹窗的样子照 §80）：
/// 没有服务器的分享时是「用 email 寄出」；还没分享时是名单、链接、期限、要带的内容；分享了之后是名单的状态、链接、期限、更新、停止。
/// 有服务器时左下的「用 email 寄出…」换到 email 那一页
struct ShareSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let meetingId: Int64

    init(meetingId: Int64, startWithEmail: Bool = false) {
        self.meetingId = meetingId
        _emailPage = State(initialValue: startWithEmail)
    }

    @State private var emails: [String] = []
    @State private var draft = ""
    @State private var suggestions: [EnterpriseShares.Person] = []
    @State private var withLink = false
    @State private var access = "company"
    /// 密码链接的密码（R137.1）：只在这个窗口，不存
    @State private var password = ""
    /// 已分享的链接要换成密码链接、改密码时打开密码字段
    @State private var editingPassword = false
    @State private var viewOnly = false
    @State private var days: Int? = 30
    @State private var contents = EnterpriseShares.Contents()
    @State private var confirmNotice = false
    @State private var confirmStop = false
    @State private var loaded = false
    @State private var emailPage: Bool
    @State private var emailItems = EmailAttachment.saved
    /// 正在做附件（关掉窗口时一起取消）
    @State private var emailing = false
    /// 打开时算一次：有没有会议记录、.shiyin 那一项的字（录音的大小）
    @State private var hasNotes = true
    @State private var packageLabel = String(localized: "整场会议（.shiyin，对方有拾音才能导入）")

    private var meeting: Meeting? { model.detail?.meeting.id == meetingId ? model.detail?.meeting : (try? model.db.meeting(meetingId)) }
    private var detail: EnterpriseShares.Detail? { model.shareDetails[meetingId] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(title: String(localized: "分享「\(meeting?.displayTitle ?? "")」"), subtitle: subtitle)
            if showsEmail {
                emailView
            } else if let detail {
                sharedView(detail)
            } else if loaded {
                newShareView
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            if model.shareBusy, let progress = model.shareProgress {
                HStack(spacing: 10) {
                    ProgressView(value: progress).frame(maxWidth: .infinity)
                    Text("\(Int(progress * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Button("取消") { model.shareTask?.cancel() }.buttonStyle(.link)
                }
            }
            footer
        }
        .sheetChrome()
        .frame(width: 520)
        .onDisappear { if emailing { model.shareTask?.cancel() } }
        .task {
            hasNotes = meeting?.notes?.isEmpty == false
            packageLabel = Self.packageLabel(meeting)
            if let max = model.sharing?.maxDays { days = min(30, max) }
            if let first = model.sharing?.allowedAccess.first { access = first }
            await model.loadShareDetail(meetingId)
            loaded = true
        }
        .confirmationDialog(EnterpriseServer.named(String(localized: "通过公司的服务器分享？"), cloud: String(localized: "通过拾音云端分享？")), isPresented: $confirmNotice) {
            Button("分享") {
                UserDefaults.standard.set(true, forKey: AppSettings.shareNoticeShown)
                share()
            }
        } message: {
            Text(EnterpriseServer.named(String(localized: "这场会议会存在 \(EnterpriseServer.shared.host)（公司的服务器），直到你停止分享或到期。收到的人导入后是他自己的一份，停止分享不会删掉别人已经导入的。"),
                                        cloud: String(localized: "这场会议会存在拾音云端，直到你停止分享或到期。收到的人导入后是他自己的一份，停止分享不会删掉别人已经导入的。")))
        }
        .confirmationDialog(String(localized: "停止分享这场会议？"), isPresented: $confirmStop) {
            Button("停止分享", role: .destructive) { Task { await model.stopSharing(meetingId) } }
        } message: {
            Text(EnterpriseServer.named(String(localized: "公司的服务器会删掉这场，名单上的人和链接都打不开；别人已经导入的那份不受影响。"),
                                        cloud: String(localized: "拾音云端会删掉这场，名单上的人和链接都打不开；别人已经导入的那份不受影响。")))
        }
    }

    private var subtitle: String {
        guard model.sharing != nil else {
            return CloudService.isAvailable && EnterpriseServer.shared.kind == .none ? String(localized: "登录拾音云端或公司的服务器后，也可以直接传给同事或建立链接。")
                : String(localized: "登录企业服务器、公司有开分享时，也可以直接传给同事或建立链接。")
        }
        return EnterpriseServer.named(String(localized: "通过 \(EnterpriseServer.shared.host)（公司的服务器）分享，收到的人导入成自己的一份。"),
                                      cloud: String(localized: "通过拾音云端分享，收到的人导入成自己的一份。"))
    }

    // MARK: 用 email 寄出（R125.11）

    private var showsEmail: Bool { model.sharing == nil || emailPage }
    private func available(_ item: EmailAttachment) -> Bool { !item.needsNotes || hasNotes }
    private var chosenAttachments: Set<EmailAttachment> { emailItems.filter(available) }

    @ViewBuilder private var emailView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("用 email 寄出").font(.callout).foregroundStyle(.secondary)
            Text(EnterpriseServer.named(String(localized: "拾音做好附件、打开你的邮件 app 的新邮件，收件人自己填、自己按寄出；不经过公司的服务器。"),
                                        cloud: String(localized: "拾音做好附件、打开你的邮件 app 的新邮件，收件人自己填、自己按寄出；不经过拾音云端。")))
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            ForEach(EmailAttachment.allCases) { item in
                Toggle(item == .pdf ? String(localized: "会议记录（PDF）") : item == .docx ? String(localized: "会议记录（Word）") : packageLabel, isOn: Binding(
                    get: { emailItems.contains(item) && available(item) },
                    set: { on in
                        if on { emailItems.insert(item) } else { emailItems.remove(item) }
                        EmailAttachment.saved = emailItems
                    }))
                    .toggleStyle(.checkbox).disabled(!available(item))
            }
            if !hasNotes { Text("这场还没有会议记录").font(.caption).foregroundStyle(.secondary) }
        }
        Button("存成文件或用其他方式分享…") {
            dismiss()
            model.exportInitialItem = .package
            model.openExportSheet()
        }
        .buttonStyle(.link)
    }

    private static func packageLabel(_ meeting: Meeting?) -> String {
        guard let meeting, meeting.hasAudio,
              let size = (try? FileManager.default.attributesOfItem(atPath: meeting.audioURL.path))?[.size] as? NSNumber
        else { return String(localized: "整场会议（.shiyin，对方有拾音才能导入）") }
        return String(localized: "整场会议（.shiyin，约 \(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))，对方有拾音才能导入）")
    }

    private func writeEmail() {
        let items = chosenAttachments
        emailing = true
        model.shareTask = Task {
            let opened = await model.emailShare(meetingId, items: items)
            emailing = false
            if opened { dismiss() }
        }
    }

    // MARK: 还没分享

    @ViewBuilder private var newShareView: some View {
        recipientsInput
        // 服务器没有允许任何链接权限时不能建链接（R137.3）
        if canLink {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("同时建立链接", isOn: $withLink).toggleStyle(.checkbox)
            if withLink {
                accessPicker($access)
                if access == "password" { SharePasswordField(password: $password) }
            }
        }
        }
        expiryPicker($days)
        VStack(alignment: .leading, spacing: 6) {
            Text("要带的内容").font(.callout).foregroundStyle(.secondary)
            Text("会议信息、逐字稿、说话者名字、会议记录、重点标记一定会带。").font(.caption).foregroundStyle(.tertiary)
            Toggle(audioLabel, isOn: $contents.audio).toggleStyle(.checkbox).disabled(meeting?.hasAudio != true)
            // 录音只在云端（R152.3）：「录音」是灰的，写原因、可以先下载
            if let meeting, !meeting.hasAudio, let id = meeting.id, model.detail?.meeting.id == id, model.detail?.audioInCloud == true {
                HStack(spacing: 8) {
                    Text("这场的录音在云端，下载回来才能一起分享录音").font(.caption).foregroundStyle(.secondary)
                    Button("下载") { model.downloadCloudAudio([id]) }.controlSize(.small)
                }
            }
            Toggle("我的笔记", isOn: $contents.userNotes).toggleStyle(.checkbox)
            Toggle("参考文件和会议中的画面", isOn: $contents.documents).toggleStyle(.checkbox)
        }
        if model.sharing?.supportsViewOnly == true { viewOnlyToggle($viewOnly) }
    }

    /// 只能看，不能下载或导入（R137.2）
    private func viewOnlyToggle(_ value: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("只能看，不能下载或导入", isOn: value).toggleStyle(.checkbox)
            Text("网页上可以看记录、逐字稿、听录音，但不能下载 .shiyin 或导入拾音。").font(.caption).foregroundStyle(.tertiary)
        }
    }

    private var canLink: Bool { !(model.sharing?.allowedAccess.isEmpty ?? true) }

    /// 这次要不要等密码：选了「知道链接和密码的人」而且密码还不够长
    private var passwordMissing: Bool { withLink && access == "password" && !EnterpriseShares.validPassword(password) }

    private var audioLabel: String {
        guard let meeting, meeting.hasAudio,
              let size = (try? FileManager.default.attributesOfItem(atPath: meeting.audioURL.path))?[.size] as? NSNumber else { return String(localized: "录音") }
        return String(localized: "录音（\(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))）")
    }

    /// 邮箱：打字时从员工名单补完，Return 或逗号变成一颗，可以删
    @ViewBuilder private var recipientsInput: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("传给同事").font(.callout).foregroundStyle(.secondary)
            if !emails.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(emails, id: \.self) { email in
                        HStack(spacing: 4) {
                            Text(email).font(.callout)
                            Button { emails.removeAll { $0 == email } } label: { Image(systemName: "xmark").font(.caption2) }
                                .buttonStyle(.plain).help("移除 \(email)")
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
            }
            SheetTextField(placeholder: String(localized: "同事的邮箱"), text: $draft, focusOnAppear: detail == nil) { addDraft() }
                .onChange(of: draft) { _, text in
                    if text.contains(",") || text.contains("，") { addDraft() } else { lookup(text) }   // l10n-skip
                }
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(suggestions) { person in
                        Button { add(person.email) } label: {
                            HStack {
                                Text(person.display)
                                if person.name?.isEmpty == false { Text(person.email).foregroundStyle(.secondary) }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).font(.callout)
                    }
                }
                .padding(8)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func addDraft() {
        for part in draft.split(whereSeparator: { ",，;；\n ".contains($0) }) { add(String(part)) }   // l10n-skip
        draft = ""
        suggestions = []
    }

    private func add(_ email: String) {
        let trimmed = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.contains("@"), !emails.contains(trimmed) else { return }
        emails.append(trimmed)
        draft = ""
        suggestions = []
    }

    private func lookup(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard query.count >= 1 else { suggestions = []; return }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard draft.trimmingCharacters(in: .whitespaces) == query else { return }
            suggestions = ((try? await EnterpriseShares.people(query)) ?? []).filter { !emails.contains($0.email.lowercased()) }
        }
    }

    /// 谁打得开（R137.3）：照服务器允许的
    private func accessPicker(_ value: Binding<String>) -> some View {
        let allowed = model.sharing?.allowedAccess ?? ["company"]
        return Picker("谁打得开", selection: value) {
            ForEach(allowed.contains(value.wrappedValue) ? allowed : allowed + [value.wrappedValue], id: \.self) { access in
                Text(EnterpriseShares.accessLabel(access)).tag(access)
            }
        }
        .pickerStyle(.menu).fixedSize()
    }

    private func expiryPicker(_ value: Binding<Int?>) -> some View {
        let max = model.sharing?.maxDays
        return Picker("有效期限", selection: value) {
            ForEach([7, 30].filter { max == nil || $0 <= max! }, id: \.self) { Text("\($0) 天").tag(Optional($0)) }
            if let max, max != 7, max != 30 { Text("\(max) 天").tag(Optional(max)) }
            if max == nil { Text("不限").tag(Int?.none) }
        }
        .pickerStyle(.menu).fixedSize()
    }

    // MARK: 分享了之后

    @ViewBuilder private func sharedView(_ detail: EnterpriseShares.Detail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(detail.recipients.isEmpty ? String(localized: "还没有传给任何人") : String(localized: "已传给 \(detail.recipients.count) 人"))
                .font(.callout).foregroundStyle(.secondary)
            ForEach(detail.recipients) { r in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.name.flatMap { $0.isEmpty ? nil : $0 } ?? r.email)
                        if r.name?.isEmpty == false { Text(r.email).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(r.importedAt != nil ? String(localized: "已导入") : r.openedAt != nil ? String(localized: "已打开") : String(localized: "还没打开"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button { Task { await model.removeShareRecipient(meetingId, email: r.email) } } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).help("从名单移除 \(r.email)")
                }
            }
        }
        recipientsInput
        if !emails.isEmpty {
            Button("加入名单") {
                let added = emails
                emails = []
                Task {
                    let back = await model.addShareRecipients(meetingId, emails: added)
                    emails = back + emails.filter { !back.contains($0) }
                }
            }
        }
        Divider()
        if let link = detail.link {
            VStack(alignment: .leading, spacing: 6) {
                Text("链接").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Text(link.url).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("拷贝") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.url, forType: .string)
                        model.noticeMessage = String(localized: "已拷贝链接")
                    }
                }
                HStack {
                    accessPicker(Binding(get: { editingPassword && link.access != "password" ? "password" : link.access }, set: { value in
                        // 换成密码链接要先设密码（R137.1）：打开密码字段，按「保存」才送
                        if value == "password" && link.access != "password" { password = ""; editingPassword = true; return }
                        editingPassword = false
                        Task { await model.setShareLink(meetingId, access: value) }
                    }))
                    Spacer()
                    Button("停止链接") { Task { await model.setShareLink(meetingId, access: nil) } }.buttonStyle(.link)
                }
                if link.access == "password" && !editingPassword {
                    HStack(spacing: 8) {
                        Label("已设密码", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                        Button("改密码…") { password = ""; editingPassword = true }.buttonStyle(.link)
                    }
                }
                if editingPassword {
                    HStack(spacing: 8) {
                        SharePasswordField(password: $password)
                        Button("保存") {
                            let value = password
                            editingPassword = false
                            Task { await model.setShareLink(meetingId, access: "password", password: value) }
                        }
                        .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                        .disabled(!EnterpriseShares.validPassword(password))
                        Button("取消") { editingPassword = false }.buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    }
                    Text("密码不会存在这台 Mac，记得另外告诉收到的人；忘记了可以改一个新的。").font(.caption).foregroundStyle(.tertiary)
                }
            }
        } else if canLink {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    accessPicker($access)
                    Button("建立链接") { Task { await model.setShareLink(meetingId, access: access, password: access == "password" ? password : nil) } }
                        .disabled(access == "password" && !EnterpriseShares.validPassword(password))
                }
                if access == "password" { SharePasswordField(password: $password) }
            }
        }
        if model.sharing?.supportsViewOnly == true {
            viewOnlyToggle(Binding(get: { detail.viewOnly }, set: { on in Task { await model.setShareViewOnly(meetingId, on) } }))
        }
        HStack {
            Text(detail.expiresAt.map { String(localized: "到期：\(ShareDate.day($0))") } ?? String(localized: "不限期")).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Menu("改期限") {
                let max = model.sharing?.maxDays
                ForEach([7, 30].filter { max == nil || $0 <= max! }, id: \.self) { n in
                    Button("从今天起 \(n) 天") { Task { await model.setShareExpiry(meetingId, days: n) } }
                }
                if let max, max != 7, max != 30 { Button("从今天起 \(max) 天") { Task { await model.setShareExpiry(meetingId, days: max) } } }
                if max == nil { Button("不限期") { Task { await model.setShareExpiry(meetingId, days: nil) } } }
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }

    // MARK: 按钮

    @ViewBuilder private var footer: some View {
        if showsEmail { emailFooter } else { shareFooter }
    }

    private var emailFooter: some View {
        HStack(spacing: 10) {
            if model.sharing != nil {
                Button("返回") { emailPage = false }.buttonStyle(.link).disabled(model.shareBusy)
            }
            Spacer()
            Button("取消") {
                if emailing { model.shareTask?.cancel() }
                dismiss()
            }
            .buttonStyle(SheetPillButtonStyle(.secondary))
            .keyboardShortcut(.cancelAction)
            Button("写 email…") { writeEmail() }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(model.shareBusy || chosenAttachments.isEmpty)
        }
    }

    private var shareFooter: some View {
        HStack(spacing: 10) {
            Button("用 email 寄出…") { emailPage = true }
                .buttonStyle(.link)
            if detail != nil, model.sharing != nil {
                Button("停止分享…", role: .destructive) { confirmStop = true }
                    .buttonStyle(.plain).foregroundStyle(.red).disabled(model.shareBusy)
            }
            Spacer()
            if let detail, model.sharing != nil {
                Button("更新内容") { model.shareTask = Task { await model.updateShareContents(meetingId) } }
                    .buttonStyle(SheetPillButtonStyle(.secondary)).disabled(model.shareBusy || detail.uploading)
                    .help("改过会议之后重新上传（名单、链接不变），收到的人会看到「已更新」")
            }
            Button(detail == nil && model.sharing != nil ? String(localized: "取消") : String(localized: "完成")) { dismiss() }
                .buttonStyle(SheetPillButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)
            if detail == nil, model.sharing != nil {
                Button("分享") {
                    addDraft()
                    if UserDefaults.standard.bool(forKey: AppSettings.shareNoticeShown) { share() } else { confirmNotice = true }
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(model.shareBusy || !loaded || passwordMissing)
            }
        }
    }

    private func share() {
        let (list, link, secret) = (emails, withLink ? access : nil, password)
        emails = []
        model.shareTask = Task {
            let back = await model.shareMeeting(meetingId, emails: list, link: link, password: link == "password" ? secret : nil, days: days,
                                                contents: contents, viewOnly: viewOnly)
            emails = back + emails.filter { !back.contains($0) }
        }
    }
}

/// 链接的密码（R137.1）：眼睛图标切换显示、「产生」填一组 8 个字的随机密码并显示出来
struct SharePasswordField: View {
    @Binding var password: String
    @State private var visible = false

    var body: some View {
        HStack(spacing: 8) {
            SheetCompactField(placeholder: String(localized: "密码（4 个字以上）"), text: $password, secure: !visible)
                .frame(maxWidth: 240)
            Button { visible.toggle() } label: { Image(systemName: visible ? "eye.slash" : "eye") }
                .buttonStyle(.borderless)
                .help(visible ? String(localized: "隐藏密码") : String(localized: "显示密码"))
                .accessibilityLabel(visible ? String(localized: "隐藏密码") : String(localized: "显示密码"))
            Button("产生") {
                password = Self.generate()
                visible = true
            }
            .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
        }
    }

    /// 8 个字，不用容易看错的字（0／O、1／l）
    static func generate() -> String {
        let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in letters.randomElement(using: &generator)! })
    }
}

/// 侧栏「与我分享」的一列（R125.5）：标题、分享者、日期；没导入过或已更新的有圆点
struct SharedRow: View {
    let item: EnterpriseShares.SharedItem

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down").foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(1)
                Text("\(item.from.display) · \(item.meeting?.meetingDate ?? "")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if item.isNew { Circle().fill(Color.celadon).frame(width: 7, height: 7).help(item.importedVersion == nil ? "还没导入" : "已更新") }
        }
    }
}

/// 选到「与我分享」的一场时右边的预览（R125.5）：标题、分享者、日期、长度、大小、带了哪些内容、到期日；导入、从清单移除
struct SharedPreview: View {
    @Environment(AppModel.self) private var model
    let item: EnterpriseShares.SharedItem

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.title).contentTitleFont(26).textSelection(.enabled)
            Text("\(item.from.display)（\(item.from.email)）分享").foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                if let date = item.meeting?.meetingDate, !date.isEmpty { row(String(localized: "日期"), date) }
                if let seconds = item.meeting?.durationSeconds { row(String(localized: "长度"), TimeFormat.duration(seconds)) }
                row(String(localized: "大小"), ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                row(String(localized: "内容"), item.contents.displayText)
                row(String(localized: "到期"), item.expiresAt.map { ShareDate.day($0) } ?? String(localized: "不限期"))
                if item.importedVersion != nil {
                    row(String(localized: "状态"), item.isNew ? String(localized: "分享者更新过，可以再导入一次") : String(localized: "已导入"))
                }
            }
            .font(.callout)
            Text(item.viewOnly ? String(localized: "分享的人设置只能看，不能导入；可以在网页上看记录、逐字稿、听录音。")
                               : String(localized: "导入后是你自己的一份，可以编辑、刷新，跟分享者那份无关。")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if item.viewOnly {
                    // 只能看（R137.2）：打开网页版
                    Button("在网页上看") { model.openSharedOnWeb(item) }.buttonStyle(SheetPillButtonStyle(.primary))
                } else {
                    Button(item.importedVersion == nil ? String(localized: "导入") : String(localized: "再导入一次")) { Task { await model.importShared(item) } }
                        .buttonStyle(SheetPillButtonStyle(.primary)).disabled(model.shareBusy)
                }
                Button("从清单移除") { Task { await model.hideShared(item.id) } }
                    .buttonStyle(SheetPillButtonStyle(.secondary)).disabled(model.shareBusy)
                if model.shareBusy, let progress = model.shareProgress {
                    ProgressView(value: progress).frame(width: 160)
                }
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

extension EnterpriseShares.Contents {
    /// 「逐字稿、记录、录音、我的笔记、参考文件」：分享带了哪些内容（「与我分享」的预览、「从网址导入」）
    var displayText: String {
        var parts = [String(localized: "逐字稿、记录")]
        if audio { parts.append(String(localized: "录音")) }
        if userNotes { parts.append(String(localized: "我的笔记")) }
        if documents { parts.append(String(localized: "参考文件")) }
        return parts.joined(separator: MeetingLanguage.ui(zh: "、", en: ", "))
    }
}

/// 服务器给的时间（ISO 8601、UTC）换成这台电脑的日期
enum ShareDate {
    static func day(_ stamp: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp) else { return stamp }
        return DateText.string(date)
    }
}
