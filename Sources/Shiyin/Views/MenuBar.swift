import SwiftUI

/// 菜单列图标：闲置、录音中、工作中三种状态（R13.1）
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    /// 录音岛的设置（R81.8）：录音中关掉时要马上显示时间，所以观察这个值（RecordingIsland.isEnabled 是直接读 UserDefaults，画面不会跟着变）
    @AppStorage(AppSettings.recordingIslandKey) private var recordingIsland = true
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        label
            .onAppear {
                // 菜单列图标一直存在，用它提供「重新打开主窗口」的方法
                let open = openWindow
                if model.openMainWindow == nil {
                    model.openMainWindow = {
                        open(id: "main")
                        NSApp.activate()
                    }
                }
            }
    }
}

extension MenuBarLabel {
    /// 录音中而且录音岛没在显示（关掉了、系统的动态岛，R81.11）时，图标旁边加经过的时间：在别的 app 里也看得到录了多久
    @ViewBuilder
    private var label: some View {
        if model.recorder.isRecording, !recordingIsland {
            HStack(spacing: 4) {
                Image(systemName: model.menuBarSymbol)
                Text(TimeFormat.string(Double(model.recorder.elapsedSeconds))).monospacedDigit()
            }
        } else {
            Image(systemName: model.menuBarSymbol)
        }
    }
}

/// 菜单内容（R13.2）
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            recording
            Divider()
            jobs
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Button("打开拾音") { model.openMainWindow?() }
                Button("使用说明") {
                    openWindow(id: "guide")
                    NSApp.activate()
                }
                Button("结束拾音") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 290, alignment: .leading)
        .tint(.celadon)
    }

    @ViewBuilder
    private var recording: some View {
        let recorder = model.recorder
        if recorder.isRecording {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle().fill(recorder.isPaused ? Color.secondary : .red).frame(width: 8, height: 8)
                    Text(recorder.isPaused ? "已暂停" : "录音中")
                    RecorderClock(recorder: recorder).foregroundStyle(.secondary)
                    Spacer()
                    Button(recorder.isPaused ? "继续" : "暂停") { recorder.isPaused ? recorder.resume() : recorder.pause() }
                    Button("停止") { recorder.stop() }
                }
                // 定时停止（design §84、R110）
                Menu {
                    StopTimerMenuItems(model: model)
                } label: {
                    Label {
                        if let stopAt = recorder.stopAt { Text("\(StopTimer.label(stopAt)) 自动停止录音") } else { Text("定时停止") }
                    } icon: {
                        Image(systemName: "timer")
                    }
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .fixedSize()
                // 字幕窗口（R132.7、design §106.5）
                Toggle("字幕窗口（\(GlobalHotKey.subtitleDisplay)）", isOn: Binding(get: { model.subtitlesVisible }, set: { model.setSubtitles($0) }))
                    .controlSize(.small)
                if recorder.hasMic {
                    if recorder.micPaused {
                        Label("麦克风已暂停", systemImage: "mic.slash").font(.caption).foregroundStyle(.secondary)
                    } else {
                        RecorderMeter(recorder: recorder, system: false, segments: 24)
                    }
                    HStack(spacing: 8) {
                        // 正在用哪一支麦克风（design §38.3）
                        if let device = recorder.micDevice {
                            Text("麦克风：\(device.name)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        // 单独暂停麦克风、电脑声音照录（design §90、R116）
                        if recorder.canPauseMic {
                            Button(recorder.micPaused ? "继续录麦克风" : "暂停麦克风") { recorder.setMicPaused(!recorder.micPaused) }
                                .controlSize(.small)
                                .help(recorder.micPaused ? "继续录麦克风" : "暂停麦克风：只录电脑声音。用喇叭开会时避免录到回音，同一个房间的人说话也不会录到")
                        }
                    }
                }
                if recorder.hasSystem { RecorderMeter(recorder: recorder, system: true, segments: 24) }
                if recorder.idlePrompt {
                    // 忘了停止录音（R48.1）：同录音画面
                    VStack(alignment: .leading, spacing: 6) {
                        Label("好像没人在说话了，要停止录音吗？", systemImage: "moon.zzz")
                            .font(.caption)
                            .foregroundStyle(Color.signal)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("继续录") { recorder.continueAfterIdle() }
                            Button("停止录音") { recorder.stop() }
                        }
                        .font(.caption)
                    }
                }
                if let countdown = recorder.stopCountdown {
                    // 定时停止的倒数（R110.3）：同录音画面
                    VStack(alignment: .leading, spacing: 6) {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Label(String(localized: "已到设置的时间，\(StopTimer.secondsLeft(countdown, now: context.date)) 秒后停止录音"),
                                  systemImage: "timer")
                        }
                        .font(.caption)
                        .foregroundStyle(Color.signal)
                        HStack {
                            Button("继续录") { model.continueAfterStopTimer() }
                            Button("停止并转录") { recorder.stop() }
                        }
                        .font(.caption)
                    }
                }
                if let hint = recorder.micHint {
                    // 用蓝牙耳机的麦克风录现场会议（design §38.4）：同录音画面
                    VStack(alignment: .leading, spacing: 6) {
                        Label(hint.text, systemImage: "headphones")
                            .font(.caption)
                            .foregroundStyle(Color.signal)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            if let builtIn = hint.builtIn {
                                Button("改用 \(builtIn.name)") { model.switchMicrophone(builtIn.uid) }
                            }
                            Button("知道了") { recorder.dismissMicHint() }
                        }
                        .font(.caption)
                    }
                }
                if let hint = recorder.levelHint {
                    // 收音提醒（R42.2）：跟录音画面同一句，「知道了」这场不再提示
                    VStack(alignment: .leading, spacing: 6) {
                        Label(recorder.text(for: hint), systemImage: hint.symbol)
                            .font(.caption)
                            .foregroundStyle(Color.signal)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            if hint == .systemDenied {
                                Button("打开系统设置") { Recorder.openPrivacySettings("Privacy_AudioCapture") }
                            }
                            Button("知道了") { recorder.dismissLevelHint() }
                        }
                        .font(.caption)
                    }
                }
                if !recorder.volatileText.isEmpty || !recorder.liveLines.isEmpty {
                    Text(recorder.volatileText.isEmpty ? recorder.liveLines.last?.text ?? "" : recorder.volatileText)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        } else {
            Button { model.startRecording() } label: {
                Label("开始录音", systemImage: "record.circle")
            }
        }
    }

    @ViewBuilder
    private var jobs: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let t = model.runner.running[.transcribe] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "\(t.job.kind == .compress ? String(localized: "压缩录音") : t.stage.isEmpty ? String(localized: "转录") : t.stage)中：\(title(t.job.meetingId))")).lineLimit(1)
                    if let p = t.progress {
                        ProgressView(value: p).tint(.signal)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            // 从网址导入的下载（自己的线，design §131.8）：同转录那一列
            if let d = model.runner.running[.download] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "\(d.stage.isEmpty ? MeetingLanguage.ui(zh: "下载", en: "Downloading") : d.stage)中：\(title(d.job.meetingId))")).lineLimit(1)
                    ProgressView(value: d.progress ?? 0).tint(.signal)
                }
            }
            // 整理线、辅助线（逐字稿校正）同时跑（design §21.2）
            ForEach([JobLane.llm, .assist], id: \.self) { lane in
                if let l = model.runner.running[lane] {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(llmStatus(l.job.kind, title(l.job.meetingId))).lineLimit(1)
                    }
                }
            }
            if model.queuedCount > 0 {
                Text("排队中 \(model.queuedCount) 项").foregroundStyle(.secondary)
            }
            if !model.runner.isBusy && model.queuedCount == 0 {
                Text("目前没有进行中的工作").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    /// 整理那条线正在做什么：整理、依回答修正、检查可能听错的字
    private func llmStatus(_ kind: JobKind, _ title: String) -> String {
        switch kind {
        case .revise: return String(localized: "依回答修正中：\(title)")
        case .correct: return String(localized: "检查可能听错的字：\(title)")
        case .nameSpeakers: return String(localized: "猜说话者：\(title)")
        default: return String(localized: "整理中：\(title)")
        }
    }

    private func title(_ meetingId: Int64) -> String {
        model.meetings.first { $0.id == meetingId }?.meeting.displayTitle ?? String(localized: "会议")
    }
}
