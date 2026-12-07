import SwiftUI
import UniformTypeIdentifiers

// MARK: 整理工具与密钥（R6.1）

struct ProviderSettings: View {
    @AppStorage(AppSettings.compatibleSendsImagesKey) private var compatibleSendsImages = false
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.providerKey) private var storedProvider = ""
    @AppStorage(AppSettings.autoSummarizeKey) private var autoSummarize = true
    @AppStorage(AppSettings.correctTranscriptKey) private var correctTranscript = true
    @State private var modelName = ""
    @State private var thinkingEffort: ThinkingEffort = .auto
    @State private var baseURL = ""
    @State private var key = ""
    @State private var keySaved = false
    @State private var keyError: String?
    @State private var availableModels: [String] = []
    @State private var agyModels: [AgyCLI.ModelOption] = []
    // 「选择」的模型清单：按了才取（取的时候要读 key，可能跳出钥匙串的确认，design §22.1）
    @State private var pickingModel = false
    @State private var loadingModels = false
    @State private var modelListError: String?
    @State private var testing = false
    @State private var testResult: (ok: Bool, message: String)?
    @State private var login: CLILogin.Status?
    @State private var checkingLogin = false
    @State private var recheckCount = 0
    /// 公司提供的模型（R51.1）：nil 是还没取到或取不到
    @State private var companyModels: [EnterpriseAPI.Model]?

    /// 菜单显示的值：没选过时显示自动选到的那一个，找不到 CLI 时是「之后再设置」（空字符串）；改了才写进设置（R35.3）
    private var provider: String {
        if LLMProvider(rawValue: storedProvider) != nil { return storedProvider }
        let detected = AppSettings.detectedProvider
        return detected == .none ? "" : detected.rawValue
    }
    private var current: LLMProvider { LLMProvider(rawValue: provider) ?? .none }

    var body: some View {
        Form {
            Picker("整理工具", selection: Binding(get: { provider }, set: { storedProvider = $0 })) {
                // 这台 Mac 没有 claude、codex、agy 时才有：选它等于清掉设置，回到「还没设置」
                if AppSettings.detectedProvider == .none { Text("之后再设置（先不整理）").tag("") }
                // 没安装的 CLI 不能选（R45.3）；目前选的就是它时照样显示
                // 公司：登录了企业服务器、公司有提供整理才出现（R51.1、D124；登录在高级）
                ForEach(LLMProvider.allCases.filter { $0 != .enterprise || EnterpriseServer.shared.account?.llm == true || $0 == current }) { item in
                    let missing = item.cliToolName.map { Paths.findTool($0) == nil } ?? false
                    Text(missing ? String(localized: "\(item.label)（没有安装）") : item == .enterprise ? companyLabel : item.label).tag(item.rawValue)
                        .selectionDisabled(missing && item != current)
                }
            }
            // 还没准备好：说原因，设置好之前不会自动整理（R45.3、design §34.3）
            if current != .none, let notice = problemNotice {
                Text(notice).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if current.isCLI {
                LabeledContent("状态") {
                    HStack(spacing: 8) {
                        if let cli = current.cliToolName, Paths.findTool(cli) == nil {
                            Group {
                                switch current {
                                case .codex:
                                    Text("这台 Mac 没有安装 codex：没有在用 Codex 的话，请改选 API")
                                case .agy:
                                    Text("这台 Mac 没有安装 agy：没有在用 Antigravity CLI 的话，请改选 API")
                                default:
                                    Text(showClaudeHint ? "这台 Mac 没有安装 Claude Code（命令行版），安装方法在下面"
                                         : "这台 Mac 没有安装 claude：没有在用 Claude Code 的话，请改选 API")
                                }
                            }
                            .foregroundStyle(.secondary)
                        } else if checkingLogin {
                            Text("检查登录状态…").foregroundStyle(.secondary)
                        } else if let login {
                            Text(login.loggedIn ? String(localized: "已登录 \(login.detail)") : String(localized: "没有登录"))
                                .foregroundStyle(login.loggedIn ? Color.celadon : Color.red)
                            if !login.loggedIn {
                                // 桌面版附的 codex：打开那个 app 登录（R55.3）
                                Button(desktopApp.map { String(localized: "打开 \($0) 登录") } ?? String(localized: "登录 \(current.shortLabel)")) {
                                    CLILogin.openLogin(current)
                                }
                            }
                        } else {
                            Text(current == .agy ? "已安装，可通过下方测试确认可用" : "已安装，看不出登录状态")
                                .foregroundStyle(.secondary)
                        }
                        Button { recheck() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help("重新检查登录状态")
                            .disabled(checkingLogin)
                    }
                }
                // 用的是桌面版附的 codex：写出来，用户才知道没有另外装 CLI（R55.3）
                if let desktopApp {
                    Text("使用 \(desktopApp) 附的 codex（这台 Mac 没有另外安装 Codex CLI）")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if showClaudeHint {
                ClaudeCodeInstallHint { recheck() }
            }
            // OpenAI 兼容 API 的网址（design §19.3、§19.4）
            if current == .openaiCompatible {
                HStack {
                    TextField("网址", text: $baseURL, prompt: Text(verbatim: "https://api.groq.com/openai/v1"))
                    Menu("常用") {
                        ForEach(OpenAICompatibleAPI.presets, id: \.url) { preset in
                            Button { baseURL = preset.url } label: { Text(verbatim: "\(preset.name)  \(preset.url)") }
                        }
                    }
                    .fixedSize()
                }
                .onChange(of: baseURL) { _, value in
                    UserDefaults.standard.set(value, forKey: OpenAICompatibleAPI.baseURLKey)
                    availableModels = []
                    modelListError = nil
                }
                if !baseURL.trimmingCharacters(in: .whitespaces).isEmpty && OpenAICompatibleAPI.normalized(baseURL) == nil {
                    Text("网址要以 http:// 或 https:// 开头").font(.caption).foregroundStyle(.red)
                }
                // 会议中的画面（design §83.5、D188）：很多本机模型不能看图，默认只送画面上识别出的文字
                Toggle("整理时附上会议中的画面（模型要能看图）", isOn: $compatibleSendsImages)
                Text("关掉时只送画面上识别出的文字。模型不能看图时拾音会自动改成只送文字。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // 公司：模型由公司的后台决定，这里只显示（R51.1）
            if current == .enterprise && EnterpriseServer.shared.isSignedIn && EnterpriseServer.shared.account?.llm == true {
                companyModelRow
            }
            if current.usesAPIKey {
                SecureField("API key", text: $key, prompt: Text(keySaved ? "已保存在钥匙串（输入新的会取代）"
                                                                 : current.keyOptional ? "可以不填（本机的 Ollama、LM Studio 不需要）" : "粘贴 API key"))
                HStack {
                    Button("保存 key", action: saveKey)
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if keySaved {
                        Button("删除 key", role: .destructive) {
                            Keychain.delete(current.keychainAccount)
                            keySaved = false
                            availableModels = []
                            model.refreshEnvironment()
                        }
                    }
                }
                if let keyError {
                    Text(keyError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if let url = current.apiKeyURL { Link("取得 API key", destination: url) }
            }
            if current != .none && current != .enterprise {
                HStack {
                    TextField("模型", text: modelBinding, prompt: Text(current == .openaiCompatible ? "必填"
                                                                        : current == .enterprise ? "留空使用公司设置的默认模型"
                                                                        : current.defaultModel.isEmpty ? "留空使用默认模型" : "默认：\(current.defaultModel)"))
                    if canListModels {
                        Button("选择", action: openModelPicker)
                            .popover(isPresented: $pickingModel, arrowEdge: .bottom) { modelList }
                    }
                }
            }
            if current.supportsThinkingEffort {
                Picker("思考强度", selection: Binding(
                    get: { availableEfforts.contains(thinkingEffort) ? thinkingEffort : .auto },
                    set: {
                        thinkingEffort = $0
                        UserDefaults.standard.set($0.rawValue, forKey: current.thinkingEffortKey)
                    })) {
                    ForEach(availableEfforts) { level in
                        Text(level.label).tag(level)
                    }
                }
                .disabled(effortUnsupportedByModel)
                if effortUnsupportedByModel {
                    Text("当前模型不支持调整思考强度，将使用默认设置。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            // 测试：送一个很短的请求，确认登录、key、模型都能用（用户反馈：开完会才发现登录过期）
            if current != .none && (current != .enterprise || EnterpriseServer.shared.isSignedIn) {
                LabeledContent("测试") {
                    HStack(spacing: 8) {
                        if let testResult {
                            Text(testResult.message)
                                .foregroundStyle(testResult.ok ? Color.celadon : Color.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button(testing ? "测试中…" : "测试整理工具") { Task { await test() } }
                            .disabled(testing)
                    }
                }
            }
            Toggle("转录完成后自动整理成会议记录", isOn: $autoSummarize)
                .disabled(current == .none)
            // 逐字稿校正（design §17.4）
            Toggle("转录完成后检查可能听错的字", isOn: $correctTranscript)
                .disabled(current == .none)
            Text("依词汇表和上下文找出可能听错的字，标在逐字稿里，你决定要不要改。不会自动改掉原文。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Section {
                Text(privacyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: storedProvider) { _, _ in load() }
        // 在这页登录、重新登录之后取公司的模型
        .onChange(of: EnterpriseServer.shared.account) { _, account in
            guard current == .enterprise, account != nil else { return }
            Task {
                let models = await EnterpriseAPI.models()
                if current == .enterprise { companyModels = models }
            }
        }
        #if DEBUG
        .onChange(of: model.debugSettingsAction) { _, action in
            guard let action else { return }
            model.debugSettingsAction = nil
            if action.first == "pickmodel" { openModelPicker() }
            if action.first == "savekey", action.count > 1 { key = action[1]; saveKey() }
        }
        #endif
    }

    private func saveKey() {
        do {
            try Keychain.set(current.keychainAccount, key)
            key = ""
            keyError = nil
            // 刚存的 key 已经记在内存，取模型清单不会再问钥匙串
            refreshModels()
        } catch {
            keyError = error.localizedDescription
        }
        keySaved = Keychain.exists(current.keychainAccount)
        model.refreshEnvironment()
        // 存好 key 就测一次（R45.3）
        if keyError == nil && AppSettings.summarizerReady { Task { await test() } }
    }

    private func openModelPicker() {
        pickingModel = true
        if availableModels.isEmpty && !loadingModels { refreshModels() }
    }

    private func test() async {
        testing = true
        testResult = nil
        let tested = current
        let effort = effortUnsupportedByModel ? .auto
            : (availableEfforts.contains(thinkingEffort) ? thinkingEffort : .auto)
        let result: (Bool, String)
        do {
            let seconds = try await SummarizerTest.run(provider: tested, model: modelName, thinkingEffort: effort)
            result = (true, String(localized: "可以使用（\(seconds) 秒）"))
        } catch {
            result = (false, error.localizedDescription)
        }
        // 测试期间换了整理工具：结果是旧工具的，不显示（换工具时 load() 已经重置状态）
        guard tested == current else { return }
        testResult = result
        testing = false
    }

    /// 用桌面版附的 codex 时是那个 app 的名称（R55.3）
    private var desktopApp: String? { current == .codex ? CLILogin.desktopApp(.codex) : nil }

    /// 只有 Claude 桌面版：说明怎么装 Claude Code（R56.2、R56.3）；已经在用别的整理工具的人不显示
    private var showClaudeHint: Bool {
        _ = recheckCount   // 按了「重新检查」要重新算
        return (current == .claude || AppSettings.needsProviderSetup) && ClaudeCodeInstallHint.applies
    }

    /// 「重新检查」：刚装好、刚移除的 CLI 和桌面版马上看得到，再查一次登录
    private func recheck() {
        DesktopApps.clearCache()
        recheckCount += 1
        model.refreshSummarizerProblem()
        if current == .agy {
            AgyCLI.cachedModelOptions = []
            if Paths.findTool("agy") != nil { refreshModels() }
        }
        Task { await checkLogin(userInitiated: true) }
    }

    /// userInitiated：用户按了「重新检查」，查到已登录就测一次（R45.3）；打开设置页时的自动检查不测（不花额度）
    private func checkLogin(userInitiated: Bool = false) async {
        guard current.isCLI else { login = nil; return }
        checkingLogin = true
        let checked = current
        let status = await CLILogin.refresh(checked)
        guard checked == current else { return }   // 查的时候换了整理工具
        login = status
        checkingLogin = false
        if userInitiated && status?.loggedIn == true { await test() }
    }

    /// 菜单下面的红字（design §34.3）：没安装、没登录在「状态」那一列已经写了原因
    private var problemNotice: String? {
        switch model.summarizerProblem {
        case nil, .notChosen?, .off?: return nil
        case .notInstalled?, .notLoggedIn?: return String(localized: "设置好之前不会自动整理。")
        case .missingKey?: return String(localized: "还没有存 API key：粘贴之后按「保存 key」。设置好之前不会自动整理。")
        case .incomplete?: return String(localized: "还没有填网址或模型。设置好之前不会自动整理。")
        case .enterpriseSignedOut?: return EnterpriseServer.named(String(localized: "公司的服务器还没登录或登录已失效：到「账号」那一页登录。设置好之前不会自动整理。"),
                                                                  cloud: String(localized: "拾音云端还没登录或登录已失效：到「账号」那一页登录。设置好之前不会自动整理。"))
        case .enterpriseNoModels?: return String(localized: "公司的服务器还没有提供整理用的模型：请管理者在服务器后台的「整理模型」加上模型。")
        case .paused(_, let detail)?:
            let reason = MeetingLanguage.uiStored(detail.trimmingCharacters(in: CharacterSet(charactersIn: "。. ")))   // l10n-skip
            return String(localized: "上次整理失败：\(reason)。改好设置，或按「测试整理工具」成功之后，才会再自动整理。")
        }
    }

    private var modelBinding: Binding<String> {
        Binding(
            get: { modelName },
            set: { value in
                modelName = value
                UserDefaults.standard.set(value, forKey: current.modelKey)
                syncEffortForAgyModel(value)
            }
        )
    }

    private func selectModel(_ value: String) {
        modelName = value
        UserDefaults.standard.set(value, forKey: current.modelKey)
        syncEffortForAgyModel(value)
        pickingModel = false
    }

    private func agyModelOption(for rawModel: String) -> AgyCLI.ModelOption? {
        guard current == .agy else { return nil }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = agyModels.first(where: { $0.id == trimmed }) { return direct }
        let base = AgyCLI.resolvedModelAndEffort(model: trimmed, effort: .high).model
        return agyModels.first(where: { $0.id == base })
    }

    private var selectedAgyModel: AgyCLI.ModelOption? { agyModelOption(for: modelName) }
    private var effortUnsupportedByModel: Bool { current == .agy && selectedAgyModel?.efforts.isEmpty == true }

    private var availableEfforts: [ThinkingEffort] {
        if effortUnsupportedByModel { return [.auto] }
        if current == .agy, let known = selectedAgyModel, !known.efforts.isEmpty {
            return [.auto] + known.efforts
        }
        return current.supportedThinkingEfforts
    }

    private func syncEffortForAgyModel(_ rawModel: String) {
        guard current == .agy, let known = agyModelOption(for: rawModel) else { return }
        if known.efforts.isEmpty || (thinkingEffort != .auto && !known.efforts.contains(thinkingEffort)) {
            thinkingEffort = .auto
            UserDefaults.standard.set("", forKey: current.thinkingEffortKey)
        }
    }

    private func load() {
        testResult = nil
        testing = false
        login = nil
        Task { await checkLogin() }
        modelName = UserDefaults.standard.string(forKey: current.modelKey) ?? ""
        let rawEffort = UserDefaults.standard.string(forKey: current.thinkingEffortKey) ?? ""
        let loadedEffort = ThinkingEffort(rawValue: rawEffort) ?? .auto
        thinkingEffort = current.supportedThinkingEfforts.contains(loadedEffort) ? loadedEffort : .auto
        companyModels = nil
        Task { await refreshCompany() }
        baseURL = UserDefaults.standard.string(forKey: OpenAICompatibleAPI.baseURLKey) ?? ""
        // 只看有没有存，不读出 key：打开设置页不能跳出钥匙串的确认（R18.7、R21.1）
        keySaved = current.usesAPIKey && Keychain.exists(current.keychainAccount)
        keyError = nil
        if current == .agy {
            agyModels = AgyCLI.cachedModelOptions
            availableModels = agyModels.map(\.id)
            modelListError = nil
            loadingModels = false
            if agyModels.isEmpty && Paths.findTool("agy") != nil {
                refreshModels()
            }
        } else {
            agyModels = []
            availableModels = []
            modelListError = nil
            loadingModels = false
        }
    }

    /// 菜单上的「公司（示例公司）」
    private var companyLabel: String {
        let name = EnterpriseServer.shared.account?.companyName ?? ""
        return name.isEmpty ? LLMProvider.enterprise.label : String(localized: "公司（\(name)）")
    }

    /// 重新读服务器的信息（R51.5）：公司后来才提供整理，菜单就多「公司」；选的是公司时再取模型
    private func refreshCompany() async {
        guard EnterpriseServer.shared.isSignedIn else { return }
        await EnterpriseServer.shared.refreshInfo()
        guard current == .enterprise else { return }
        let models = await EnterpriseAPI.models()
        guard current == .enterprise else { return }
        companyModels = models
    }

    /// 公司提供的模型（R51.1、design §36.3）：「公司的默认」存空字符串；选过的不在清单里了就当成默认，设置不清掉
    @ViewBuilder private var companyModelRow: some View {
        if let models = companyModels, !models.isEmpty {
            let fallback = models.first { $0.isDefault } ?? models[0]
            if models.count == 1 {
                LabeledContent("模型") { Text(fallback.name) }
            } else {
                Picker("模型", selection: Binding(
                    get: { models.contains { $0.id == modelName } ? modelName : "" },
                    set: { modelName = $0; UserDefaults.standard.set($0, forKey: current.modelKey) })) {
                    Text("公司的默认（\(fallback.name)）").tag("")
                    ForEach(models) { item in Text(item.name).tag(item.id) }
                }
            }
        } else {
            LabeledContent("模型") {
                Text(companyModels == nil ? "正在取得公司的模型…" : "公司的默认").foregroundStyle(.secondary)
            }
        }
        Text("模型和 API key 由公司在服务器的后台设置。").font(.caption).foregroundStyle(.secondary)
    }

    /// 可以从清单选模型：API 要有存 key，OpenAI 兼容 API 要有网址，agy 要已安装
    private var canListModels: Bool {
        switch current {
        case .openaiCompatible: OpenAICompatibleAPI.normalized(baseURL) != nil
        case .enterprise: EnterpriseServer.shared.isSignedIn
        // agy 的模型清单问它自己（agy models，R121.6）
        case .agy: Paths.findTool("agy") != nil
        default: current.usesAPIKey && keySaved
        }
    }

    /// 「选择」用的模型清单；取的时候换了整理工具就不用。
    /// 先读 key：macOS 没允许就显示原因，不再调用 listModels（不然会再问一次，design §22.1）
    private func refreshModels() {
        let checked = current
        loadingModels = true
        modelListError = nil
        if checked == .agy {
            Task {
                let options = await AgyCLI.fetchModelOptions()
                guard checked == current else { return }
                loadingModels = false
                agyModels = options
                availableModels = options.map(\.id)
                if options.isEmpty {
                    modelListError = String(localized: "取得不到模型清单，请确认已安装并登录 agy，或直接输入模型名称。")
                }
            }
            return
        }
        Task {
            let result = await Task.detached { () -> Result<[String], Error> in
                do {
                    if checked.usesAPIKey { _ = try Keychain.read(checked.keychainAccount) }
                    return .success(await LLMClient.listModels(checked))
                } catch {
                    return .failure(error)
                }
            }.value
            guard checked == current else { return }
            loadingModels = false
            switch result {
            case .success(let models): availableModels = models
            case .failure(let error): modelListError = error.localizedDescription
            }
        }
    }

    private var modelList: some View {
        Group {
            if loadingModels {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在取得模型清单…").foregroundStyle(.secondary)
                }
                .padding(14)
            } else if availableModels.isEmpty {
                Text(modelListError ?? String(localized: "取得不到模型清单，可以直接输入模型名称。"))
                    .foregroundStyle(modelListError == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 300, alignment: .leading)
                    .padding(14)
            } else if current == .agy && !agyModels.isEmpty {
                let rowCount = agyModels.count + (modelName.isEmpty ? 0 : 1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !modelName.isEmpty {
                            Button {
                                selectModel("")
                            } label: {
                                Text("使用默认模型")
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.vertical, 2)
                        }
                        ForEach(agyModels) { option in
                            let selected = option.id == modelName || selectedAgyModel?.id == option.id
                            Button {
                                selectModel(option.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.displayName)
                                    Text(option.id).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(selected ? Color.celadon.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(6)
                }
                .frame(width: 320, height: min(340, CGFloat(rowCount) * 38 + 20))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(availableModels, id: \.self) { name in
                            Button {
                                selectModel(name)
                            } label: {
                                Text(name)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(name == modelName ? Color.primary.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(6)
                }
                .frame(width: 300, height: min(320, CGFloat(availableModels.count) * 24 + 16))
            }
        }
    }

    private var privacyText: String {
        switch current {
        case .none:
            return provider.isEmpty
                ? String(localized: "还没设置整理工具：录音、转录、逐字稿全部留在这台 Mac。选好整理工具之后，才会整理成会议记录。")
                : String(localized: "目前不整理：录音、转录、逐字稿全部留在这台 Mac。")
        case .claude, .anthropic:
            return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 Anthropic（Claude）。录音档不会送出。")
        case .codex, .openai:
            return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 OpenAI。录音档不会送出。")
        case .agy:
            return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料通过 Antigravity CLI（agy）送到你选择的模型。录音档不会送出。")
        case .gemini:
            return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 Google（Gemini）。录音档不会送出。")
        case .enterprise:
            // 送到公司的服务器，再由公司设置的模型整理（R51.4、design §36.5）
            let host = EnterpriseServer.shared.host
            if EnterpriseServer.shared.kind == .cloud {
                return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到拾音云端整理，不会留着。录音档不会因为整理而送出。")
            }
            return host.isEmpty
                ? String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到公司的服务器，再由公司设置的模型整理。录音档不会因为整理而送出。")
                : String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 \(host)（公司的服务器），再由公司设置的模型整理。录音档不会因为整理而送出。")
        case .openaiCompatible:
            // 说清楚送到哪一台主机；本机的服务不会离开电脑（design §19.3、R17.5）
            guard let url = OpenAICompatibleAPI.normalized(baseURL), let host = url.host(percentEncoded: false) else {
                return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到你填的网址。录音档不会送出。")
            }
            if OpenAICompatibleAPI.isLocal(url) {
                return String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到这台 Mac 上的服务（\(host)），不会离开电脑。录音档不会送出。")
            }
            return url.scheme?.lowercased() == "http"
                ? String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 \(host)。录音档不会送出。用 http 发送没有加密，建议改用 https。")
                : String(localized: "整理、提问、猜说话者时会把逐字稿文字、你的笔记、词汇表和会议基本资料送到 \(host)。录音档不会送出。")
        }
    }
}
