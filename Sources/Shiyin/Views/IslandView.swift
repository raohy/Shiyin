import AppKit
import SwiftUI

/// 录音岛的画面（design §57.1、§57.2）：黑底白字，接在浏海两侧（没有浏海时是菜单列下方的胶囊）。
/// 收起：红点、时间；提醒：展开成那一句和按钮；检测会议：要开始录音吗；滑过去：音量、最新一句、控制
struct IslandRoot: View {
    @Environment(AppModel.self) private var model
    let state: IslandState
    @State private var bookmarked = false
    @State private var captured = false
    @State private var leaveTask: Task<Void, Never>?

    /// 浏海、系统的动态岛两侧各放多宽（红点、时间）：IslandNotch.wing（浏海 64 pt；系统的动态岛默认缩放时 74 pt）
    private var wing: CGFloat { state.notch.wing }

    var body: some View {
        island
            .background(HoverTracker { inside in hoverChanged(inside) })
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { RecordingIsland.shared.contentSizeChanged($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.colorScheme, .dark)
            .font(.system(size: 13))
            // 展开、收起是同一个形状长大缩小（弹簧），下面的内容淡入淡出；减少动态效果时不动
            // （2026-12-12 用户：「放大缩小的动画可以丝滑一些」）
            .animation(RecordingIsland.reduceMotion ? nil : RecordingIsland.spring, value: mode)
    }

    private enum Mode: Equatable { case collapsed, prompt, hover, flash, hint }

    private var mode: Mode {
        let recorder = model.recorder
        if state.prompt != nil { return .prompt }
        if state.hover && recorder.isRecording { return .hover }
        if state.flash != nil && recorder.isRecording { return .flash }
        if state.hintExpanded && currentHint != nil { return .hint }
        return .collapsed
    }

    /// 一个形状、一个第一列；展开时下面多一块内容。形状的大小、圆角跟着动画变，第一列（红点、时间）不动
    private var island: some View {
        let notch = state.notch
        let mode = mode
        let expanded = mode != .collapsed
        return VStack(alignment: .leading, spacing: 0) {
            header(mode)
                // 有浏海时第一列置中：两翼要对着正中间的浏海（靠左的话右翼的时间会跑到浏海底下）
                .padding(.horizontal, !notch.hasNotch && expanded ? 16 : 0)
                .frame(maxWidth: expanded ? .infinity : nil, alignment: notch.hasNotch ? .center : .leading)
            if expanded {
                expandedBody(mode)
                    .padding(.horizontal, 18)
                    .padding(.top, notch.hasNotch ? 10 : 2)
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .frame(width: expanded ? max(420, notch.width + 2 * wing) : nil, alignment: .leading)
        .foregroundStyle(.white)
        // 系统的动态岛：上缘不贴屏幕，四个角都圆（D254）
        .background(IslandShape(radius: cornerRadius(expanded), flushTop: notch.hasNotch && !notch.systemIsland)
            .fill(.black.opacity(notch.hasNotch || expanded ? 1 : 0.9)))
        .overlay {
            // 没有浏海：菜单列下方的胶囊，细框
            if !notch.hasNotch { IslandShape(radius: cornerRadius(expanded), flushTop: false).stroke(.white.opacity(0.1)) }
        }
    }

    /// 收起时：浏海是下缘 10 pt 的圆角，系统的动态岛、没有浏海时是胶囊；展开时 20 pt
    private func cornerRadius(_ expanded: Bool) -> CGFloat {
        let notch = state.notch
        if expanded { return 20 }
        return notch.systemIsland || !notch.hasNotch ? notch.height / 2 : 10
    }

    @ViewBuilder
    private func header(_ mode: Mode) -> some View {
        if mode == .prompt {
            promptHeader
        } else if mode == .collapsed && !state.notch.hasNotch {
            // 没有浏海、收起：红点和时间放在一起的小胶囊
            HStack(spacing: 8) {
                statusDot
                elapsed
            }
            .padding(.horizontal, 12)
            .frame(height: state.notch.height)
        } else {
            // 触摸屏幕（系统的动态岛，R81.11、D254）：点第一列展开、收起；手指点完光标还停在岛上，没有滑进、滑出。
            // 收起、展开都是同一个第一列（不换 view，动画时红点、时间不会闪）
            recordingHeader.contentShape(Rectangle()).onTapGesture { toggleByTap() }
        }
    }

    @ViewBuilder
    private func expandedBody(_ mode: Mode) -> some View {
        switch mode {
        case .prompt: if let prompt = state.prompt { promptBody(prompt) }
        case .hover: controls
        case .flash: if let flash = state.flash { flashBody(flash) }
        case .hint: if let hint = currentHint { hintBody(hint) }
        case .collapsed: EmptyView()
        }
    }

    /// 浏海两侧：左边红点、右边时间；中间被浏海挡住的地方不放东西。没有浏海时放在一起
    @ViewBuilder
    private var recordingHeader: some View {
        let notch = state.notch
        if notch.systemIsland {
            // 红点靠左端、时间靠右端：系统的岛播放中变宽时盖的是中间；时间比翼长（1:02:05）时往内长
            HStack(spacing: 0) {
                statusDot.padding(.leading, 18).frame(width: wing, alignment: .leading)
                Color.clear.frame(width: notch.width)
                elapsed.fixedSize().padding(.trailing, 16).frame(width: wing, alignment: .trailing)
            }
            .frame(height: notch.height)
        } else if notch.hasNotch {
            HStack(spacing: 0) {
                statusDot.frame(width: wing)
                Color.clear.frame(width: notch.width)
                elapsed.frame(width: wing)
            }
            .frame(height: notch.height)
        } else {
            HStack(spacing: 8) {
                statusDot
                elapsed
                Spacer(minLength: 0)
            }
            .frame(height: 30)
        }
    }

    @ViewBuilder
    private var promptHeader: some View {
        let notch = state.notch
        // 定时停止的倒数（R110.3）用计时器的图标，会议 app 的提醒用声波
        let symbol = state.prompt.map { $0.prompt == nil } == true ? "timer" : "waveform"
        if notch.hasNotch {
            HStack(spacing: 0) {
                Image(systemName: symbol).foregroundStyle(Color.celadon).frame(width: wing)
                Color.clear.frame(width: notch.width)
                Color.clear.frame(width: wing)
            }
            .frame(height: notch.height)
        } else {
            HStack {
                Image(systemName: symbol).foregroundStyle(Color.celadon)
                Spacer(minLength: 0)
            }
            .frame(height: 30)
        }
    }

    /// 红点；暂停时是暂停的图标；有提醒（收回之后）是琥珀色的点
    @ViewBuilder
    private var statusDot: some View {
        let recorder = model.recorder
        if recorder.isPaused {
            Image(systemName: "pause.fill").font(.system(size: 10)).foregroundStyle(.white.opacity(0.8))
        } else {
            Circle()
                .fill(state.hintKey != nil ? Color.signal : Color.red)
                .frame(width: 8, height: 8)
        }
    }

    private var elapsed: some View {
        Text(TimeFormat.string(Double(model.recorder.elapsedSeconds)))
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
    }

    // MARK: 展开

    /// 滑过去（R81.5）：音量、最新一句实时逐字稿、有提醒时那一句，按钮
    private var controls: some View {
        let recorder = model.recorder
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                micStatus(recorder)
                if recorder.hasSystem {
                    HStack(spacing: 6) {
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
                        LevelMeter(segments: 12) { [recorder] in recorder.systemLevel }
                    }
                }
                Spacer(minLength: 0)
            }
            if let line = latestLine {
                Text(line).foregroundStyle(.secondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let stopAt = recorder.stopAt {
                // 定时停止（design §84、R110.2）
                Label("\(StopTimer.label(stopAt)) 自动停止录音", systemImage: "timer").foregroundStyle(.secondary)
            }
            if let hint = currentHint {
                Label(hint.text, systemImage: hint.symbol).foregroundStyle(Color.signal).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                // 提醒的按钮也放这里：展开的提醒一滑过去就换成这个画面，不放的话「知道了」「继续录」永远按不到
                hintButtons(hint)
            }
            // 按钮放不下时（加了「截屏」、英文比较长）：先让「暂停」「打开拾音」只留图标，再不够就只有「停止并转录」留字
            ViewThatFits(in: .horizontal) {
                controlButtons(iconOnly: [])
                controlButtons(iconOnly: [.pause, .open])
                controlButtons(iconOnly: [.pause, .bookmark, .screenshot, .open])
            }
        }
    }

    /// 麦克风的音量；麦克风＋电脑声音时整块是按钮，单独暂停、继续录麦克风（design §90、R116）
    @ViewBuilder
    private func micStatus(_ recorder: Recorder) -> some View {
        let status = HStack(spacing: 6) {
            Image(systemName: recorder.micPaused ? "mic.slash.fill" : "mic.fill").foregroundStyle(.secondary)
            if recorder.micPaused {
                Text("麦克风已暂停").foregroundStyle(.secondary)
            } else {
                LevelMeter(segments: 12) { [recorder] in recorder.micLevel }.allowsHitTesting(false)
            }
        }
        if recorder.canPauseMic {
            Button { recorder.setMicPaused(!recorder.micPaused) } label: { status.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(recorder.micPaused ? "继续录麦克风" : "暂停麦克风：只录电脑声音。用喇叭开会时避免录到回音，同一个房间的人说话也不会录到")
                .accessibilityLabel(recorder.micPaused ? "继续录麦克风" : "暂停麦克风")
        } else {
            status
        }
    }

    /// 截好的画面：缩略图和时间（design §83.2）
    private func flashBody(_ flash: IslandState.Flash) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: flash.image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 120, maxHeight: 68)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.15)))
            VStack(alignment: .leading, spacing: 3) {
                Label("已截屏", systemImage: "camera.viewfinder").font(.system(size: 13, weight: .semibold))
                Text("\(TimeFormat.string(flash.at)) 的画面，整理时会一起参考").foregroundStyle(.white.opacity(0.65))
            }
            Spacer(minLength: 0)
        }
    }

    private enum ControlButton { case pause, bookmark, screenshot, open }

    private func controlButtons(iconOnly: Set<ControlButton>) -> some View {
        let recorder = model.recorder
        return HStack(spacing: 8) {
            IslandButton(title: recorder.isPaused ? String(localized: "继续") : String(localized: "暂停"),
                         symbol: recorder.isPaused ? "play.fill" : "pause.fill", iconOnly: iconOnly.contains(.pause)) {
                recorder.isPaused ? recorder.resume() : recorder.pause()
            }
            IslandButton(title: bookmarked ? String(localized: "已标记") : String(localized: "标记重点"),
                         symbol: bookmarked ? "star.fill" : "star", iconOnly: iconOnly.contains(.bookmark)) {
                model.addBookmark(at: recorder.elapsed, meetingId: recorder.meetingId)
                bookmarked = true
                Task { try? await Task.sleep(for: .seconds(1.5)); bookmarked = false }
            }
            // 会议中的画面（R109.1）：岛本身不会被截进去
            IslandButton(title: captured ? String(localized: "已截屏") : String(localized: "截屏"),
                         symbol: captured ? "checkmark" : "camera.viewfinder", iconOnly: iconOnly.contains(.screenshot)) {
                model.captureScreen()
                captured = true
                Task { try? await Task.sleep(for: .seconds(1.5)); captured = false }
            }
            IslandButton(title: String(localized: "打开拾音"), symbol: "macwindow", iconOnly: iconOnly.contains(.open)) {
                if let id = recorder.meetingId { model.reveal(id) }
                NSApp.activate()
            }
            Spacer(minLength: 0)
            IslandButton(title: String(localized: "停止并转录"), symbol: "stop.fill", role: .destructive) { recorder.stop() }
        }
    }

    private func hintBody(_ hint: IslandHint) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(hint.text, systemImage: hint.symbol)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            hintButtons(hint)
        }
    }

    @ViewBuilder
    private func hintButtons(_ hint: IslandHint) -> some View {
        if !hint.buttons.isEmpty {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(Array(hint.buttons.enumerated()), id: \.offset) { _, button in
                    IslandButton(title: button.title, role: button.primary ? .primary : .normal, action: button.action)
                }
            }
        }
    }

    private func promptBody(_ prompt: IslandState.Prompt) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // 会议结束的倒数（R95）：每秒换成剩下的秒数
            if let deadline = prompt.deadline, let countdown = prompt.countdown {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(countdown(max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))))
                        .font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(prompt.message).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(Array(prompt.actions.enumerated()), id: \.offset) { index, action in
                    IslandButton(title: action.title, role: index == prompt.actions.count - 1 ? .primary : .normal, action: action.run)
                }
            }
        }
    }

    // MARK: 资料

    /// 最新一句实时逐字稿（还没定稿的优先）
    private var latestLine: String? {
        let recorder = model.recorder
        let text = recorder.volatileText.isEmpty ? recorder.liveLines.last?.text ?? "" : recorder.volatileText
        return text.isEmpty ? nil : text
    }

    /// 目前的提醒和它的按钮，跟录音画面的提示列同一句、同样的按钮（R81.2）
    private var currentHint: IslandHint? {
        let recorder = model.recorder
        guard recorder.isRecording else { return nil }
        if recorder.idlePrompt {
            return IslandHint(text: String(localized: "好像没人在说话了，要停止录音吗？再 15 分钟没人说话会自动停止。"), symbol: "moon.zzz", buttons: [
                .init(title: String(localized: "继续录"), primary: false) { recorder.continueAfterIdle() },
                .init(title: String(localized: "停止录音"), primary: true) { recorder.stop() },
            ])
        }
        if let problem = model.screenshotProblem {
            // 截不到图（design §83.2）
            switch problem {
            case .denied:
                // 按钮的顺序同收音提醒（打开系统设置、知道了）
                return IslandHint(text: String(localized: "要允许拾音「录制屏幕」才能截屏。"), symbol: "camera.viewfinder", buttons: [
                    .init(title: String(localized: "打开系统设置"), primary: true) { Recorder.openPrivacySettings("Privacy_ScreenCapture") },
                    .init(title: String(localized: "知道了"), primary: false) { model.screenshotProblem = nil },
                ])
            case .needsRelaunch:
                return IslandHint(text: String(localized: "刚允许的权限要重新打开拾音才会生效，录完这场再重新打开。"), symbol: "camera.viewfinder",
                                  buttons: [.init(title: String(localized: "知道了"), primary: false) { model.screenshotProblem = nil }])
            }
        }
        if let hint = recorder.micHint {
            var buttons: [IslandHint.Button] = []
            if let builtIn = hint.builtIn {
                buttons.append(.init(title: String(localized: "改用 \(builtIn.name)"), primary: true) { model.switchMicrophone(builtIn.uid) })
            }
            buttons.append(.init(title: String(localized: "知道了"), primary: false) { recorder.dismissMicHint() })
            return IslandHint(text: hint.text, symbol: "headphones", buttons: buttons)
        }
        if let hint = recorder.levelHint {
            var buttons: [IslandHint.Button] = []
            if hint == .systemDenied {
                buttons.append(.init(title: String(localized: "打开系统设置"), primary: true) { Recorder.openPrivacySettings("Privacy_AudioCapture") })
            }
            buttons.append(.init(title: String(localized: "知道了"), primary: false) { recorder.dismissLevelHint() })
            return IslandHint(text: recorder.text(for: hint), symbol: hint.symbol, buttons: buttons)
        }
        if let warning = recorder.deviceWarning {
            return IslandHint(text: warning, symbol: "arrow.triangle.2.circlepath", buttons: [])
        }
        return nil
    }

    /// 滑出去 0.3 秒后才收回（滑过边界不会闪）
    private func hoverChanged(_ inside: Bool) {
        leaveTask?.cancel()
        if inside {
            if !state.hover {
                // 窗口先放大再展开，形状从原本的位置往外长（RecordingIsland.expand）
                RecordingIsland.shared.expand { [state] in
                    state.hover = true
                }
            }
        } else {
            leaveTask = Task {
                try? await Task.sleep(for: .seconds(0.3))
                guard !Task.isCancelled else { return }
                state.hover = false
            }
        }
    }

    /// 点第一列（只有系统的动态岛的 Mac，也就是触摸屏幕；其他 Mac 点了照旧没反应）：收起时展开、展开时收起。
    /// 刚展开 0.6 秒内的点击是手指碰到时光标移过来、展开它的那一下，不算
    private func toggleByTap() {
        guard state.notch.systemIsland, model.recorder.isRecording else { return }
        if !state.hover {
            leaveTask?.cancel()
            RecordingIsland.shared.expand { [state] in state.hover = true }
        } else if Date().timeIntervalSince(state.hoverSince) > 0.6 {
            leaveTask?.cancel()
            state.hover = false
        }
    }
}

struct IslandHint {
    struct Button {
        var title: String
        var primary: Bool
        var action: () -> Void
    }

    var text: String
    var symbol: String
    var buttons: [Button]
}

/// 岛上的按钮：白色半透明的胶囊；主要的是青瓷绿，停止是红色
private struct IslandButton: View {
    enum Role { case normal, primary, destructive }
    let title: String
    var symbol: String?
    var role: Role = .normal
    /// 放不下时只留图标（滑过提示和 VoiceOver 照样是完整的字）
    var iconOnly = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11)) }
                if !iconOnly || symbol == nil { Text(title).lineLimit(1) }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, iconOnly ? 9 : 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(background))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(iconOnly ? title : "")
        .accessibilityLabel(Text(title))
    }

    private var background: Color {
        switch role {
        case .normal: return .white.opacity(0.14)
        case .primary: return Color(nsColor: .dynamic(light: 0x2D6A5D, dark: 0x2D6A5D))
        case .destructive: return Color(red: 0.75, green: 0.2, blue: 0.2)
        }
    }
}

/// 上缘贴着屏幕（接在浏海下面）时上面两个角是直角；没有浏海时四个角都是圆角
struct IslandShape: Shape {
    var radius: CGFloat
    var flushTop: Bool

    /// 展开、收起时圆角跟着大小一起动画
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(radius, rect.height / 2)
        return flushTop
            ? UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: radius, bottomTrailingRadius: radius,
                                     topTrailingRadius: 0, style: .continuous).path(in: rect)
            : RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}

/// 鼠标进出：拾音不在前面时也要收得到（.activeAlways），SwiftUI 的 onHover 在不是 key 的窗口上不一定收得到
private struct HoverTracker: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) { view.changed = changed }

    final class TrackingView: NSView {
        var changed: ((Bool) -> Void)?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
