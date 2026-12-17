import SwiftUI
import UniformTypeIdentifiers

// MARK: 说话者、词汇表（各自一页，R108）

/// 说话者（design §21.4、R19.3）：记住说话者的声音，之后的会议自动带入名字；认识的人可以改名、删除。
/// 是 Form 的一个 Section 的内容（R44.5）：认识的人一人一列，不用 List
struct SpeakerSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.voiceprintsKey) private var voiceprints = true
    /// 重命名用同侧栏人物的弹窗（R160.8）
    @State private var renameTarget: RenameTarget?

    var body: some View {
        Toggle("记住说话者的声音，之后的会议自动带入名字", isOn: $voiceprints)
        Text("替说话者取名时，拾音会记下这个人的声音特征。之后的会议认出同一个人，就自动带入名字并标「自动」，不对可以改。声音特征只存在这台 Mac 的数据库，不会上传，也不会放进导出的 .shiyin 封包。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        MyVoiceRow()
        HStack {
            Text("认识的人").font(.headline)
            Spacer()
            Button("全部删除…") {
                // 拾音样式的确认（R160.1）
                AppDialog.present(ConfirmRequest(id: "deleteAllPeople", title: String(localized: "删除所有认识的人的声音特征？"),
                                                 message: String(localized: "已经带入的名字会留着，之后的会议不会再自动带入。"),
                                                 confirmTitle: String(localized: "全部删除")) { model.deleteAllPeople() })
            }
            .disabled(model.people.isEmpty)
            .help(model.people.isEmpty ? String(localized: "还没有认识的人") : "")
        }
        // 挂在一定会出现的这一列：原本挂在下面的 ForEach 上，名单是空的时候 ForEach 没有任何一列、onAppear 不会跑，
        // 名单就永远读不进来，一直显示「还没有认识的人」（GitHub #40）
        .onAppear { model.reloadPeople() }
        // 同一列：挂在下面的 ForEach 上等于每一个人各挂一个弹窗
        .sheet(item: $renameTarget) { RenameSheet(target: $0).onDisappear { model.reloadPeople() } }
        if model.people.isEmpty {
            Text("还没有认识的人。在逐字稿点「说话者 1」改成名字，拾音就会记住这个人。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(model.people) { person in
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    // 录过「我的声音」的人（design §56.3、R80.4）
                    Text(person.enrolledAt != nil ? String(localized: "\(person.name)（我）") : person.name)
                    Text(detailLine(person)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("重命名…") { renameTarget = .person(person.id) }.buttonStyle(.link)
                Button { confirmRemove(person) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("移除「\(person.name)」（会议里的名字留着）")
                    .accessibilityLabel(Text("移除「\(person.name)」"))
            }
            .contextMenu {
                Button("重命名…") { renameTarget = .person(person.id) }
                Divider()
                Button("移除这个人…", role: .destructive) { confirmRemove(person) }
            }
        }
        // 人物页（R85.5）
        if !model.people.isEmpty {
            Text("也可以在侧栏的「人物」管理").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// 移除一个人（R100：会丢声音特征，要确认；同人物页、R160.1 拾音样式）
    private func confirmRemove(_ person: PersonSummary) {
        AppDialog.present(ConfirmRequest(id: "removePerson:\(person.id)", title: String(localized: "移除「\(person.name)」？"),
                                         message: String(localized: "会从「人物」拿掉，也会删掉他的声音特征。会议里已经带入的名字会留着，之后的会议不会再自动认出他。"),
                                         confirmTitle: String(localized: "移除")) { model.deletePerson(person.id) })
    }

    private func detailLine(_ person: PersonSummary) -> String {
        let prints = String(localized: "\(person.voiceprintCount) 份声音特征")
        guard let title = person.lastMeetingTitle, let date = person.lastMeetingDate else { return prints }
        return String(localized: "\(prints)・最近：\(date) \(title)")
    }
}

/// 我的聲音（design §56.3、R80）：錄一段自己的聲音，第一場會議就認得自己
struct MyVoiceRow: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.voiceprintsKey) private var voiceprints = true
    @State private var showingSheet = false

    var body: some View {
        let me = model.people.first { $0.enrolledAt != nil }
        let recording = model.recorder.isRecording
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("我的聲音")
                Group {
                    if let me, let at = me.enrolledAt {
                        Text("\(me.name)・已錄（\(String(at.prefix(10)))）")
                    } else if !voiceprints {
                        Text("先打開上面的「記住說話者的聲音」")
                    } else if recording {
                        Text("錄音中不能錄（麥克風在用）")
                    } else {
                        Text("錄一段你自己的聲音，第一場會議就認得你。")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if me != nil {
                Button("重录…") { showingSheet = true }.disabled(!voiceprints || recording)
                // 会丢资料：红字、先确认（R160.4）
                Button("删除…") {
                    AppDialog.present(ConfirmRequest(id: "deleteEnrollment", title: String(localized: "删除我的声音？"),
                                                     message: String(localized: "只删这份声音特征，会议里的名字照旧；之后要重录，拾音才能在第一场会议就认得你。"),
                                                     confirmTitle: String(localized: "删除")) { model.deleteEnrollment() })
                }
                .buttonStyle(.link)
                .foregroundStyle(.red)
                .help("只删这份声音特征，会议里的名字照旧")
            } else {
                Button("錄一段我的聲音…") { showingSheet = true }.disabled(!voiceprints || recording)
            }
        }
        .sheet(isPresented: $showingSheet) { VoiceEnrollmentSheet() }
        // 人物页的「录一段我的声音…」（R160.10）
        .onChange(of: model.requestEnrollVoice, initial: true) { _, requested in
            guard requested else { return }
            model.requestEnrollVoice = false
            if voiceprints && !model.recorder.isRecording { showingSheet = true }
        }
        #if DEBUG
        .onChange(of: model.debugSettingsAction) { _, action in
            if action?.first == "enrollsheet" { model.debugSettingsAction = nil; showingSheet = true }
        }
        #endif
    }
}

/// 錄「我的聲音」的視窗（design §56.3）：名字、要唸的文字、音量、秒數
struct VoiceEnrollmentSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var enrollment = VoiceEnrollment()
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("錄一段我的聲音").font(.title3.bold())
            Text("按「開始」，用平常開會說話的音量唸下面這段（約 20～30 秒），唸完按「完成」。拾音只用這段聲音算出你的聲音特徵，算完就刪掉錄音。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("名字")
                TextField("名字", text: $name).textFieldStyle(.roundedBorder)
            }
            Text(VoiceEnrollment.passage)
                .font(.title3)
                .lineSpacing(6)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                LevelMeter { [enrollment] in enrollment.level }
                Text(status).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            if enrollment.micSilent {
                Text("麥克風沒有收到聲音：可能被靜音、被其他 app 佔用，或選錯了麥克風。")
                    .font(.callout).foregroundStyle(Color.signal).fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(let message) = enrollment.phase {
                Text(message).font(.callout).foregroundStyle(Color.signal).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { enrollment.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                switch enrollment.phase {
                case .recording:
                    Button("完成") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!enrollment.canFinish || name.trimmingCharacters(in: .whitespaces).isEmpty)
                case .computing:
                    ProgressView().controlSize(.small)
                case .idle, .failed:
                    Button(enrollment.seconds > 0 ? "重新開始" : "開始") { enrollment.start() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { name = model.enrollmentDefaultName }
        .onDisappear { enrollment.cancel() }
    }

    private var status: String {
        switch enrollment.phase {
        case .recording:
            return String(localized: "已錄 \(Int(enrollment.seconds)) 秒・有聲音的部分 \(Int(enrollment.voicedSeconds)) 秒（要 10 秒以上）")
        case .computing:
            return String(localized: "正在算聲音特徵…第一次要先下載說話者辨識的模型")
        default:
            return ""
        }
    }

    private func save() {
        Task {
            if await enrollment.finish(name: name, model: model) { dismiss() }
        }
    }
}
