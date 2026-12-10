import SwiftUI

/// 云端记录的画面（R144、design §117.5）：账号页的一段、第一次打开的说明、侧栏的同步状态、会议页的云朵

/// 设置 → 账号：「云端记录」一段（账号可以用云端记录时才有）
struct CloudRecordsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var enabling = false
    @State private var confirm: ConfirmRequest?

    private var cloud: CloudRecords { .server }
    private var server: EnterpriseServer { .shared }

    /// 拾音云端的方案没有云端记录的空间（R144.10）
    private var noPlan: Bool { server.cloudAccount?.planHasNoRecords == true }

    @ViewBuilder var body: some View {
        if noPlan && !cloud.enabled {
            // 没有空间的方案不给打开：写出来、给「升级方案…」
            LabeledContent("云端记录") {
                HStack(spacing: 10) {
                    Text(CloudRecordsText.noPlan(server.cloudAccount)).multilineTextAlignment(.trailing)
                    Button("升级方案…") { model.openCloudPricing() }
                }
            }
        } else {
            Toggle("把会议存到云端", isOn: Binding(get: { cloud.enabled }, set: { on in
                if on { enabling = true } else { cloud.disable() }
            }))
        }
        if cloud.enabled {
            // 方案没有空间、有会议等着上传时，状态那一行跟下面的说明是同一句：只留说明
            if !(noPlan && cloud.isFull) {
                LabeledContent("云端记录") {
                    Text(CloudRecordsText.status(cloud)).multilineTextAlignment(.trailing)
                }
            }
            // 打开之后方案降回没有空间的：新的不再上传，云端上的留到哪一天写出来
            if noPlan {
                HStack(spacing: 10) {
                    Text(CloudRecordsText.noPlan(server.cloudAccount)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("升级方案…") { model.openCloudPricing() }
                }
            }
            LocalAudioSetting()
            HStack(spacing: 10) {
                if let web = CloudRecordsText.webURL { Link("在网页上看", destination: web) }
                Spacer()
                Button("删除云端上的记录…", role: .destructive) {
                    let count = cloud.usage?.count ?? cloud.counts.synced
                    confirm = ConfirmRequest(id: "cloudDeleteRemote", title: String(localized: "删除云端上的记录？"),
                                             message: CloudRecordsText.sentences(String(localized: "云端上的 \(count) 场会议会删掉，其他设备不再同步、网页上也看不到。这台电脑的会议不会删。"),
                                                                                 CloudRecordsText.deleteRemoteWarning(cloud)),
                                             confirmTitle: String(localized: "删除云端上的记录")) {
                        Task {
                            do { try await cloud.deleteRemote() } catch { model.errorMessage = error.localizedDescription }
                        }
                    }
                }
            }
        }
        Text(CloudRecordsText.explanation(host: server.host))
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .sheet(isPresented: $enabling) { CloudEnableSheet(cloud: .server) }
            .sheet(item: $confirm) { ConfirmSheet(request: $0) }
    }
}

enum CloudRecordsText {
    static func explanation(host: String) -> String {
        EnterpriseServer.named(String(localized: "云端记录：会议（含录音）会加密存在 \(host)。你在其他电脑登录同一个账号、或用浏览器打开网页版，就看得到。公司的管理者只看得到你存了几场、占多少空间，看不到标题和内容。"),
                               cloud: String(localized: "云端记录：会议（含录音）会加密存在拾音云端。你在其他电脑登录同一个账号、或用浏览器打开网页版，就看得到。"))
    }

    /// 网页版（R144.7）：公司的服务器是服务器网址的 /records；拾音云端的网页在官网，网址由账号资料给（没给就不显示）
    @MainActor static var webURL: URL? {
        let server = EnterpriseServer.shared
        return server.kind == .cloud ? server.cloudAccount?.recordsURL : server.savedURL?.appending(path: "records")
    }

    /// 方案没有云端记录的空间（R144.10）：还没打开时说这个方案没有；打开过的说新的不再上传、云端上的留到哪一天
    @MainActor static func noPlan(_ account: CloudAccount?) -> String {
        let plan = account?.planName ?? ""
        guard CloudRecords.server.enabled else { return String(localized: "目前的方案（\(plan)）没有云端记录") }
        if let day = account?.recordsExpiresAt.map(ShareDate.day) {
            return String(localized: "目前的方案（\(plan)）没有云端记录，新的会议只存在这台电脑。云端上的记录保留到 \(day)，之后会删除；这台电脑的会议不受影响。")
        }
        return String(localized: "目前的方案（\(plan)）没有云端记录，新的会议只存在这台电脑。")
    }

    @MainActor static func status(_ cloud: CloudRecords) -> String {
        switch cloud.phase {
        case .syncing(let done, let total): return String(localized: "同步中（\(done)／\(total)）")
        case .full where cloud.usesICloud: return String(localized: "iCloud 的空间不够，新的会议先留在这台，空出空间后接着同步")
        case .full(_, 0) where EnterpriseServer.shared.kind == .cloud: return String(localized: "目前的方案没有云端记录，新的会议只存在这台电脑")
        case .full(let used, let quota): return String(localized: "云端记录的空间满了（\(bytes(used))／\(bytes(quota))），新的会议只存在这台电脑")
        case .failed(let message): return String(localized: "上次没有同步成功：\(message)")
        case .idle: break
        }
        // 场数照云端上的（等着上传的也算在云端上）；还没问过服务器时用这台已同步的
        var parts = [cloud.usage.map { cloud.usesICloud ? String(localized: "iCloud 里有 \($0.count) 场") : String(localized: "云端上有 \($0.count) 场") }
                     ?? String(localized: "已同步 \(cloud.counts.synced) 场")]
        if let usage = cloud.usage {
            parts.append(usage.quota.map { "\(bytes(usage.used))／\(bytes($0))" } ?? bytes(usage.used))  // l10n-skip
        }
        if cloud.counts.pending > 0 { parts.append(String(localized: "\(cloud.counts.pending) 场等着上传")) }
        if let last = cloud.lastSynced { parts.append(when(last)) }
        return parts.joined(separator: "・")  // l10n-skip
    }

    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    /// 把几句接成一段：中文直接接，英文中间空一格（两句各自翻译后再接）
    static func sentences(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: MeetingLanguage.interface == .en ? " " : "")
    }

    /// 录音只在云端、这个账号没登录或同步没打开（R152）
    static var audioNeedsSignIn: String { String(localized: "录音在云端，登录同一个账号、打开同步才能下载") }

    /// 录音只在云端的会议估计有多大（R152.1）：照长度和声道算，同云端的 AAC（单声道一小时约 14 MB、双声道约 29 MB，design §117.3）
    @MainActor static func offloadedBytes(_ ids: [Int64], model: AppModel) -> Int64 {
        let set = Set(ids)
        return model.meetings.filter { set.contains($0.id) }.reduce(Int64(0)) { total, row in
            total + Int64(row.meeting.durationSeconds ?? 0) * (row.meeting.channels == "both" ? 29_000_000 : 14_000_000) / 3600
        }
    }

    /// 删除云端上的会议前（R152.6）：这一边有录音只在云端的会议时多一句
    @MainActor static func deleteRemoteWarning(_ cloud: CloudRecords) -> String {
        let count = cloud.offloadedIds.count
        let others = String(localized: "其他电脑只留在云端的录音也会一起删除。")
        guard count > 0 else { return others }
        return sentences(String(localized: "这台电脑有 \(count) 场的录音只在云端，删除后就没有了；要留着请先在「只在云端的录音」那一列按「全部下载」。"), others)
    }

    static func when(_ date: Date) -> String {
        Date().timeIntervalSince(date) < 60 ? String(localized: "刚刚")
            : RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }
}

/// 第一次打开（R144.1）：说明存什么、存在哪里、谁看得到；这台现有的会议要不要也存上去
struct CloudEnableSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var existing: (count: Int, bytes: Int64) = (0, 0)
    /// 打开哪一个（云端记录、iCloud）
    let cloud: CloudRecords
    /// 按了取消（iCloud 同步：关回去）
    var onCancel: () -> Void = {}
    /// 打开了（共用文件夹：回到共用的窗口、把移进去的几场存上去，design §126.2）
    var onEnabled: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if cloud.usesICloud {
                // iCloud 同步（R147.1）
                SheetHeader(title: String(localized: "把会议放进 iCloud？"), subtitle: ICloudSyncSettings.explanation)
            } else {
                SheetHeader(title: String(localized: "把会议存到云端？"), subtitle: CloudRecordsText.explanation(host: EnterpriseServer.shared.host))
            }
            if existing.count > 0 {
                Text("这台电脑现有 \(existing.count) 场会议（录音压缩后约 \(CloudRecordsText.bytes(existing.bytes))）。要一起存上去，还是只存之后的会议？")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    dismiss()
                    onCancel()
                }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                if existing.count > 0 {
                    Button("只存之后的") {
                        dismiss()
                        cloud.enable(all: false)
                        onEnabled()
                    }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                }
                // 「打开」这里是打开同步（英文 Turn On，跟打开文件的 Open 分开）
                Button(existing.count > 0 ? String(localized: "全部存上去") : MeetingLanguage.ui(zh: "打开", en: "Turn On")) {
                    dismiss()
                    cloud.enable(all: true)
                    onEnabled()
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
            }
        }
        .sheetChrome()
        .onAppear { existing = cloud.unassignedSummary() }
    }
}

/// 会议页播放条的位置：这场的录音还在从 iCloud、云端记录下载（design §117.3、§124.3；2026-12-02 用户问「界面上会提示吗？」）
struct CloudAudioDownloading: View {
    let cloud: CloudRecords

    var body: some View {
        HStack(spacing: 8) {
            if case .failed = cloud.phase {
                // 连不上（离线、服务器出错）：不要一直转圈（R152.4）
                Image(systemName: "exclamationmark.icloud").foregroundStyle(.secondary)
                Text("要连上网络才能下载录音").foregroundStyle(.secondary)
                Button("再试一次") { cloud.retrySkipped() }
            } else {
                ProgressView().controlSize(.small)
                Text(cloud.usesICloud ? String(localized: "正在从 iCloud 下载录音…") : String(localized: "正在从云端下载录音…"))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }
}

/// 会议页播放条的位置：这台没有留录音、在云端（R152、design §127）。按「下载」拉回来（下载中换成 CloudAudioDownloading）
struct CloudAudioOffloaded: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "icloud").foregroundStyle(.secondary)
            if CloudRecords.anyStatus(meetingId).isEmpty {
                Text(CloudRecordsText.audioNeedsSignIn).foregroundStyle(.secondary)
            } else {
                Text("录音在云端，这台电脑没有留").foregroundStyle(.secondary)
                Button("下载") { model.downloadCloudAudio([meetingId]) }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }
}

/// 账号页云端记录、iCloud 同步那一段：「这台电脑只留最近的录音」（R152.1）。两段是同一个设置
struct LocalAudioSetting: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.localAudioDaysKey) private var days = 0

    /// 一列一个控制项（设置页的 Form 里每一列各自画）
    @ViewBuilder var body: some View {
        Toggle("这台电脑只留最近的录音", isOn: Binding(get: { days > 0 }, set: { on in change(on ? 30 : 0) }))
        if days > 0 {
            Picker("只留最近", selection: Binding(get: { days }, set: change)) {
                Text("7 天").tag(7)
                Text("30 天").tag(30)
                Text("90 天").tag(90)
            }
        }
        let offloaded = Array(Set(CloudRecords.all.flatMap(\.offloadedIds)))
        if !offloaded.isEmpty {
            LabeledContent("只在云端的录音") {
                HStack(spacing: 10) {
                    Text("\(offloaded.count) 场，这台省了约 \(CloudRecordsText.bytes(CloudRecordsText.offloadedBytes(offloaded, model: model)))")
                    Button("全部下载") { model.downloadCloudAudio(offloaded) }
                }
            }
        }
        // 公司有规定录音保留几天时才提（R152.5）；拾音云端、iCloud 的个人用户没有
        let company = CompanyPolicy.account?.deviceRetention?.audioDays != nil ? String(localized: "公司规定的录音保留到期时，云端的录音一样会删除。") : ""
        Text(CloudRecordsText.sentences(String(localized: "已经存到云端的录音，超过这个天数、也这么久没听的，这台电脑就不留了；逐字稿和会议记录照样留着，要听时再从云端下载。"), company))
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func change(_ value: Int) {
        days = value
        // 打开、改短了马上跑一次；关掉不会自动下载回来（要听时照样下载，design §127）
        if value > 0 { model.offloadLocalAudio() }
    }
}

/// 侧栏最下面（同「正在导入 N 个文件…」的位置）：同步中、没同步成功、空间满了才出现；iCloud、云端记录各一行（design §124.7）
struct CloudSyncStatus: View {
    var body: some View {
        let both = CloudRecords.icloud.enabled && CloudRecords.server.enabled
        ForEach([CloudRecords.icloud, CloudRecords.server].filter(\.enabled), id: \.channel) { cloud in
            CloudChannelStatus(cloud: cloud, labeled: both)
        }
    }
}

private struct CloudChannelStatus: View {
    @Environment(\.openWindow) private var openWindow
    let cloud: CloudRecords
    /// 两个都开着：前面写是哪一边
    let labeled: Bool

    var body: some View {
        Group {
            switch cloud.phase {
            case .syncing(let done, let total):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(labeledText(String(localized: "同步中（\(done)／\(total)）"))).foregroundStyle(.secondary)
                    Spacer()
                }
            case .full(_, let quota):
                // 拾音云端的方案没有空间（上限 0，R144.10）不是「满了」
                row(icon: "exclamationmark.icloud",
                    text: cloud.usesICloud ? String(localized: "iCloud 的空间不够")
                        : quota == 0 && EnterpriseServer.shared.kind == .cloud ? String(localized: "目前的方案没有云端记录") : String(localized: "云端记录的空间满了"),
                    action: String(localized: "管理…")) {
                    openWindow.settings(.enterprise)
                }
            case .failed:
                row(icon: "exclamationmark.icloud",
                    text: cloud.usesICloud ? String(localized: "iCloud 没有同步成功") : String(localized: "云端记录没有同步成功"),
                    action: String(localized: "重试")) {
                    Task { await cloud.sync() }
                }
            case .idle:
                if cloud.skipped.count + cloud.skippedRemote.count > 0 {
                    // 一直失败、跳过的（封包打不开、录音转不了，design §117.3）
                    row(icon: "exclamationmark.icloud", text: labeledText(String(localized: "\(cloud.skipped.count + cloud.skippedRemote.count) 场没办法同步")),
                        action: String(localized: "重试")) { cloud.retrySkipped() }
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    /// 两个都开着时前面加「iCloud：」「云端记录：」
    private func labeledText(_ text: String) -> String {
        guard labeled else { return text }
        return (cloud.usesICloud ? String(localized: "iCloud：") : String(localized: "雲端紀錄：")) + text  // l10n-skip
    }

    private func row(icon: String, text: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(text).lineLimit(1)
            Spacer(minLength: 4)
            Button(action, action: perform).buttonStyle(.borderless)
        }
        .foregroundStyle(.secondary)
    }
}

/// 编辑器开着时，别台的版本先不套用（design §117.3）：开着的时候登记、关掉或画面消失时取消
private struct CloudEditingHold: ViewModifier {
    let meetingId: Int64
    let active: Bool
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, on in CloudRecords.all.forEach { $0.setEditing(token, on ? meetingId : nil) } }
            .onDisappear { CloudRecords.all.forEach { $0.setEditing(token, nil) } }
    }
}

extension View {
    func holdsCloudUpdates(_ meetingId: Int64, while active: Bool) -> some View { modifier(CloudEditingHold(meetingId: meetingId, active: active)) }
}

/// 会议页第二列的云朵（design §117.5）：已同步、等着上传；两边都开着时看比较要紧的那边（等着上传 > 已同步，design §124.7）；
/// 点了是这场的云端动作（同「⋯」的那几项）
struct CloudMeetingBadge: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64

    var body: some View {
        let statuses = CloudRecords.anyStatus(meetingId).filter { $0.synced || $0.dirty != 0 }
        if let cloud = statuses.max(by: { Self.rank($0) < Self.rank($1) }) {
            let (icon, help) = Self.look(cloud, icloudOnly: !CloudRecords.server.enabled)
            FloatingMenuDropdown(name: help, chevron: false, help: help, entries: { model.cloudMenuEntries(meetingId) }) {
                Image(systemName: icon)
            }
            .accessibilityLabel(Text(help))
        }
    }

    private static func rank(_ cloud: AppDatabase.CloudMeeting) -> Int {
        cloud.dirty != 0 || cloud.revision == nil ? 1 : 0
    }

    static func look(_ cloud: AppDatabase.CloudMeeting, icloudOnly: Bool = false) -> (String, String) {
        if cloud.dirty != 0 || cloud.revision == nil {
            return ("icloud.and.arrow.up", icloudOnly ? String(localized: "等着放进 iCloud") : String(localized: "等着存到云端"))
        }
        return ("icloud", icloudOnly ? String(localized: "已放进 iCloud") : String(localized: "已存到云端"))
    }
}

extension AppModel {
    /// 会议的「⋯」、右键、会议页的云朵：存到云端／不再同步这场（云端记录或 iCloud 打开时才有；两个都开着时对两边，design §124.7）
    func cloudMenuEntries(_ id: Int64) -> [MenuEntry] {
        let open = CloudRecords.all.filter(\.enabled)
        guard !open.isEmpty, !(recorder.isRecording && recorder.meetingId == id) else { return [] }
        let icloudOnly = !CloudRecords.server.enabled
        // status 只有算这个账号的会议（内存里的，不查数据库）
        var entries: [MenuEntry] = []
        let missing = open.filter { cloud in cloud.status(id).map { !($0.synced || $0.dirty != 0) } ?? true }
        if !missing.isEmpty {
            // 不在（某一边的）云端上：还没决定的（只存之后的）、不再同步的、那一边整个清掉的
            entries.append(.action(icloudOnly ? String(localized: "放进 iCloud") : String(localized: "存到云端"), icon: "icloud.and.arrow.up") {
                missing.forEach { $0.add(id) }
            })
        }
        if missing.count < open.count {
            entries.append(.action(String(localized: "不再同步这场…"), icon: "icloud.slash") {
                if !CloudRecords.excludeBlocked(id, model: self) { self.confirmation = .cloudExclude(id) }
            })
        }
        return entries
    }
}
