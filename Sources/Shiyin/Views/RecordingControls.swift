import SwiftUI
import UniformTypeIdentifiers

// 侧栏下方的录音按钮和麦克风选项（从 MainWindow.swift 分出来，2026-12-01）

/// 工具列的录音按钮（R1）：可以选录音来源
struct RecordingControls: View {
    static func sourceLabel(_ source: String) -> String {
        switch source {
        case "both": return String(localized: "麦克风＋电脑声音（在线会议）")
        case "system": return String(localized: "只录电脑声音")
        default: return String(localized: "只录麦克风")
        }
    }

    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.recordSourceKey) private var source = "mic"
    @AppStorage(AppSettings.defaultMeetingLanguageKey) private var language: MeetingLanguage = .systemDefault
    @AppStorage(AppSettings.liveTranslationKey) private var translating = false
    @AppStorage(AppSettings.inputDeviceKey) private var device = ""

    var body: some View {
        if model.recorder.isRecording {
            // 侧边栏上方的空间很窄，只放「● 经过时间」和停止，避免整组被收进工具列的「>>」
            HStack(spacing: 4) {
                Button {
                    if let id = model.recorder.meetingId { model.reveal(id) }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(model.recorder.isPaused ? Color.secondary : .red).frame(width: 8, height: 8)
                        RecorderClock(recorder: model.recorder)
                    }
                }
                .help(model.recorder.isPaused ? "已暂停，点一下打开录音中的会议" : "录音中，点一下打开这场会议")
                .accessibilityLabel(model.recorder.isPaused ? "已暂停" : "录音中")
                Button { model.recorder.stop() } label: { Label("停止", systemImage: "stop.fill") }
                    .help("停止录音并开始转录（⌘R）")
            }
        } else {
            // 这两个选项是之后录音的设置，选完画面不会变，跳一个提示让人知道选到了。
            // 按钮和箭头分成两个控制项（A11Y1）：分割菜单（Menu 的 primaryAction）箭头那一半在辅助功能里没有名字，VoiceOver 读不出来
            ControlGroup {
                Button { model.startRecording() } label: {
                    Label(MeetingLanguage.ui(zh: "录音", en: "Record"), systemImage: "record.circle")
                }
                .help("开始录音（⌘R），用\(language.uiName)识别；点右边的箭头可以改录音来源和语言")
                Menu {
                    Picker("录音来源", selection: Binding(get: { source }, set: { value in
                        source = value
                        model.noticeMessage = String(localized: "之后的录音：\(Self.sourceLabel(value))")
                    })) {
                        ForEach(["mic", "both", "system"], id: \.self) { Text(Self.sourceLabel($0)).tag($0) }
                    }
                    .pickerStyle(.inline)
                    // 麦克风（R58.1、design §38.2）：跟设置页同一个设置
                    if source != "system" {
                        Picker("麦克风", selection: Binding(get: { device }, set: { model.switchMicrophone($0) })) {
                            MicrophoneOptions(saved: device)
                        }
                        .pickerStyle(.inline)
                    }
                    Picker("会议语言", selection: Binding(get: { language }, set: { value in
                        language = value
                        model.noticeMessage = String(localized: "之后的录音都用\(value.uiName)")
                    })) {
                        ForEach(MeetingLanguage.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.inline)
                    // 实时翻译（R132.1、design §106.4）：选的会议语言能翻时才有
                    if LiveTranslator.pair(for: language) != nil {
                        Toggle("实时翻译成\(LiveTranslator.targetName)", isOn: Binding(get: { translating }, set: { model.setTranslation($0) }))
                    }
                } label: {
                    Label("录音选项", systemImage: "chevron.down")
                }
                .menuIndicator(.hidden)
                .help("录音来源、麦克风、会议语言")
                .accessibilityLabel(Text("录音选项"))
            }
            .controlGroupStyle(.navigation)
            // 工具列的菜单建立一次就不会更新勾选，选项变了（含接上、拔掉麦克风）就换一个新的菜单
            .id("\(source)-\(language.rawValue)-\(device)-\(MicrophoneMonitor.shared.signature)")
        }
    }
}

/// 麦克风的选项（R58、design §38.2）：系统默认（写出现在是哪一支）、每一支麦克风；存的那支没接上时也列出来，勾选才看得到。
/// tag 是 UID，系统默认是空字符串
struct MicrophoneOptions: View {
    let saved: String

    var body: some View {
        let monitor = MicrophoneMonitor.shared
        if let name = monitor.defaultInput?.name {
            Text("系统默认（\(name)）").tag("")
        } else {
            Text("系统默认").tag("")
        }
        ForEach(monitor.inputs) { Text($0.name).tag($0.uid) }
        if !saved.isEmpty && !monitor.inputs.contains(where: { $0.uid == saved }) {
            Text("之前选的麦克风（没有接上，会用系统默认）").tag(saved)
        }
    }
}
