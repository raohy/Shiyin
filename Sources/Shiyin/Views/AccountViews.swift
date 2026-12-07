import AuthenticationServices
import SwiftUI

// MARK: - 登录（R136、design §109.3）

/// 登录拾音云端或公司的服务器：引导、旧用户的弹窗、设置的账号页共用。登录的做法同 R49（服务器的登录页＋PKCE），云端的网址是内置的
@MainActor @Observable
final class AccountSignIn {
    enum Target: Equatable { case cloud, company }

    /// 正在登录哪一个（按钮换成「在浏览器登录中…」、其他禁用）
    private(set) var busy: Target?
    /// 每一列自己的错误
    private(set) var errors: [Target: String] = [:]
    var companyURL = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    /// onSignedIn：登录成功、服务器提供整理时再做的事（会议页的「用拾音云端整理」，design §125.1）
    func signIn(_ target: Target, session: WebAuthenticationSession, model: AppModel, onSignedIn: (() -> Void)? = nil) {
        task?.cancel()
        busy = target
        errors[target] = nil
        task = Task {
            do {
                let server = EnterpriseServer.shared
                let address = target == .cloud ? CloudService.url.absoluteString : companyURL
                let llm: Bool
                #if DEBUG
                if let email = Self.debugDevEmail {
                    // shiyinctl cloudoffer <id> <邮箱>：开发用的登录，不开浏览器（只用这一次）
                    Self.debugDevEmail = nil
                    try await server.debugDevSignIn(address, email: email)
                    llm = server.account?.llm ?? false
                } else {
                    llm = try await browserSignIn(address, session: session)
                }
                #else
                llm = try await browserSignIn(address, session: session)
                #endif
                Self.afterSignIn(model: model, llm: llm)
                if let onSignedIn {
                    if llm { onSignedIn() } else { errors[target] = String(localized: "拾音云端目前不能整理会议记录") }
                }
            } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
                // 用户关掉登录的网页
            } catch is CancellationError {
            } catch let failure as EnterpriseServer.Failure where failure == .cancelled {
            } catch let failure as EnterpriseServer.Failure {
                // 登录云端的过程中还没有存着的账号：错误用云端的说法（不是「在公司外面要先连 VPN」）
                if !Task.isCancelled { errors[target] = failure.text(cloud: target == .cloud) }
            } catch {
                if !Task.isCancelled { errors[target] = error.localizedDescription }
            }
            if !Task.isCancelled { busy = nil }
        }
    }

    /// 浏览器登录（同 R49）：回传服务器提供不提供整理
    private func browserSignIn(_ address: String, session: WebAuthenticationSession) async throws -> Bool {
        let server = EnterpriseServer.shared
        let attempt = try await server.beginSignIn(address)
        let callback = try await session.authenticate(using: attempt.loginURL, callbackURLScheme: EnterpriseServer.callbackScheme,
                                                      preferredBrowserSession: .shared)
        try await server.completeSignIn(attempt, callback: callback)
        return attempt.info.llm
    }

    #if DEBUG
    /// shiyinctl cloudoffer 的邮箱：有值时登录改用开发用的登录
    static var debugDevEmail: String?
    #endif

    /// 登录之后：公司照 R49.3 默认转录、整理都用公司的；云端转录留在这台电脑、整理不动（R136.6：用户自己选）
    static func afterSignIn(model: AppModel, llm: Bool) {
        let server = EnterpriseServer.shared
        if server.kind == .company {
            model.applyEnterpriseDefaults(llm: llm)
        } else {
            model.refreshEnvironment()
            NotificationCenter.default.post(name: .summarizerStateChanged, object: nil)
            Task { await server.refreshCloudAccount(force: true) }
        }
    }

    /// 这一列写一个原因（会议页的「用拾音云端整理」改不了设置时，design §125.1）
    func report(_ target: Target, _ message: String) {
        errors[target] = message
    }

    func cancel() {
        task?.cancel()
        task = nil
        busy = nil
    }

    func signOut(model: AppModel) async {
        await EnterpriseServer.shared.signOut()
        model.refreshEnvironment()
        NotificationCenter.default.post(name: .summarizerStateChanged, object: nil)
    }
}

// MARK: - 三个选项（R136.3）

/// 拾音云端、公司的服务器、只用这台电脑三列一样大。登录了就只剩登录的那一列：已登录谁、转录放哪里、退出登录
struct AccountChooser: View {
    enum Mode { case onboarding, prompt, settings }

    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    let mode: Mode
    @Bindable var signIn: AccountSignIn
    /// 引导的「只用这台电脑」：下一步
    var onLocal: () -> Void = {}

    private var server: EnterpriseServer { .shared }

    var body: some View {
        VStack(spacing: 0) {
            if server.kind != .none {
                signedInRow
            } else {
                let rows = visibleRows
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Divider().padding(.leading, 54) }
                    row(rows[i])
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.cardStroke))
    }

    private enum Row { case cloud, company, local }

    /// 云端还没开放时云端那一列照样在、禁用（R136.8）；弹窗、设置没有「只用这台电脑」
    private var visibleRows: [Row] {
        var rows: [Row] = [.cloud, .company]
        if mode == .onboarding { rows.append(.local) }
        return rows
    }

    @ViewBuilder
    private func row(_ row: Row) -> some View {
        switch row {
        case .cloud:
            AccountRow(symbol: "cloud", title: String(localized: "拾音云端"),
                       detail: String(localized: "分享会议给同事、云端转录和整理。免费注册。"), error: signIn.errors[.cloud],
                       enabled: CloudService.isAvailable) {
                if CloudService.isAvailable {
                    signInButton(.cloud, title: String(localized: "登录或注册"))
                } else {
                    Button("即将推出") {}
                        .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                        .disabled(true)
                        .accessibilityHint("拾音云端还没开放")
                }
            }
        case .company:
            AccountRow(symbol: "building.2", title: String(localized: "公司的服务器"),
                       detail: String(localized: "公司架好的拾音服务器，输入公司给你的网址。"), error: signIn.errors[.company]) {
                EmptyView()
            } below: {
                HStack(spacing: 8) {
                    SheetCompactField(placeholder: "https://shiyin.example.com", text: $signIn.companyURL) { start(.company) }  // l10n-skip
                        .disabled(signIn.busy != nil)
                    signInButton(.company, title: String(localized: "登录"))
                        .disabled(signIn.companyURL.trimmingCharacters(in: .whitespaces).isEmpty && signIn.busy == nil)
                }
            }
        case .local:
            AccountRow(symbol: "laptopcomputer", title: String(localized: "只用这台电脑"),
                       detail: String(localized: "录音、转录、整理都在这台电脑，不用账号。之后可以在「设置 → 账号」登录。"), error: nil) {
                Button("只用这台电脑") { onLocal() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .disabled(signIn.busy != nil)
            }
        }
    }

    @ViewBuilder
    private func signInButton(_ target: AccountSignIn.Target, title: String) -> some View {
        if signIn.busy == target {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("在浏览器登录中…").font(.callout).foregroundStyle(.secondary)
                Button("取消") { signIn.cancel() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
            }
        } else {
            Button(title) { start(target) }
                .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                .disabled(signIn.busy != nil)
        }
    }

    private func start(_ target: AccountSignIn.Target) {
        guard signIn.busy == nil, target == .cloud || !signIn.companyURL.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        signIn.signIn(target, session: webAuthenticationSession, model: model)
    }

    /// 登录之后：已登录谁（云端加方案）、转录放哪里（R136.6）、退出登录
    private var signedInRow: some View {
        let cloud = server.kind == .cloud
        let plan = cloud ? server.cloudAccount?.planName : nil
        let who = [server.account?.email ?? "", plan.map { String(localized: "\($0) 方案") } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return AccountRow(symbol: cloud ? "cloud" : "building.2", title: server.displayName,
                          detail: String(localized: "已登录 \(who)"), error: nil, logo: cloud ? nil : server.companyLogo) {
            Button("退出登录") { Task { await signIn.signOut(model: model) } }
                .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
        } below: {
            if EnterpriseServer.shared.transcribes { TranscriptionPlacePicker() }
            if let account = server.account, !CompanyPolicy.lines(account).isEmpty { CompanyPolicyList(account: account) }
        }
    }
}

/// 一列：图标、标题、灰字说明、右边的按钮；below 是说明下面多的东西（网址字段、转录菜单）
private struct AccountRow<Trailing: View, Below: View>: View {
    let symbol: String
    let title: String
    let detail: String
    let error: String?
    /// 禁用（云端还没开放，R136.8）：图标和字变淡
    let enabled: Bool
    /// 公司的 logo（R142.1）：有就取代图标
    let logo: NSImage?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var below: Below

    init(symbol: String, title: String, detail: String, error: String?, enabled: Bool = true, logo: NSImage? = nil,
         @ViewBuilder trailing: () -> Trailing, @ViewBuilder below: () -> Below = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.error = error
        self.enabled = enabled
        self.logo = logo
        self.trailing = trailing()
        self.below = below()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let logo {
                    Image(nsImage: logo)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityLabel(Text("公司的 logo"))
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .light))
                }
            }
                .frame(width: 28, height: 24)
                .opacity(enabled ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: 15, weight: .semibold))
                        Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .opacity(enabled ? 1 : 0.45)
                    Spacer(minLength: 8)
                    trailing
                }
                below
                if let error {
                    Label { Text(error).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 公司规定（R142.3、design §114.3）：公司在服务器打开的资料保留、浮水印，一条一行的灰字
struct CompanyPolicyList: View {
    let account: EnterpriseServer.Account

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("公司规定").font(.callout).foregroundStyle(.secondary)
            ForEach(CompanyPolicy.lines(account), id: \.self) { line in
                Label { Text(line).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "checkmark.shield") }
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
    }
}

/// 「转录：在这台电脑／用拾音云端（企业服务器）」（R136.6）：用服务器时记住原本的本机引擎，改回来时用它
struct TranscriptionPlacePicker: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.transcriptionEngineKey) private var engine = "breeze"

    var body: some View {
        HStack(spacing: 8) {
            Text("转录").font(.callout).foregroundStyle(.secondary)
            Picker("转录", selection: Binding(get: { engine == "server" }, set: { model.setServerTranscription($0) })) {
                Text("在这台电脑").tag(false)
                Text(EnterpriseServer.named(String(localized: "用企业服务器"), cloud: String(localized: "用拾音云端"))).tag(true)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .tint(.secondary)
        }
    }
}

// MARK: - 旧用户的弹窗（R136.4）

struct AccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var signIn = AccountSignIn()

    private var signedIn: Bool { EnterpriseServer.shared.kind != .none }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: String(localized: "账号"),
                        subtitle: CloudService.isAvailable
                            ? String(localized: "拾音现在可以登录了：分享会议给同事、在云端转录和整理。不登录也照旧能用所有本机的功能。")
                            : String(localized: "可以登录公司架好的拾音服务器；拾音云端即将推出。不登录也照旧能用所有本机的功能。"),
                        onClose: { signIn.cancel(); dismiss() }, escCloses: true)
            AccountChooser(mode: .prompt, signIn: signIn)
            HStack {
                Text("之后可以在「设置 → 账号」登录或退出登录。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if signedIn {
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(SheetPillButtonStyle(.primary))
                } else {
                    Button("先不要") { signIn.cancel(); dismiss() }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                }
            }
        }
        .padding(24)
        .frame(width: 540)
    }
}

// MARK: - 设置的「账号」（R136.5）

struct AccountSettings: View {
    @State private var signIn = AccountSignIn()

    var body: some View {
        switch EnterpriseServer.shared.kind {
        case .none:
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AccountChooser(mode: .settings, signIn: signIn)
                    Text("不登录也能用所有本机的功能：录音、转录、说话者识别都在这台 Mac，整理用你选的 AI。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // iCloud 同步（R147）：不用登录；没有 iCloud 权限的版本（自签、ad-hoc）不显示（R147.1）
                    if ICloudSync.supported {
                        Text("iCloud 同步").font(.headline).padding(.top, 12)
                        ICloudSyncSettings()
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.cardFill))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.cardStroke))
                    }
                }
                .padding(20)
                .frame(maxWidth: 640, alignment: .leading)
            }
        case .company:
            Form {
                Section { EnterpriseServerSettings() }
                if ICloudSync.supported { Section("iCloud 同步") { ICloudSyncSettings() } }
            }
            .formStyle(.grouped)
        case .cloud:
            CloudAccountSettings(signIn: signIn)
        }
    }
}

/// 登录云端时的账号页：账号、工作区、方案、这个月的用量、转录和整理要不要用云端、退出登录（design §109.3）
struct CloudAccountSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Bindable var signIn: AccountSignIn

    private var server: EnterpriseServer { .shared }

    var body: some View {
        let cloud = server.cloudAccount
        Form {
            Section {
                LabeledContent("账号") {
                    HStack(spacing: 8) {
                        Text(server.account?.email ?? "").textSelection(.enabled)
                        if server.isSignedIn {
                            Text("已登录").foregroundStyle(.secondary)
                        } else {
                            Text("登录已失效").foregroundStyle(.red)
                        }
                    }
                }
                if case .expired(let message) = server.status {
                    Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Button(signIn.busy == .cloud ? "登录中…" : "重新登录") { signIn.signIn(.cloud, session: webAuthenticationSession, model: model) }
                        .disabled(signIn.busy != nil)
                }
                if let cloud, cloud.workspaces.count > 1 {
                    Picker("算在", selection: Binding(get: { cloud.workspace ?? "" }, set: { id in Task { await server.selectWorkspace(id) } })) {
                        ForEach(cloud.workspaces) { workspace in
                            Text(workspace.kind == "personal" ? String(localized: "个人") : workspace.name).tag(workspace.id)
                        }
                    }
                }
                LabeledContent("方案") {
                    HStack(spacing: 10) {
                        Text(cloud?.planName ?? "—")
                        Button("升级方案…") { model.openCloudPricing() }
                    }
                }
            }
            if let cloud, cloud.transcribeMinutes != nil || cloud.summaries != nil {
                Section {
                    if let meter = cloud.transcribeMinutes {
                        MeterRow(title: String(localized: "云端转录"), meter: meter, unit: String(localized: "分钟"))
                    }
                    if let meter = cloud.summaries {
                        MeterRow(title: String(localized: "云端整理"), meter: meter, unit: String(localized: "次"))
                    }
                } header: {
                    Text("这个月")
                } footer: {
                    if let resetsAt = cloud.resetsAt {
                        Text("\(ShareDate.day(resetsAt)) 重算").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                ServerUseToggles()
                Text("转录：选「用拾音云端转录」时，录音会送到拾音云端，转完就删；说话者识别和声纹在这台 Mac 上做。整理：选拾音云端时，逐字稿送到拾音云端整理，不会留着。账号、用量（分钟、次数，不含会议内容）存在拾音云端。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if server.account?.sharing != nil {
                    Text("分享：你分享的会议（封包）存在拾音云端，直到你停止分享或到期；收到的人导入后是他自己的一份。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            // 云端记录（R144.1、R144.10）：方案有空间才有开关
            if server.account?.records == true {
                Section { CloudRecordsSettings() }
            }
            // iCloud 同步（R147）：没有 iCloud 权限的版本不显示（R147.1）
            if ICloudSync.supported { Section("iCloud 同步") { ICloudSyncSettings() } }
            Section {
                HStack {
                    Button("管理账号…") { model.openCloudAccountPage() }
                    Spacer()
                    Button("退出登录", role: .destructive) { Task { await signIn.signOut(model: model) } }
                }
            }
        }
        .formStyle(.grouped)
        .task { await server.refreshCloudAccount(force: true) }
    }
}

/// 「12／60 分钟」和细的进度条；不限写「不限」
private struct MeterRow: View {
    let title: String
    let meter: CloudAccount.Meter
    let unit: String

    var body: some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 4) {
                if let limit = meter.limit {
                    Text("\(meter.used)／\(limit) \(unit)").monospacedDigit()
                    ProgressView(value: Double(min(meter.used, limit)), total: Double(max(limit, 1)))
                        .frame(width: 160)
                        .tint(meter.used >= limit ? Color.red : Color.primary.opacity(0.55))
                } else {
                    Text("\(meter.used) \(unit) · 不限").monospacedDigit()
                }
            }
        }
    }
}

/// 「用 <服务器> 转录」「用 <服务器> 整理会议记录」（R49.3、R136.5）：公司、云端共用；取消时改回登录前的设置
struct ServerUseToggles: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.transcriptionEngineKey) private var engine = "breeze"
    @AppStorage(AppSettings.providerKey) private var storedProvider = ""
    @AppStorage("accountPreviousProvider") private var previousProvider = ""  // l10n-skip

    var body: some View {
        let server = EnterpriseServer.shared
        if server.transcribes {
            Toggle(EnterpriseServer.named(String(localized: "用企业服务器转录"), cloud: String(localized: "用拾音云端转录")),
                   isOn: Binding(get: { engine == "server" }, set: { model.setServerTranscription($0) }))
        }
        if server.account?.llm == true {
            Toggle(EnterpriseServer.named(String(localized: "用企业服务器整理会议记录"), cloud: String(localized: "用拾音云端整理会议记录")), isOn: Binding(
                get: { storedProvider == LLMProvider.enterprise.rawValue },
                set: { on in
                    if on { if storedProvider != LLMProvider.enterprise.rawValue { previousProvider = storedProvider }; storedProvider = LLMProvider.enterprise.rawValue }
                    else { storedProvider = previousProvider == LLMProvider.enterprise.rawValue ? "" : previousProvider }
                    NotificationCenter.default.post(name: .summarizerStateChanged, object: nil)
                }))
        }
    }
}
