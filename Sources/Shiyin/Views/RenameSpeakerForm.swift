import SwiftUI

// 重命名说话者的弹窗、「用这段声音认得他」（从 TranscriptTab.swift 分出来，2026-12-01；R160.2 改成弹窗，2026-12-10）

/// 重命名说话者（R160.2、design §135.2）：页眉的名字、「+N」、逐字稿点名字、右键都打开这一个，样子同其他弹窗
struct RenameSpeakerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let idx: Int
    @State private var name = ""
    @State private var learn = true

    var body: some View {
        if let detail = model.detail {
            let current = detail.speakerName(idx) ?? ""
            let automatic = detail.speakerSources[idx] == "voiceprint"
            let voice = detail.speakerVoice[idx]
            let learnable = voice?.learnable == true && LearnVoiceToggle.shows(for: name)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            // 名字没改、只改了「用这段声音认得他」也要存（R130.2）
            let canSave = !trimmed.isEmpty && (trimmed != current || (learnable && learn != voice?.learn))
            let others = detail.speakers.keys.sorted().filter { $0 != idx }
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(title: String(localized: "重命名说话者"), subtitle: hint(automatic: automatic, learnable: learnable, empty: trimmed.isEmpty))
                VStack(alignment: .leading, spacing: 10) {
                    SheetTextField(placeholder: String(localized: "例如：小明"), text: $name, focusOnAppear: true) { if canSave { save(trimmed, learnable) } }
                    if learnable { LearnVoiceToggle(isOn: $learn) }
                    if let undo = detail.speakerUndoLabel {
                        Button("复原：\(undo)", systemImage: "arrow.uturn.backward") {
                            dismiss()
                            model.undoSpeakerEdit()
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .help("复原最近一次合并或改句子的说话者")
                    }
                }
                HStack(spacing: 10) {
                    if automatic {
                        Button("不是他") {
                            dismiss()
                            model.rejectVoiceprintMatch(idx)
                        }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                        .help("拾音认错人了：拿掉自动带入的名字，这段声音也不会再拿来认他")
                    }
                    if !others.isEmpty {
                        // 打开子菜单，不加「…」（R160.8）；自己画的菜单（R105.5）
                        MenuPillButton(title: String(localized: "合并到"), help: String(localized: "同一个人被分成两位时，把这位说的话全部算到另一位")) {
                            others.map { other in .action(detail.speakerName(other) ?? "", icon: "person") {
                                dismiss()
                                model.mergeSpeaker(idx, into: other)
                            } }
                        }
                    }
                    Spacer()
                    Button("取消") { dismiss() }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                        .keyboardShortcut(.cancelAction)
                    Button("保存") { save(trimmed, learnable) }
                        .buttonStyle(SheetPillButtonStyle(.primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
            .sheetChrome(width: 480)
            .onAppear {
                name = current
                learn = voice?.learn ?? true
            }
        }
    }

    private func hint(automatic: Bool, learnable: Bool, empty: Bool) -> String {
        if empty { return String(localized: "名字不能是空的。") }
        let usage = learnable ? String(localized: "整场逐字稿和之后的会议记录都会用这个名字。")
            : String(localized: "整场逐字稿和之后的会议记录都会用这个名字；拾音也会记住这个人的声音，之后的会议自动带入。")
        return automatic ? String(localized: "这个名字是拾音认出声音后自动带入的，不对的话直接改，或按「不是他」。") + usage : usage
    }

    private func save(_ trimmed: String, _ learnable: Bool) {
        dismiss()
        model.renameSpeaker(idx, to: trimmed, learnVoice: learnable ? learn : nil)
    }
}

/// 主窗口打开重命名说话者的弹窗（R160.2）：拆成自己的修饰器，主窗口那一串太长时 CI 的编译器类型检查会逾时
struct SpeakerRenameSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    private struct Target: Identifiable { let id: Int }

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { model.renamingSpeaker.map(Target.init) }, set: { model.renamingSpeaker = $0?.id })) {
            RenameSpeakerSheet(idx: $0.id)
        }
    }
}

/// 改名时的「用这段声音认得他」（R130.1、design §104.3）：默认勾；取消就只改名字、不记这段声音
struct LearnVoiceToggle: View {
    @Binding var isOn: Bool

    /// 声纹功能打开、名字不是空的或默认的「说话者 N」时才显示
    static func shows(for name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppSettings.voiceprints && !trimmed.isEmpty && !AppDatabase.isDefaultSpeakerName(trimmed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("用这段声音认得他", isOn: $isOn)
                .toggleStyle(.checkbox)
                .font(.callout)
            Text("之后的会议会自动认出他。这段声音混了别人或收音很差时取消勾选。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
        }
    }
}
