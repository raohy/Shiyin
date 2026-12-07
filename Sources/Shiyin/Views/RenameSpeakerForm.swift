import SwiftUI

// 说话者改名的小窗口、「用这段声音认得他」（从 TranscriptTab.swift 分出来，2026-12-01）

struct RenameSpeakerForm: View {
    @Binding var name: String
    /// 名字是声纹自动带入的：多一个「不是他」（design §21.4）
    var automatic = false
    /// 「用这段声音认得他」（R130.1）；nil：这位说话者的声音不能拿来认人（太短、没有声纹），不显示
    var learnVoice: Binding<Bool>? = nil
    var onReject: (() -> Void)? = nil
    /// 「合并到…」（design §24.2）：其他说话者
    var mergeTargets: [(idx: Int, name: String)] = []
    var onMerge: ((Int) -> Void)? = nil
    /// 可以复原的说话者调整（R44.4）：有才显示「复原」
    var undoLabel: String? = nil
    var onUndo: (() -> Void)? = nil
    let onSave: () -> Void

    var body: some View {
        // 同弹窗的组件（R106、design §80），小窗口里小一号
        VStack(alignment: .leading, spacing: 12) {
            Text("说话者名字").font(.title3).fontWeight(.bold)
            SheetTextField(placeholder: String(localized: "例如：小明"), text: $name, focusOnAppear: true, onSubmit: onSave)
            if automatic {
                Text("这个名字是拾音认出声音后自动带入的。不对的话直接改名，或按「不是他」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let learnVoice, LearnVoiceToggle.shows(for: name) {
                Text("整场逐字稿和之后的会议记录都会用这个名字。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LearnVoiceToggle(isOn: learnVoice)
            } else {
                Text("整场逐字稿和之后的会议记录都会用这个名字；拾音也会记住这个人的声音，之后的会议自动带入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if automatic, let onReject {
                    Button("不是他", action: onReject).buttonStyle(SheetPillButtonStyle(.secondary))
                }
                if !mergeTargets.isEmpty, let onMerge {
                    // 自己画的菜单（R105.5），按钮照弹窗的次要按钮
                    MenuPillButton(title: String(localized: "合并到…"), help: String(localized: "同一个人被分成两位时，把这位说的话全部算到另一位")) { [mergeTargets] in
                        mergeTargets.map { target in .action(target.name, icon: "person") { onMerge(target.idx) } }
                    }
                }
                Spacer()
                Button("保存", action: onSave)
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
            }
            if let undoLabel, let onUndo {
                Button("复原：\(undoLabel)", systemImage: "arrow.uturn.backward", action: onUndo)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("复原最近一次合并或改句子的说话者")
            }
        }
        .padding(18)
        .frame(width: 320)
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
