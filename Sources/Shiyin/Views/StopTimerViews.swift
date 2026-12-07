import SwiftUI

// 定时停止的菜单和弹窗（design §84、R110；从 RecordingView.swift 分出来，2026-12-01）

/// 定时停止的菜单内容：「文件」菜单、菜单列的小窗口（系统菜单）；录音画面用同样内容的 `entries`（自己画的菜单）
struct StopTimerMenuItems: View {
    let model: AppModel
    /// 「指定时间…」要先打开主窗口（从菜单列、「文件」菜单）；录音画面本来就在主窗口里，不用（也不抢前景）
    var opensWindow = true

    var body: some View {
        let recorder = model.recorder
        if let stopAt = recorder.stopAt {
            Text("\(StopTimer.label(stopAt)) 自动停止录音")
            Divider()
        }
        ForEach(StopTimer.presets, id: \.minutes) { preset in
            Button(preset.title) { model.setStopTimer(minutes: preset.minutes) }
        }
        Button("指定时间…") {
            if opensWindow { model.openStopTimerSheet() } else { model.showStopTimerSheet = true }
        }
        if recorder.stopAt != nil {
            Divider()
            Button("取消定时停止") { model.setStopTimer(nil) }
        }
    }

    /// 同上的内容给自己画的菜单（录音画面，R105.5）
    @MainActor
    static func entries(_ model: AppModel, opensWindow: Bool) -> [MenuEntry] {
        var items: [MenuEntry] = []
        if let stopAt = model.recorder.stopAt {
            items += [.header(String(localized: "\(StopTimer.label(stopAt)) 自动停止录音")), .divider]
        }
        items += StopTimer.presets.map { preset in .action(preset.title) { model.setStopTimer(minutes: preset.minutes) } }
        items.append(.action(String(localized: "指定时间…"), icon: "clock") {
            if opensWindow { model.openStopTimerSheet() } else { model.showStopTimerSheet = true }
        })
        if model.recorder.stopAt != nil {
            items += [.divider, .action(String(localized: "取消定时停止"), icon: "xmark.circle") { model.setStopTimer(nil) }]
        }
        return items
    }
}

/// 录音画面计时旁边的菜单：没设置时写「定时停止」，设置了写「15:30 停止」；放不下时只留图标（说明在滑过提示）
struct StopTimerMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ViewThatFits(in: .horizontal) {
            menu.labelStyle(.titleAndIcon)
            menu.labelStyle(.iconOnly)
        }
    }

    private var menu: some View {
        let stopAt = model.recorder.stopAt
        let help = stopAt.map { String(localized: "\(StopTimer.label($0)) 自动停止录音（还有 \(StopTimer.remaining($0))），点一下可以改或取消") }
            ?? String(localized: "时间到自动停止录音并转录")
        return FloatingMenuDropdown(name: String(localized: "定时停止"), help: help,
                                    entries: { [model] in StopTimerMenuItems.entries(model, opensWindow: false) }) {
            Label {
                if let stopAt { Text("\(StopTimer.label(stopAt)) 停止") } else { Text("定时停止") }
            } icon: {
                Image(systemName: "timer")
            }
        }
        .accessibilityLabel(stopAt.map { String(localized: "\(StopTimer.label($0)) 自动停止录音") } ?? String(localized: "定时停止"))
    }
}

/// 「指定时间…」：输入几点几分（共用的弹窗，design §80）
struct StopTimerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        let time = StopTimer.parse(text)
        VStack(alignment: .leading, spacing: 18) {
            // 说明行写还有多久，跟着时间走
            TimelineView(.periodic(from: .now, by: 1)) { context in
                SheetHeader(title: String(localized: "定时停止录音"), subtitle: hint(time, now: context.date))
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "停止的时间"))
                SheetTextField(placeholder: "15:30", text: $text, focusOnAppear: true) { if let time { save(time) } }
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                // 「设置」在别处是名词（Settings），这里是动词
                Button(MeetingLanguage.ui(zh: "设置", en: "Set")) { if let time { save(time) } }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(time == nil)
            }
        }
        .sheetChrome()
        .onAppear { text = model.recorder.stopAt.map { StopTimer.clock($0) } ?? StopTimer.defaultTime() }
        // 弹窗开着时录音停了（按了停止、时间到）：不用设了
        .onChange(of: model.recorder.isRecording) { _, recording in if !recording { dismiss() } }
    }

    /// 说明行：几点停、还有多久；格式不对时说要怎么写
    private func hint(_ time: (hour: Int, minute: Int)?, now: Date) -> String {
        guard let time else {
            return text.trimmingCharacters(in: .whitespaces).isEmpty
                ? String(localized: "输入几点几分，到时间自动停止录音并转录。") : String(localized: "请输入像 15:30 的时间。")
        }
        let date = StopTimer.next(hour: time.hour, minute: time.minute, after: now)
        let clock = StopTimer.clock(date), remaining = StopTimer.remaining(date, now: now)
        return Calendar.current.isDate(date, inSameDayAs: now)
            ? String(localized: "今天 \(clock) 自动停止录音并转录（\(remaining)后）。")
            : String(localized: "明天 \(clock) 自动停止录音并转录（\(remaining)后）。")
    }

    private func save(_ time: (hour: Int, minute: Int)) {
        model.setStopTimer(StopTimer.next(hour: time.hour, minute: time.minute, after: Date()))
        dismiss()
    }
}
