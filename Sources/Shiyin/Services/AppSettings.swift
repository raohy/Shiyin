import Foundation

/// 设置（UserDefaults）。界面用 @AppStorage 读写同样的 key。
enum AppSettings {
    static let providerKey = "llmProvider"
    /// 旧用户的「账号」弹窗跳过了（R136.4）
    static let accountPromptShownKey = "accountPromptShown"
    /// 换成 Developer ID 签名的提示看过了（design §112.5）
    static let developerIDNoticeShownKey = "developerIDNoticeShown"
    static let accountPromptCloudKey = "accountPromptCloud"   // 跳旧用户弹窗（或走完引导）时拾音云端开放了没（R136.8）
    static let autoSummarizeKey = "autoSummarize"
    static let compressAudioKey = "compressAudio"
    static let localAudioDaysKey = "localAudioDays"   // 云端有一份的录音，本机只留最近几天（R152、design §127）；0 是关
    static let diarizeKey = "diarize"
    static let diarizationModelKey = "diarizationModel"
    static let splitChannelsKey = "splitChannels"
    static let echoCancellationKey = "echoCancellation"
    static let correctTranscriptKey = "correctTranscript"
    static let liveTranscriptionKey = "liveTranscription"
    static let liveTranscriptionEngineKey = "liveTranscriptionEngine"   // system（默认）/ qwen
    static let liveTranslationKey = "liveTranslation"   // 逐字稿翻译成界面语言（录音中、会议页、导出，design §106.2、R132.1），默认关
    static let liveTranslationAskedKey = "liveTranslationAsked"   // 第一次录外语会议时问过了没（R132.6）
    static let translationDisplayKey = "translationDisplay"   // 翻译在上／原文在上／只看翻译（R132.3）
    static let subtitleWindowKey = "subtitleWindow"   // 字幕窗口开着（R132.7）
    static let subtitleFontSizeKey = "subtitleFontSize"
    static let autoDetectLanguageKey = "autoDetectLanguage"
    static let recordSourceKey = "recordSource"          // mic / system / both
    static let inputDeviceKey = "inputDeviceUID"
    static let defaultTemplateKey = "defaultTemplate"
    static let globalHotKeyKey = "globalHotKey"
    static let transcriptionEngineKey = "transcriptionEngine"   // breeze / qwen / system（没有值 = breeze，design §32.6）
    static let modelSourceKey = "modelDownloadSource"   // huggingface / hf-mirror（没有值 = huggingface，design §132.1）
    static let defaultMeetingLanguageKey = "defaultMeetingLanguage"   // zh / en / ja
    static let voiceprintsKey = "voiceprints"
    static let meetingDetectionKey = "meetingDetection"
    static let bookmarkHotKeyKey = "bookmarkHotKey"
    static let screenshotHotKeyKey = "screenshotHotKey"
    static let subtitleHotKeyKey = "subtitleHotKey"   // 录音中 ⌃⌥⌘T 打开或收起字幕窗口（R132.7）
    static let micHotKeyKey = "micHotKey"   // 录音中 ⌃⌥⌘M 暂停或继续录麦克风（R116.6）
    static let micPausedAtStartKey = "micPausedAtStart"   // 录「麦克风＋电脑声音」时一开始先暂停麦克风（R116.8）
    static let mediaImportConsentKey = "mediaImportConsent"   // 从网址导入的使用说明同意的版本（R156.3、design §131.2）
    static let mediaImportConsentAtKey = "mediaImportConsentAt"
    static let mediaToolCheckedAtKey = "mediaToolCheckedAt"   // 上次检查 yt-dlp 新版的时间（design §131.3）
    static let compatibleSendsImagesKey = "compatibleSendsImages"
    static let idleStopKey = "idleStop"
    static let textSizeKey = "contentTextSize"   // 会议内容的文字大小，−1～5，0 是 100%（design §38.5）
    static let notesViewKey = "notesView"   // 记录标签页：list（条列）／mindMap（心智图，design §42.4）
    static let mcpEnabledKey = "mcpEnabled"   // 让 AI 工具读取会议（本地 MCP，design §44.1），默认关
    static let mcpAccessKey = "mcpAccess"     // AI 工具可以做的事：read / edit / delete（没有值 = read，design §133.1）
    static let hideFromScreenSharingKey = "hideFromScreenSharing"   // 分享画面时藏起拾音的窗口，默认关（design §53）
    static let showDockIconKey = "showDockIcon"   // 在 Dock 显示拾音，默认开；关掉时没有开着的窗口就只留菜单列（design §113）
    static let remindersListKey = "remindersListId"   // 提醒事项里「拾音」列表的 id（design §52.1）
    static let recordingIslandKey = "recordingIsland"   // 在屏幕上方显示录音岛，默认开（design §57.2）
    static let autoStopOnMeetingEndKey = "autoStopOnMeetingEnd"   // 会议结束时倒数后自动停止录音，默认开（design §69）
    static let transcriptViewKey = "transcriptView"   // 逐字稿：original（原文）／clean（精简，design §70）
    static let seenSharesKey = "seenShares"            // 看过的「与我分享」：id → 版本（新的、更新过的才通知，design §99.4）
    static let shareNoticeShown = "shareNoticeShown"   // 第一次通过服务器分享时的说明看过了（R125.3）
    static let emailShareItems = "emailShareItems"     // 「用 email 寄出」上次勾的附件：pdf、docx、shiyin（R125.11）
    static let glossarySuggestionsExpandedKey = "glossarySuggestionsExpanded"   // 词汇的「建议加入」展开全部（R160.18）
    static let glossarySortKey = "glossarySort"       // 词汇表的排序：added（加入顺序）／recent（最近加入）／alpha（字母顺序，design §100.3）
    static let meetingSortKey = "meetingSort"   // 会议列表的排序（design §71）
    static let meetingGroupingKey = "meetingGrouping"   // 会议列表的分组（design §71）
    static let sidebarCollapsedKey = "sidebarCollapsed"   // 侧栏收起来的段落（design §75）
    static let sidebarExpandedKey = "sidebarExpanded"   // 侧栏在原地展开的文件夹（design §75）
    static let sidebarOrderKey = "sidebarOrder"   // 侧栏文件夹拖动排好的顺序（design §77）

    private static var d: UserDefaults { .standard }

    /// 开关类的设置。不能用 `object(forKey:) as? Bool`：启动参数（`-autoSummarize NO`）读进来是字符串 "NO"，
    /// 转不成 Bool 会落回默认值；`bool(forKey:)` 认得字符串的 YES、NO
    private static func flag(_ key: String, default value: Bool) -> Bool {
        d.object(forKey: key) == nil ? value : d.bool(forKey: key)
    }

    #if DEBUG
    /// shiyinctl llmprovider：只在内存换整理工具，不改跟用户共用的设置（design §19.5）
    nonisolated(unsafe) static var debugProvider: LLMProvider?
    nonisolated(unsafe) static var debugModel: String?
    nonisolated(unsafe) static var debugThinkingEffort: ThinkingEffort?
    #endif

    /// 用户选过的整理工具；没选过（或不是认得的值）是 nil（R35）
    static var chosenProvider: LLMProvider? { LLMProvider(rawValue: d.string(forKey: providerKey) ?? "") }

    /// 没选过时自动用这台 Mac 上有的 CLI（先 claude 再 codex 再 agy），都没有就先不整理（R35.1、design §19.6）。
    /// 每次都重新找：之后装了 CLI 就自动用上
    static var detectedProvider: LLMProvider {
        if Paths.findTool("claude") != nil { return .claude }
        if Paths.findTool("codex") != nil { return .codex }
        if Paths.findTool("agy") != nil { return .agy }
        return .none
    }

    static var provider: LLMProvider {
        #if DEBUG
        if let debugProvider { return debugProvider }
        #endif
        return chosenProvider ?? detectedProvider
    }

    /// 还没选过整理工具、也找不到 CLI：界面说「还没设置整理工具」，不说「不整理」（R35.2）
    static var needsProviderSetup: Bool {
        #if DEBUG
        if debugProvider != nil { return false }
        #endif
        return chosenProvider == nil && provider == .none
    }
    static var model: String {
        #if DEBUG
        if let debugModel { return debugModel }
        #endif
        return d.string(forKey: provider.modelKey) ?? ""
    }
    static var thinkingEffort: ThinkingEffort {
        #if DEBUG
        if let debugThinkingEffort {
            return provider.supportedThinkingEfforts.contains(debugThinkingEffort) ? debugThinkingEffort : .auto
        }
        #endif
        let raw = d.string(forKey: provider.thinkingEffortKey) ?? ""
        guard let effort = ThinkingEffort(rawValue: raw),
              provider.supportedThinkingEfforts.contains(effort) else { return .auto }
        return effort
    }
    static var autoSummarize: Bool { flag(autoSummarizeKey, default: true) }
    static var mcpEnabled: Bool { flag(mcpEnabledKey, default: false) }
    static var mcpAccess: MCPAccess { MCPAccess(setting: d.string(forKey: mcpAccessKey)) }
    static var compressAudio: Bool { flag(compressAudioKey, default: true) }
    /// 本机只留最近几天的录音（R152）：7、30、90；0 是关（默认）
    static var localAudioDays: Int { max(0, d.integer(forKey: localAudioDaysKey)) }
    static var diarize: Bool { flag(diarizeKey, default: true) }
    /// 说话者识别的模型（design §61.2、R87）：standard（默认）、nemotron；不认得的值当 standard
    static var diarizationModel: Diarizer.Model { Diarizer.Model(rawValue: d.string(forKey: diarizationModelKey) ?? "") ?? .standard }
    /// 在线会议的麦克风、电脑声音分开转录（design §17.3）；还在评估，设置里没有开关，测试时用 defaults 打开
    static var splitChannels: Bool { flag(splitChannelsKey, default: false) }
    /// 录「麦克风＋电脑声音」的会议，转录前消除喇叭的回音（design §97、R123）
    static var echoCancellation: Bool { flag(echoCancellationKey, default: true) }
    /// 转录完先找出可能听错的字（design §17.4）；评估后默认打开（§17.6）
    static var correctTranscript: Bool { flag(correctTranscriptKey, default: true) }
    static var liveTranscription: Bool { flag(liveTranscriptionKey, default: true) }
    static var liveTranscriptionEngine: String { d.string(forKey: liveTranscriptionEngineKey) == "qwen" ? "qwen" : "system" }
    static var liveTranslation: Bool { flag(liveTranslationKey, default: false) }
    static func setLiveTranslation(_ on: Bool) {
        d.set(on, forKey: liveTranslationKey)
        d.set(true, forKey: liveTranslationAskedKey)
    }
    static var liveTranslationAsked: Bool { flag(liveTranslationAskedKey, default: false) }
    static var translationDisplay: TranslationDisplay { d.string(forKey: translationDisplayKey).flatMap(TranslationDisplay.init) ?? .translationFirst }
    static var subtitleWindow: Bool { flag(subtitleWindowKey, default: false) }
    static var subtitleFontSize: Double { d.object(forKey: subtitleFontSizeKey) == nil ? 22 : min(40, max(16, d.double(forKey: subtitleFontSizeKey))) }
    /// 录音开始后自动检测主要语言（design §18.8、R16）
    static var autoDetectLanguage: Bool { flag(autoDetectLanguageKey, default: true) }
    static var recordSource: String { d.string(forKey: recordSourceKey) ?? "mic" }
    static var inputDeviceUID: String { d.string(forKey: inputDeviceKey) ?? "" }
    static var defaultTemplate: String { d.string(forKey: defaultTemplateKey) ?? "general" }
    static var globalHotKey: Bool { flag(globalHotKeyKey, default: true) }
    /// 记住说话者的声音，之后的会议自动带入名字（design §21.4、R19.3）
    static var voiceprints: Bool { flag(voiceprintsKey, default: true) }
    /// 在屏幕上方显示录音岛（design §57、R81.8）
    static var recordingIsland: Bool { flag(recordingIslandKey, default: true) }
    static var autoStopOnMeetingEnd: Bool { flag(autoStopOnMeetingEndKey, default: true) }
    /// 会议结束后倒数几秒自动停止（R95）；DEBUG 可以用 -meetingEndCountdownSeconds 改短
    static var meetingEndCountdown: Int {
        #if DEBUG
        let seconds = UserDefaults.standard.integer(forKey: "meetingEndCountdownSeconds")
        if seconds > 0 { return seconds }
        #endif
        return 60
    }
    /// 分享画面时藏起拾音的窗口（design §53、R77）
    static var hideFromScreenSharing: Bool { flag(hideFromScreenSharingKey, default: false) }
    /// 在 Dock 显示拾音（design §113、R141）
    static var showDockIcon: Bool { flag(showDockIconKey, default: true) }
    /// 录音中按 ⌃⌥⌘B 标记重点（design §21.10、R19.5）
    static var bookmarkHotKey: Bool { flag(bookmarkHotKeyKey, default: true) }
    /// 录音中按 ⌃⌥⌘S 截屏（R109.1、design §83.2）
    static var screenshotHotKey: Bool { flag(screenshotHotKeyKey, default: true) }
    static var subtitleHotKey: Bool { flag(subtitleHotKeyKey, default: true) }
    static var micHotKey: Bool { flag(micHotKeyKey, default: true) }
    static var micPausedAtStart: Bool { flag(micPausedAtStartKey, default: false) }
    /// 从网址导入：同意了现在这一版的使用说明才能用（R156.3）
    static var mediaImportConsented: Bool { d.integer(forKey: mediaImportConsentKey) >= MediaImport.consentVersion }
    static var mediaImportConsentDate: Date? { d.object(forKey: mediaImportConsentAtKey) as? Date }
    static func setMediaImportConsent(_ agreed: Bool) {
        if agreed {
            d.set(MediaImport.consentVersion, forKey: mediaImportConsentKey)
            d.set(Date(), forKey: mediaImportConsentAtKey)
        } else {
            d.removeObject(forKey: mediaImportConsentKey)
            d.removeObject(forKey: mediaImportConsentAtKey)
        }
    }
    /// OpenAI 兼容 API 整理时附上会议中的画面（design §83.5），默认关
    static var compatibleSendsImages: Bool { flag(compatibleSendsImagesKey, default: false) }
    /// 很久没人说话时提醒，30 分钟后自动停止（design §35、R48.5）
    static var idleStop: Bool { flag(idleStopKey, default: true) }
    /// 正式转录用 macOS 内置识别（design §6.2.1）
    static var useSystemTranscriber: Bool { d.string(forKey: transcriptionEngineKey) == "system" }
    /// 正式转录引擎（design §32.6）：breeze（默认，联发科）、qwen（阿里巴巴，可选）、system；不认得的值当 breeze
    static var transcriptionEngine: String {
        let value = d.string(forKey: transcriptionEngineKey) ?? ""
        return ["breeze", "qwen", "system", "server"].contains(value) ? value : "breeze"
    }
    /// 模型的下载来源（design §132.1、R157）：没有值、不认得的值都是官方的 Hugging Face
    static var modelSource: ModelSource { ModelSource(setting: d.string(forKey: modelSourceKey)) }
    /// 正式转录用企业服务器（design §36.3、R50.1）：选了而且登录过（登录失效也算，工作停着等重新登录）；公司关掉服务器转录时照本机（R50.9）
    @MainActor static var usesEnterpriseTranscription: Bool {
        transcriptionEngine == "server" && EnterpriseServer.shared.transcribes
    }
    /// 本 fork 的中文和粤语统一使用大陆简体，与转录语言档保持一致。
    static func simplifiedChinese(for language: MeetingLanguage) -> Bool {
        language.profile.transcription.simplified == true
    }
    static func script(_ text: String, for language: MeetingLanguage) -> String {
        language.outputScript(text)
    }
    /// 新会议的会议语言（design §16.3）；没设置时跟着界面语言
    static var defaultMeetingLanguage: MeetingLanguage {
        MeetingLanguage(rawValue: d.string(forKey: defaultMeetingLanguageKey) ?? "") ?? .systemDefault
    }
}
