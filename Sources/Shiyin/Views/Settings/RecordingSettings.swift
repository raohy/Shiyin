import SwiftUI
import UniformTypeIdentifiers

// MARK: 录音与转录（R1、R4、R10.3；R44.5 分成四组）

struct RecordingSettings: View {
    /// 录音一页（录音来源、提醒与快捷键）、转录一页（转录、语言），同一份状态（R108）
    enum Part { case recording, transcription }
    let part: Part
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.transcriptionEngineKey) private var engine = "breeze"

    /// 正式转录引擎的说明；Breeze、Qwen3-ASR 后面接不跟着这个设置的语言
    private var engineDescription: String {
        switch engine {
        case "server":
            return EnterpriseServer.named(String(localized: "录音会送到 \(EnterpriseServer.shared.host)（公司的服务器）转录，转完就删；说话者识别和声纹在这台 Mac 上做，声纹不会送出。会参考词汇表。连不上时会等，也可以改在这台 Mac 转录。"),
                                          cloud: String(localized: "录音会送到拾音云端转录，转完就删，扣方案的云端转录分钟；说话者识别和声纹在这台 Mac 上做，声纹不会送出。会参考词汇表。连不上时会等，也可以改在这台 Mac 转录。"))
        case "system":
            return String(localized: "不用下载模型，速度快很多；但不参考词汇表，英文专有名词、人名比较容易错。")
        case "qwen":
            return String(localized: "会参考词汇表，多人会议的漏字和同音字比 Breeze 少、速度快三成；阿里巴巴开源的模型，全程在这台 Mac 上跑、不连网，输出是简体中文；需要下载约 2.5 GB 的模型。")
                + Self.otherEngines
        default:
            return String(localized: "会参考词汇表，中英夹杂、专有名词比较准；联发科开源的台湾模型，需要下载约 1.7 GB。") + Self.otherEngines
        }
    }

    /// 不跟着这个设置的语言（design §41.3）：「日文和韩文会议改用 Whisper large-v3-turbo（574 MB）。广东话会议一律用 Qwen3-ASR。」
    static var otherEngines: String {
        let space = MeetingLanguage.ui(zh: "", en: " ")
        var text = space + String(localized: "\(MeetingLanguage.uiNames(model: "turbo"))会议改用 Whisper large-v3-turbo（574 MB）。")
        let qwen = MeetingLanguage.uiNames(model: "qwen")
        if !qwen.isEmpty { text += space + String(localized: "\(qwen)会议一律用 Qwen3-ASR。") }
        return text
    }
    @AppStorage(AppSettings.defaultMeetingLanguageKey) private var meetingLanguage: MeetingLanguage = .systemDefault
    @AppStorage(AppSettings.recordSourceKey) private var source = "mic"
    @AppStorage(AppSettings.inputDeviceKey) private var device = ""
    @AppStorage(AppSettings.liveTranscriptionKey) private var live = true
    @AppStorage(AppSettings.liveTranscriptionEngineKey) private var liveEngine = "system"
    @AppStorage(AppSettings.liveTranslationKey) private var translating = false
    @AppStorage(AppSettings.translationDisplayKey) private var translationDisplay: TranslationDisplay = .translationFirst
    @AppStorage(AppSettings.autoDetectLanguageKey) private var autoDetect = true
    @AppStorage(AppSettings.diarizeKey) private var diarize = true
    @AppStorage(AppSettings.echoCancellationKey) private var echoCancellation = true
    @AppStorage(AppSettings.diarizationModelKey) private var diarizationModel = Diarizer.Model.standard.rawValue
    @AppStorage(AppSettings.globalHotKeyKey) private var hotKey = true
    @AppStorage(AppSettings.meetingDetectionKey) private var meetingDetection = true
    @AppStorage(AppSettings.autoStopOnMeetingEndKey) private var autoStopOnMeetingEnd = true
    @AppStorage(AppSettings.recordingIslandKey) private var recordingIsland = true
    @AppStorage(AppSettings.idleStopKey) private var idleStop = true
    @AppStorage(AppSettings.bookmarkHotKeyKey) private var bookmarkHotKey = true
    @AppStorage(AppSettings.screenshotHotKeyKey) private var screenshotHotKey = true
    @AppStorage(AppSettings.subtitleHotKeyKey) private var subtitleHotKey = true
    @AppStorage(AppSettings.micHotKeyKey) private var micHotKey = true
    @AppStorage(AppSettings.micPausedAtStartKey) private var micPausedAtStart = false
    @State private var mutedApps: [String] = []
    @State private var hotKeyFailed = false

    var body: some View {
        Form {
            if part == .recording { recordingSections } else { transcriptionSections }
        }
        .formStyle(.grouped)
        .onAppear {
            hotKeyFailed = hotKey && !GlobalHotKey.shared.isRegistered
            mutedApps = MeetingDetector.muted
        }
    }

    @ViewBuilder
    private var recordingSections: some View {
        Section("录音来源") {
            Picker("录音来源", selection: $source) {
                Text("只录麦克风").tag("mic")
                Text("麦克风＋电脑声音（在线会议）").tag("both")
                Text("只录电脑声音").tag("system")
            }
            Picker("麦克风", selection: $device) {
                MicrophoneOptions(saved: device)
            }
            .disabled(source == "system")
            // 一开始先暂停麦克风（R116.8、design §90.3）：默认的来源不是「麦克风＋电脑声音」也可以开（录音按钮旁可以换这一场的来源）
            Toggle("录「麦克风＋电脑声音」时，一开始先暂停麦克风", isOn: $micPausedAtStart)
            Text("大部分时间是别人说话时用：开始录音后只录电脑声音，要说话时按麦克风图标或 \(GlobalHotKey.micDisplay) 继续录麦克风。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // R58.6：其他换麦克风的地方、蓝牙耳机会把系统默认换掉
            Text("录音按钮旁的箭头、录音画面也可以换麦克风。蓝牙耳机连着时，系统默认可能会自动变成耳机的麦克风，现场会议请选这台 Mac 的麦克风。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("录在线会议时选「麦克风＋电脑声音」：你的声音和对方的声音会分别录在左右声道。第一次录电脑声音时，macOS 会询问「录制系统音频」的权限。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("麦克风权限设置") { Recorder.openPrivacySettings() }
                Button("系统录音权限设置") { Recorder.openPrivacySettings("Privacy_AudioCapture") }
            }
        }
        Section("提醒与快捷键") {
            // 检测在线会议（design §21.7、R19.4）
            Toggle("检测到在线会议时提醒录音", isOn: $meetingDetection)
            // 会议结束时倒数自动停止（design §69、R95）
            Toggle("会议结束时自动停止录音", isOn: $autoStopOnMeetingEnd)
                .disabled(!meetingDetection)
            // 录音岛（design §57、R81.8）
            Toggle("在屏幕上方显示录音岛", isOn: $recordingIsland)
            Text("录音中在屏幕上方正中间（有浏海的 Mac 接在浏海两侧）显示录音的时间和提醒，全屏幕开会、分享画面时也看得到，分享画面拍不到它。检测到在线会议时的「要开始录音吗？」也在这里。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Zoom、Teams、Webex、Google Meet（浏览器）等开始用麦克风、拾音没在录音时提醒你，不会自动开始录音。会议 app 停止用麦克风时倒数 60 秒，没按「继续录」就停止并转录；关掉「自动停止」时只问要不要停止。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(mutedApps, id: \.self) { bundle in
                HStack {
                    Text("不提醒：\(MeetingDetector.displayName(bundle))").font(.callout)
                    Spacer()
                    Button("恢复提醒") {
                        MeetingDetector.unmute(bundle)
                        mutedApps = MeetingDetector.muted
                    }
                    .buttonStyle(.link)
                }
            }
            // 忘了停止录音（design §35、R48.5）
            Toggle("很久没人说话时提醒，30 分钟后自动停止", isOn: $idleStop)
            Text("录音中 15 分钟没人说话时提醒你；再 15 分钟还是没人说话就自动停止，只转录到最后有人说话的地方，录音档完整保留。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("全域快捷键 \(GlobalHotKey.display)：在其他 app 里也能开始或停止录音", isOn: $hotKey)
                .onChange(of: hotKey) { _, enabled in
                    GlobalHotKey.shared.setEnabled(enabled)
                    hotKeyFailed = enabled && !GlobalHotKey.shared.isRegistered
                }
            if hotKeyFailed {
                Text("没办法注册 \(GlobalHotKey.display)，可能已经被其他 app 使用。")
                    .font(.caption).foregroundStyle(.red)
            }
            Toggle("录音中按 \(GlobalHotKey.bookmarkDisplay) 标记重点（在其他 app 里也能用）", isOn: $bookmarkHotKey)
                .onChange(of: bookmarkHotKey) { _, enabled in
                    GlobalHotKey.shared.setBookmarkEnabled(enabled && model.recorder.isRecording)
                }
            // 会议中的画面（R109.1、design §83.2）
            Toggle("录音中按 \(GlobalHotKey.screenshotDisplay) 截屏（在其他 app 里也能用）", isOn: $screenshotHotKey)
                .onChange(of: screenshotHotKey) { _, enabled in
                    GlobalHotKey.shared.setScreenshotEnabled(enabled && model.recorder.isRecording)
                }
            // 暂停麦克风（R116.6、design §90.1）
            Toggle("录音中按 \(GlobalHotKey.micDisplay) 暂停或继续录麦克风（在其他 app 里也能用）", isOn: $micHotKey)
                .onChange(of: micHotKey) { _, enabled in
                    GlobalHotKey.shared.setMicEnabled(enabled && model.recorder.isRecording)
                }
            // 字幕窗口（R132.7、design §106.5）
            Toggle("录音中按 \(GlobalHotKey.subtitleDisplay) 打开或收起字幕窗口（在其他 app 里也能用）", isOn: $subtitleHotKey)
                .onChange(of: subtitleHotKey) { _, enabled in
                    GlobalHotKey.shared.setSubtitleEnabled(enabled && model.recorder.isRecording)
                }
            if screenshotHotKey && model.recorder.isRecording && !GlobalHotKey.shared.isScreenshotRegistered {
                Text("这组按键被别的 app 占用了，可以用录音岛或录音画面上的「截屏」。")
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var transcriptionSections: some View {
        Section("转录") {
            // 正式转录引擎（R4.1、design §6.2.1、D11；Qwen3-ASR 见 §32.6）
            // 存着 server、公司却不提供转录时（R50.9，只有启动参数这种情况）：显示实际会用的 Breeze
            Picker("正式转录", selection: Binding(get: { engine == "server" && !EnterpriseServer.shared.transcribes ? "breeze" : engine },
                                               set: { engine = $0 })) {
                // 企业服务器（R50.1）：登录过、公司没有关掉服务器转录（R50.9）才有
                if EnterpriseServer.shared.transcribes {
                    Text(EnterpriseServer.shared.displayName).tag("server")
                }
                Text("Breeze ASR 25（联发科，建议）").tag("breeze")
                Text("Qwen3-ASR 1.7B（阿里巴巴）").tag("qwen")
                Text("macOS 内置").tag("system")
            }
            .onChange(of: engine) { _, _ in
                model.runner.wake()
                model.refreshEnvironment()
            }
            Text(verbatim: engineDescription)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("转录时识别说话者", isOn: $diarize)
            // 说话者识别的模型（design §61.2、R87）
            Picker("说话者识别的模型", selection: $diarizationModel) {
                Text("标准").tag(Diarizer.Model.standard.rawValue)
                Text("Nemotron-3（实验性，英文会议比较准）").tag(Diarizer.Model.nemotron.rawValue)
            }
            .disabled(!diarize)
            .onChange(of: diarizationModel) { _, value in
                if value == Diarizer.Model.nemotron.rawValue { model.models.prepareNemotron() }
            }
            if diarizationModel == Diarizer.Model.nemotron.rawValue {
                Text("NVIDIA 的模型，最多分 8 人。英文会议的测试（AMI）中，没被插话的句子标对 77% → 90%；中文会议会分出比较多人，还在观察。超过 8 人的会议、模型还没下载好时用标准的。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // 喇叭的回音（design §97、R123）
            Toggle("转录前消除喇叭的回音", isOn: $echoCancellation)
            Text("录「麦克风＋电脑声音」时，用喇叭开会的话麦克风也会收到对方的声音。转录前先拿电脑声音把这些回音扣掉，对方说的话比较不会听错；戴耳机、没有回音时不会改动。录音档保留原本的声音。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("录音中显示实时逐字稿", isOn: $live)
            Picker("实时转录引擎", selection: $liveEngine) {
                Text("macOS 系统识别（低延迟）").tag("system")
                Text("Qwen3-ASR（上下文优先）").tag("qwen")
            }
            .disabled(!live || model.recorder.isRecording)
            .onChange(of: liveEngine) { _, value in
                if value == "qwen" {
                    for file in ModelStore.files(of: .qwen) { model.models.autoStart(file) }
                }
            }
            if liveEngine == "qwen" {
                Text("全程本机识别，参考词汇表，保留前一段音频与文字作为上下文。当前句子会持续修订，停顿后定稿；出字可能更慢，占用更多内存和 GPU。更改在下次录音生效。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.models.combinedState(.qwen) != .installed {
                    Text("请在「模型与空间」下载 Qwen3-ASR 模型和音频编码器（约 2.5 GB）。下载完成前无法使用 Qwen 实时逐字稿，录音仍可正常进行。")
                        .font(.caption).foregroundStyle(Color.signal).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("使用 macOS 系统语音识别，出字快、资源占用低；当前不参考词汇表。更改在下次录音生效。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("实时快稿保留原样；Qwen3-ASR 会另行复核约 18～30 秒的音频，供会中助手分析。两种实时引擎都需要已下载的 Qwen 模型才能复核；复核会额外使用本机 GPU，实际延迟取决于电脑速度。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section("语言") {
            // 会议语言（R12.4、design §16.3）
            Picker("默认会议语言", selection: $meetingLanguage) {
                ForEach(MeetingLanguage.allCases) { Text($0.name).tag($0) }
            }
            Text("新的录音和导入默认用这个语言转录、整理会议记录；录音菜单、导入时和会议页都可以改。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("自动检测会议语言", isOn: $autoDetect)
                .onChange(of: autoDetect) { _, on in if on { model.models.autoStart(.languageDetection) } }
            if autoDetect && !model.models.isInstalled(.languageDetection) {
                // 模型没下载好（下载失败、暂停）就不会检测，要让人知道
                HStack {
                    Text(model.models.state(.languageDetection).isBusy ? "正在下载语言检测模型…" : "语言检测模型还没下载，下载好之前录音不会自动检测")
                        .font(.caption).foregroundStyle(Color.signal)
                    Spacer()
                    if !model.models.state(.languageDetection).isBusy {
                        Button("下载") { model.models.start(.languageDetection) }.controlSize(.small)
                    }
                }
            }
            Text("开始录音后听约 10 秒，判断是哪一种语言（\(MeetingLanguage.uiNames(MeetingLanguage.detectable))）；跟会议语言不同而且有把握时会自动切换，录音画面可以改回来。需要 60 MB 的语言检测模型。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        // 翻译（R132、design §106.2）：同录音画面、会议页的「翻译」菜单
        Section(MeetingLanguage.ui(zh: "翻译", en: "Translation")) {
            Toggle("外语会议翻译成\(LiveTranslator.targetName)", isOn: Binding(get: { translating }, set: { model.setTranslation($0) }))
            Picker("显示方式", selection: $translationDisplay) {
                ForEach(TranslationDisplay.allCases) { Text($0.label).tag($0) }
            }
            Text("会议语言跟界面语言不同时，录音中的实时逐字稿、字幕窗口和会议页的逐字稿都翻成\(LiveTranslator.targetName)。用这台 Mac 内置的翻译，不会送出去；粤语没有系统翻译。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
