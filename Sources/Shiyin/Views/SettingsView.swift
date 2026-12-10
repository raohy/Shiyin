import SwiftUI
import UniformTypeIdentifiers

/// 设置的每一页（R108、design §82、D184）：侧栏的顺序、分组、图标和颜色、搜索用的关键字
enum SettingsPage: String, CaseIterable, Identifiable {
    case provider, templates, recording, transcription, models, speakers, glossary, general, ai, enterprise, status

    var id: String { rawValue }
    static let storageKey = "settingsPage"
    /// 设置窗口的 id（D185）
    static let windowID = "settings"

    var title: String {
        switch self {
        case .provider: String(localized: "整理工具")
        case .templates: MeetingLanguage.ui(zh: "模板", en: "Templates")
        case .recording: MeetingLanguage.ui(zh: "录音", en: "Recording")
        case .transcription: MeetingLanguage.ui(zh: "转录", en: "Transcription")   // 「转录」在别处是动词（Transcribing）
        case .models: String(localized: "模型与空间")
        case .speakers: MeetingLanguage.ui(zh: "说话者", en: "Speakers")
        case .glossary: String(localized: "词汇表")
        case .general: String(localized: "一般")
        case .ai: String(localized: "AI 工具")
        case .enterprise: String(localized: "账号")
        case .status: String(localized: "检查与更新")
        }
    }

    var symbol: String {
        switch self {
        case .provider: "sparkles"
        case .templates: "doc.text.fill"
        case .recording: "mic.fill"
        case .transcription: "waveform"
        case .models: "internaldrive.fill"
        case .speakers: "person.2.fill"
        case .glossary: "character.book.closed.fill"
        case .general: "gearshape.fill"
        case .ai: "puzzlepiece.extension.fill"
        case .enterprise: "person.crop.circle.fill"
        case .status: "checkmark.seal.fill"
        }
    }

    /// 图标的底色（同系统设置的彩色方块，深浅色都用同一个）
    var color: Color {
        switch self {
        case .provider: Color(red: 0.55, green: 0.36, blue: 0.85)
        case .templates: Color(red: 0.95, green: 0.55, blue: 0.16)
        case .recording: Color(red: 0.92, green: 0.26, blue: 0.26)
        case .transcription: Color(red: 0.16, green: 0.48, blue: 0.95)
        case .models, .general: Color(red: 0.52, green: 0.53, blue: 0.57)
        case .speakers: Color(red: 0.11, green: 0.66, blue: 0.68)
        case .glossary: Color(red: 0.62, green: 0.44, blue: 0.28)
        case .ai: Color(red: 0.35, green: 0.35, blue: 0.86)
        case .enterprise: Color(red: 0.33, green: 0.45, blue: 0.62)
        case .status: Color(red: 0.2, green: 0.68, blue: 0.36)
        }
    }

    /// 侧栏的分组（组和组之间空一点）
    static let groups: [[SettingsPage]] = [[.provider, .templates], [.recording, .transcription, .models], [.speakers, .glossary],
                                           [.general, .ai, .enterprise, .status]]

    /// 搜索用（R108.4）：那一页项目的名称，加上常用的说法
    var keywords: [String] {
        switch self {
        case .provider:
            [String(localized: "转录完成后自动整理成会议记录"), String(localized: "转录完成后检查可能听错的字"), String(localized: "模型"),
             String(localized: "思考强度"), String(localized: "测试整理工具"),
             "Claude", "Codex", "Antigravity", "agy", "ChatGPT", "OpenAI", "Gemini", "Anthropic", "API key"]
        case .templates: [String(localized: "要产生的段落"), String(localized: "自订段落"), String(localized: "设为默认模板")]
        case .recording:
            [String(localized: "录音来源"), String(localized: "麦克风"), String(localized: "麦克风权限设置"), String(localized: "系统录音权限设置"),
             String(localized: "检测到在线会议时提醒录音"), String(localized: "会议结束时自动停止录音"), String(localized: "在屏幕上方显示录音岛"),
             String(localized: "提醒与快捷键"), String(localized: "字幕"), "Zoom", "Teams", "Google Meet"]
        case .transcription:
            [String(localized: "正式转录"), String(localized: "转录时识别说话者"), String(localized: "说话者识别的模型"),
             String(localized: "转录前消除喇叭的回音"),
             String(localized: "录音中显示实时逐字稿"), String(localized: "默认会议语言"), String(localized: "实时转录引擎"),
             String(localized: "自动检测会议语言"), String(localized: "翻译"), String(localized: "显示方式"), "Breeze", "Qwen", "Whisper", "Nemotron"]
        case .models:
            [String(localized: "模型"), String(localized: "保存空间"), String(localized: "资料位置"),
             String(localized: "转录完成后把录音压缩成 m4a（约每小时 10～30 MB）"), String(localized: "下载来源"), "Breeze", "Qwen", "Whisper",
             "Hugging Face", "hf-mirror"]
        case .speakers: [String(localized: "记住说话者的声音，之后的会议自动带入名字"), String(localized: "我的声音"), String(localized: "认识的人")]
        case .glossary: [String(localized: "添加词汇")]
        case .general:
            [String(localized: "会议内容的文字大小"), String(localized: "分享画面时藏起拾音的窗口"), String(localized: "在 Dock 显示拾音"),
             String(localized: "菜单列"), String(localized: "重新显示首次使用引导"),
             String(localized: "重建搜索索引"), String(localized: "匿名使用统计")]
        case .ai: [String(localized: "让 AI 工具读取会议"), "MCP", "Claude Code", "Claude Desktop", "Codex"]
        case .enterprise: [String(localized: "网址"), String(localized: "登录"), String(localized: "企业服务器"), String(localized: "拾音云端"), String(localized: "方案"), String(localized: "退出登录")]
        case .status: [String(localized: "更新"), String(localized: "检查更新"), String(localized: "目前版本"), String(localized: "环境检查")]
        }
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || ([title] + keywords).contains { $0.localizedCaseInsensitiveContains(q) }
    }
}

extension OpenWindowAction {
    /// 打开设置（R108；设置是一般窗口，D185）。给页面就停在那一页（设置会记住上次的页面，R108.5；已经开着时跟着换页）
    func settings(_ page: SettingsPage? = nil) {
        if let page { UserDefaults.standard.set(page.rawValue, forKey: SettingsPage.storageKey) }
        callAsFunction(id: SettingsPage.windowID)
    }
}

/// 设置窗口（R108、design §82）：左边侧栏、右边那一页
struct SettingsView: View {
    #if DEBUG
    /// shiyinctl preview settings <页面>：预览窗口一开始停在哪一页（代号或 0～10）
    nonisolated(unsafe) static var previewPage: SettingsPage?
    /// shiyinctl preview settings <页面> height=<点>：拉高看下面的段落（桌面层的预览窗口卷不了）
    nonisolated(unsafe) static var previewHeight: CGFloat?
    #endif
    @AppStorage(SettingsPage.storageKey) private var storedPage = SettingsPage.provider.rawValue
    @State private var page: SettingsPage
    @State private var query = ""

    init() {
        // 上次停在哪一页（R108.5）；DEBUG 的预览指定起始页，不写进设置
        var start = SettingsPage(rawValue: UserDefaults.standard.string(forKey: SettingsPage.storageKey) ?? "") ?? .provider
        #if DEBUG
        if let previewPage = Self.previewPage { start = previewPage }
        #endif
        _page = State(initialValue: start)
    }

    private func select(_ value: SettingsPage) {
        page = value
        storedPage = value.rawValue
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { page }, set: { if let value = $0 { select(value) } })) {
                ForEach(Array(SettingsPage.groups.enumerated()), id: \.offset) { _, group in
                    let pages = group.filter { $0.matches(query) }
                    if !pages.isEmpty {
                        Section {
                            ForEach(pages) { item in
                                Label { Text(item.title) } icon: { SettingsIcon(page: item) }
                                    // 选到的列灰底、字照常（同主窗口的侧栏，R101.4），不用系统青瓷绿的一整块
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .sidebarSelectableRow(selected: item == page)
                                    .tag(item)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $query, placement: .sidebar, prompt: Text("搜索设置"))
            .onChange(of: query) { _, value in
                // 只剩一页时直接选它（R108.4）
                let found = SettingsPage.allCases.filter { $0.matches(value) }
                if !value.isEmpty, found.count == 1, let only = found.first { select(only) }
            }
            .onChange(of: storedPage) { _, value in
                // 从会议页的「打开设置」指定页面时，开着的设置窗口跟着换
                // 侧栏还留着搜索的字、筛掉了要去的那页时清掉搜索
                if let target = SettingsPage(rawValue: value), target != page {
                    page = target
                    if !target.matches(query) { query = "" }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 220, max: 260)
            .frame(minWidth: 210)   // 栏宽有时候不生效（设置窗口第一次打开），清单自己也要撑开
            .toolbar(removing: .sidebarToggle)
        } detail: {
            SettingsPageView(page: page)
                .navigationTitle(page.title)
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 500, idealHeight: Self.idealHeight)
        .tint(.celadon)
    }

    private static var idealHeight: CGFloat {
        #if DEBUG
        return previewHeight ?? 620
        #else
        return 620
        #endif
    }
}

/// 侧栏的图标：彩色圆角方块加白色符号（同系统设置）
struct SettingsIcon: View {
    let page: SettingsPage

    var body: some View {
        Image(systemName: page.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(page.color.gradient))
            .accessibilityHidden(true)
    }
}

/// 右边的那一页：原本的段落照搬（R108.6，项目和存的键都没变）
struct SettingsPageView: View {
    let page: SettingsPage
    /// 模板页外层 Form 的上下留白（量的：再多会出现外层的滚动条）
    static let templatePageInset: CGFloat = 60

    var body: some View {
        switch page {
        case .provider: ProviderSettings()
        case .templates:
            // 高度跟着窗口（R112.5）：减掉外层 Form 的上下留白，最少 460（原本固定最少 460，编辑区在小框里卷）
            GeometryReader { page in
                Form { Section { TemplateSettings().frame(height: max(460, page.size.height - Self.templatePageInset)) } }.formStyle(.grouped)
            }
        case .recording: RecordingSettings(part: .recording)
        case .transcription: RecordingSettings(part: .transcription)
        case .models: ModelsSettings()
        case .speakers: Form { Section { SpeakerSettings() } }.formStyle(.grouped)
        case .glossary: Form { Section { GlossarySettings() } }.formStyle(.grouped)
        case .general: AdvancedSettings(part: .general)
        case .ai: Form { Section { MCPSettings() } }.formStyle(.grouped)
        case .enterprise: AccountSettings()
        case .status: AdvancedSettings(part: .status)
        }
    }
}
