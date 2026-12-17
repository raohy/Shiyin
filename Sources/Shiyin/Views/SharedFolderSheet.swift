import SwiftUI

/// 共用文件夹的窗口（R151.1、R151.2、design §126.2；弹窗的样子照 §80）：
/// 一般的文件夹是「共用」（选同事、第一次的说明；云端记录没打开时先说明、接打开的流程）；
/// 我建立的看得到成员、加人、移除、在网页上看、「停止共用…」；我加入的看得到成员、「离开…」
struct SharedFolderSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let folderId: Int64

    @State private var emails: [String] = []
    /// 输入框里还没变成一颗的字：有字时 Return 是把它加进名单，不是按「共用」「加入」
    @State private var draft = ""
    @State private var busy = false
    @State private var problem: String?

    private var folder: Folder? { model.folderRecord(folderId) }
    private var name: String { folder?.name ?? "" }
    private var sharing: Int { folder?.shared ?? 0 }
    private var info: SharedFolders.Remote? { model.sharedFolderInfo(folderId) }
    private var cloudOn: Bool { CloudRecords.server.enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if sharing == 0 {
                SheetHeader(title: String(localized: "共用「\(name)」"), subtitle: cloudOn ? Self.explanation : Self.needsCloud)
                if cloudOn { newShare }
            } else {
                SheetHeader(title: String(localized: "「\(name)」的共用设置"), subtitle: settingsSubtitle, escCloses: true)
                members
                if sharing == 1 { adding }
                othersLine
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .sheetChrome(width: 460)
        .task { await refresh() }
        // 共用、停止、离开之后文件夹不见了（别台删了）：关掉
        .onChange(of: folder == nil) { _, gone in if gone { dismiss() } }
    }

    // MARK: 说明（R151.1、R151.6）

    static var explanation: String {
        String(localized: "这个文件夹的会议（含录音）会让选的同事看得到；他们也可以把自己的会议放进来。谁放的会议只有他自己能改、移出。")
    }

    static var difference: String {
        String(localized: "跟「分享」不同：分享是给一场、对方导入成自己的一份；共用文件夹是同一份，放的人改了大家看到新的。")
    }

    static var needsCloud: String {
        String(localized: "共用文件夹建在云端记录上：要先打开云端记录，文件夹里的会议才会存到 \(EnterpriseServer.shared.host)，让选的同事看得到。")
    }

    private var settingsSubtitle: String {
        if sharing == 1 { return String(localized: "你建立的共用文件夹。成员看得到放进来的会议（含录音），谁放的只有他自己能改、移出。") }
        let owner = info?.owner.display ?? ""
        return owner.isEmpty ? String(localized: "你加入的共用文件夹。你放进来的会议成员都看得到，只有你能改、移出。")
            : String(localized: "\(owner) 建立的共用文件夹。你放进来的会议成员都看得到，只有你能改、移出。")
    }

    // MARK: 还没共用

    @ViewBuilder private var newShare: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetFieldLabel(String(localized: "成员"))
            ColleagueEmailsField(emails: $emails, draft: $draft, exclude: [EnterpriseServer.shared.account?.email ?? ""], focusOnAppear: true) { share() }
        }
        Text(Self.difference).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 共用了

    @ViewBuilder private var members: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let info {
                SheetFieldLabel(String(localized: "成员（\(info.members.count + 1) 人）"))
                VStack(spacing: 0) {
                    memberRow(info.owner, note: String(localized: "建立的人"), removable: false)
                    ForEach(info.members, id: \.email) { person in
                        Divider().opacity(0.5)
                        memberRow(person, note: person.email.caseInsensitiveCompare(EnterpriseServer.shared.account?.email ?? "") == .orderedSame
                                  ? String(localized: "你") : nil, removable: sharing == 1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            } else {
                SheetFieldLabel(String(localized: "成员"))
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
    }

    private func memberRow(_ person: EnterpriseShares.Person, note: String?, removable: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(person.display).lineLimit(1)
                if person.name?.isEmpty == false { Text(person.email).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            if removable {
                Button { remove(person.email) } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .medium)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(String(localized: "移除 \(person.display)"))
                    .accessibilityLabel(Text("移除 \(person.display)"))
                    .disabled(busy)
            }
        }
        .padding(.vertical, 7)
    }

    @ViewBuilder private var adding: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetFieldLabel(String(localized: "加人"))
            HStack(alignment: .top, spacing: 8) {
                // 输入框空着、没有要加的人时 Return 是「完成」
                ColleagueEmailsField(emails: $emails, draft: $draft, exclude: [info?.owner.email ?? ""] + (info?.members.map(\.email) ?? [])) {
                    if emails.isEmpty { dismiss() } else { add() }
                }
                Button("加入") { add() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(draft.isEmpty && !emails.isEmpty ? .defaultAction : nil)
                    .disabled((emails.isEmpty && !draft.contains("@")) || busy)
            }
        }
    }

    /// 「你放了 3 場、同事放了 12 場・在網頁上看」
    @ViewBuilder private var othersLine: some View {
        if let info {
            HStack(spacing: 6) {
                Text("你放了 \(info.mine) 场、同事放了 \(info.others) 场").foregroundStyle(.secondary)
                if let web = model.sharedFolderWebURL(folderId) {
                    Text("・").foregroundStyle(.tertiary)  // l10n-skip
                    // 同侧栏那一行：灰字底线，不用强调色
                    Button { NSWorkspace.shared.open(web) } label: { Text("在网页上看").underline() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(web.absoluteString)
                }
            }
            .font(.callout)
        }
    }

    // MARK: 按钮

    @ViewBuilder private var footer: some View {
        HStack(spacing: 10) {
            if sharing == 1 {
                Button("停止共用…") {
                    dismiss()
                    model.confirmation = .stopSharingFolder(folderId)
                }
                .buttonStyle(.plain).foregroundStyle(.red)
            } else if sharing == 2 {
                Button("离开…") {
                    dismiss()
                    model.confirmation = .leaveFolder(folderId)
                }
                .buttonStyle(.plain).foregroundStyle(.red)
            }
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            if sharing == 0 {
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                if cloudOn {
                    Button("共用") { share() }
                        .buttonStyle(SheetPillButtonStyle(.primary))
                        .keyboardShortcut(draft.isEmpty ? .defaultAction : nil)
                        .disabled((emails.isEmpty && !draft.contains("@")) || busy)
                } else {
                    // R144.1 的打开流程，打开后回到这里
                    Button("打开云端记录…") {
                        dismiss()
                        model.cloudEnablePrompt = CloudEnablePrompt(reopenSharing: folderId)
                    }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                Button("完成") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(draft.isEmpty && emails.isEmpty ? .defaultAction : nil)
            }
        }
    }

    // MARK: 动作

    /// 打开时重拿一次成员、场数（别人刚加、刚放的）
    private func refresh() async {
        guard sharing != 0, let list = try? await SharedFolders.list() else { return }
        let cloud = CloudRecords.server
        for remote in list where remote.id == folder?.cloudId { cloud.sharedFolders[remote.id] = remote }
    }

    /// 输入框里打好、还没变成一颗的邮箱也算（直接按「共用」「加入」时）
    private func takeDraft() {
        let parts = draft.split(whereSeparator: { ",，;；\n ".contains($0) }).map(String.init)   // l10n-skip
        for email in parts.filter({ $0.contains("@") }).map({ $0.lowercased() }) where !emails.contains(email) { emails.append(email) }
        draft = parts.filter { !$0.contains("@") }.joined(separator: " ")
    }

    private func share() {
        takeDraft()
        guard !emails.isEmpty, !busy else { return }
        run {
            try await model.shareFolder(folderId, emails: emails)
            dismiss()
        }
    }

    private func add() {
        takeDraft()
        guard !emails.isEmpty, !busy else { return }
        run {
            try await model.addSharedFolderMembers(folderId, emails: emails)
            emails = []
        }
    }

    private func remove(_ email: String) {
        run { await model.removeSharedFolderMember(folderId, email: email) }
    }

    /// 送到服务器：不在员工名单的邮箱放回输入框让人改、说是哪几个（服务器整笔退回，其他人留成一颗，改好再按一次）；
    /// 其他错误写出服务器的消息（not_owner 这类不会退出登录）
    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await work()
            } catch let unknown as SharedFolders.UnknownMembers {
                let rejected = emails.filter { email in unknown.emails.contains { $0.caseInsensitiveCompare(email) == .orderedSame } }
                emails.removeAll { rejected.contains($0) }
                draft = (rejected + [draft]).filter { !$0.isEmpty }.joined(separator: " ")
                problem = unknown.message
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// 选同事：打字时从公司的员工名单补完（同分享，R125.2），Return 或逗号变成一颗，可以删
struct ColleagueEmailsField: View {
    @Binding var emails: [String]
    /// 输入框里的字（调用的人看有没有字，决定 Return 给谁）
    @Binding var draft: String
    /// 已经在名单上的（不再建议）
    var exclude: [String] = []
    var focusOnAppear = false
    var placeholder = String(localized: "同事的名字或邮箱")
    /// 输入框空着时按 Return：弹窗的主要按钮（输入框有焦点时 Return 先到输入框，同重命名的弹窗）
    var onSubmitEmpty: () -> Void = {}
    @State private var suggestions: [EnterpriseShares.Person] = []
    /// 从名单选的人的名字（颗粒上显示名字）
    @State private var names: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !emails.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(emails, id: \.self) { email in
                        HStack(spacing: 4) {
                            Text(names[email] ?? email).font(.callout)
                            Button { emails.removeAll { $0 == email } } label: { Image(systemName: "xmark").font(.caption2) }
                                .buttonStyle(.plain).help("移除 \(email)").accessibilityLabel(Text("移除 \(email)"))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .help(email)
                    }
                }
            }
            SheetTextField(placeholder: placeholder, text: $draft, focusOnAppear: focusOnAppear) {
                if draft.trimmingCharacters(in: .whitespaces).isEmpty { onSubmitEmpty() } else { addDraft() }
            }
            .onChange(of: draft) { _, text in
                if text.contains(",") || text.contains("，") { addDraft() } else { lookup(text) }   // l10n-skip
            }
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(suggestions) { person in
                        Button { add(person.email, name: person.name) } label: {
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
        // 只打了一个名字、员工名单里刚好一个人：用那个人
        let text = draft.trimmingCharacters(in: .whitespaces)
        if !text.contains("@"), suggestions.count == 1, let person = suggestions.first {
            add(person.email, name: person.name)
            return
        }
        // 不像邮箱的（打了名字、名单里没有或不只一个）留在输入框，从下面的名单选
        let parts = draft.split(whereSeparator: { ",，;；\n ".contains($0) }).map(String.init)   // l10n-skip
        for part in parts where part.contains("@") { add(part, name: nil) }
        draft = parts.filter { !$0.contains("@") }.joined(separator: " ")
        if draft.isEmpty { suggestions = [] }
    }

    private func add(_ email: String, name: String?) {
        let trimmed = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.contains("@"), !emails.contains(trimmed) else { return }
        emails.append(trimmed)
        if let name, !name.isEmpty { names[trimmed] = name }
        draft = ""
        suggestions = []
    }

    private func lookup(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard query.count >= 1 else { suggestions = []; return }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard draft.trimmingCharacters(in: .whitespaces) == query else { return }
            let skip = Set((emails + exclude).map { $0.lowercased() })
            suggestions = ((try? await EnterpriseShares.people(query)) ?? []).filter { !skip.contains($0.email.lowercased()) }
        }
    }
}

/// 移进共用文件夹、同事还看不到时（design §126.2）：云端记录没打开、这几场不同步。
/// 「打开云端记录…」「存到云端并移过去」是移过去再接着存；「照样移过去」只在这台（同事看不到）
struct SharedFolderMoveSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let prompt: SharedMovePrompt

    var body: some View {
        let cloudOn = CloudRecords.server.enabled
        let name = model.folderName(prompt.folderId)
        VStack(alignment: .leading, spacing: 22) {
            SheetHeader(title: String(localized: "移到共用文件夹「\(name)」？"), subtitle: message(cloudOn))
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("照样移过去") {
                    dismiss()
                    model.moveToFolder(prompt.ids, folderId: prompt.folderId, checkShared: false)
                }
                .buttonStyle(SheetPillButtonStyle(.secondary))
                Button(cloudOn ? String(localized: "存到云端并移过去") : String(localized: "打开云端记录…")) {
                    dismiss()
                    model.moveToSharedFolderWithCloud(prompt)
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .sheetChrome()
    }

    private func message(_ cloudOn: Bool) -> String {
        let only = prompt.ids.count > 1 ? String(localized: "只移过去的话，这几场只在这台电脑，同事看不到。") : String(localized: "只移过去的话，这场只在这台电脑，同事看不到。")
        // 两句各自翻译再接：英文中间要空一格（CloudRecordsText.sentences）
        guard cloudOn else { return CloudRecordsText.sentences(String(localized: "要打开云端记录（这场也要同步）同事才看得到。"), only) }
        return CloudRecordsText.sentences(prompt.ids.count > 1 ? String(localized: "有几场不同步，要存到云端同事才看得到。")
                                                               : String(localized: "这场不同步，要存到云端同事才看得到。"), only)
    }
}

/// 共用資料夾的會議列表最上面一行（R151.3）：「還有 N 場是同事放的・在網頁上看」
struct SharedOthersLine: View {
    @Environment(AppModel.self) private var model
    let folderId: Int64

    var body: some View {
        if let folder = model.folderRecord(folderId), folder.shared != 0, folder.sharedOthers > 0 {
            HStack(spacing: 4) {
                Text("还有 \(folder.sharedOthers) 场是同事放的").foregroundStyle(.secondary)
                if let web = model.sharedFolderWebURL(folderId) {
                    Text("・").foregroundStyle(.tertiary)  // l10n-skip
                    Text("在网页上看").foregroundStyle(.secondary).underline()
                        .contentShape(Rectangle())
                        .sidebarClick { NSWorkspace.shared.open(web) }
                        .help(web.absoluteString)
                        .accessibilityAddTraits(.isLink)
                        .accessibilityAction { NSWorkspace.shared.open(web) }
                }
            }
            .font(.callout)
            .lineLimit(1)
        }
    }
}

/// 主窗口的共用文件夹弹窗（R151、design §126.2）：共用的窗口、移进共用文件夹的说明、打开云端记录（接着回到共用、存这几场）
struct SharedFolderSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { model.sharingFolder }, set: { model.sharingFolder = $0 })) { SharedFolderSheet(folderId: $0.id) }
            .sheet(item: Binding(get: { model.sharedMovePrompt }, set: { model.sharedMovePrompt = $0 })) { SharedFolderMoveSheet(prompt: $0) }
            .sheet(item: Binding(get: { model.cloudEnablePrompt }, set: { model.cloudEnablePrompt = $0 })) { prompt in
                CloudEnableSheet(cloud: .server, onEnabled: {
                    // 这个弹窗关掉之后才能开下一个
                    Task {
                        try? await Task.sleep(for: .milliseconds(350))
                        model.cloudEnabled(after: prompt)
                    }
                })
            }
    }
}
