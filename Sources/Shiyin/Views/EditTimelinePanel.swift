import AppKit
import SwiftUI

// 编辑会议的时间轴：波形、刻度、把手、标签（从 MeetingEditSheet.swift 分出来，2026-12-01）

/// 上面一列标签（开头、结尾、切点、合并进来的那场）、中间的时间轴、下面的刻度；放大时左右滚动
struct EditTimelinePanel: View {
    let editor: MeetingEditor
    var focused: FocusState<Bool>.Binding
    @State private var dragStart: Double?
    @State private var zoomBase: Double?
    @Environment(\.colorScheme) private var colorScheme

    static let trackHeight: CGFloat = 132

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 24) * editor.zoom
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: editor.zoom > 1.01) {
                    VStack(alignment: .leading, spacing: 4) {
                        EditLabelsRow(editor: editor, width: width)
                        track(width: width)
                        EditRuler(total: editor.total, width: width)
                    }
                    .frame(width: width)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .onChange(of: editor.zoom) { proxy.scrollTo("playhead", anchor: .center) }
                .onChange(of: Int(editor.playhead / max(1, editor.total / editor.zoom / 2))) {
                    if editor.isPlaying && editor.zoom > 1.01 { proxy.scrollTo("playhead", anchor: .center) }
                }
            }
        }
        .frame(height: (editor.mergedPart == nil ? 18 : 38) + 4 + Self.trackHeight + 4 + 16 + 16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.05)))
        .focusable()
        .focused(focused)
        .focusEffectDisabled()
        .onKeyPress(.space) { editor.togglePlay(); return .handled }
        .onKeyPress(.leftArrow, phases: [.down, .repeat]) { press in
            editor.seek(editor.playhead - (press.modifiers.contains(.shift) ? 10 : 1)); return .handled
        }
        .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in
            editor.seek(editor.playhead + (press.modifiers.contains(.shift) ? 10 : 1)); return .handled
        }
        // Delete 键走 onDeleteCommand（同侧栏）：onKeyPress(.delete) 对的是 U+0008，Mac 的 Delete 键送的是 U+007F，接不到
        .onDeleteCommand { editor.deleteSelection() }
        .gesture(MagnifyGesture()
            .onChanged { value in
                if zoomBase == nil { zoomBase = editor.zoom }
                editor.zoom = min(40, max(1, (zoomBase ?? 1) * value.magnification))
            }
            .onEnded { _ in zoomBase = nil })
        .accessibilityElement(children: .contain)
        .accessibilityLabel("编辑的时间轴")
    }

    private func time(_ x: CGFloat, _ width: CGFloat) -> Double {
        Double(min(max(0, x), width) / width) * editor.total
    }

    private func x(_ t: Double, _ width: CGFloat) -> CGFloat {
        editor.total > 0 ? CGFloat(t / editor.total) * width : 0
    }

    private func track(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            EditWaveform(editor: editor, width: width, dark: colorScheme == .dark)
                .frame(width: width, height: Self.trackHeight)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        focused.wrappedValue = true
                        if abs(value.translation.width) > 4 {
                            let a = time(value.startLocation.x, width), b = time(value.location.x, width)
                            editor.selection = min(a, b)...max(a, b)
                        }
                    }
                    .onEnded { value in
                        if abs(value.translation.width) <= 4 {
                            editor.selection = nil
                            editor.seek(time(value.location.x, width))
                            editor.revealPlayhead += 1
                        }
                    })
                .accessibilityElement()
                .accessibilityLabel("播放位置")
                .accessibilityValue("\(TimeFormat.string(editor.playhead))／\(TimeFormat.string(editor.total))")
                .accessibilityAdjustableAction { direction in
                    editor.seek(editor.playhead + (direction == .increment ? 10 : -10))
                }
            ForEach(editor.deleted, id: \.lowerBound) { range in
                restoreChip(range, width: width)
            }
            if let cut = editor.cut {
                Button { editor.toggleCut() } label: {
                    Image(systemName: "scissors")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.signal))
                }
                .buttonStyle(.plain)
                .help("切点 \(TimeFormat.string(cut))：按一下拿掉")
                .accessibilityLabel("切点 \(TimeFormat.string(cut))，按一下拿掉")
                .offset(x: x(cut, width) - 11, y: -6)
            }
            EditHandle(editor: editor, isStart: true, width: width)
                .offset(x: x(editor.start, width) - 4.5, y: -4)
            EditHandle(editor: editor, isStart: false, width: width)
                .offset(x: x(editor.end, width) - 4.5, y: -4)
            playhead(width: width)
        }
        .frame(width: width, height: Self.trackHeight, alignment: .topLeading)
        .coordinateSpace(.named("editTrack"))
    }

    private func restoreChip(_ range: ClosedRange<Double>, width: CGFloat) -> some View {
        let x0 = x(range.lowerBound, width), x1 = x(range.upperBound, width)
        let label = String(localized: "刪掉 \(TimeFormat.string(range.upperBound - range.lowerBound))・恢復")
        return Button { editor.restore(range) } label: {
            Group {
                if x1 - x0 >= 130 { Text(label) }
                else if x1 - x0 >= 56 {
                    HStack(spacing: 4) { Image(systemName: "arrow.uturn.backward"); Text("恢复") }
                } else { Image(systemName: "arrow.uturn.backward") }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(0.92)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.25)))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(String(localized: "删掉的段落 \(TimeFormat.string(range.lowerBound))–\(TimeFormat.string(range.upperBound))，按一下恢复"))
        .accessibilityLabel(String(localized: "删掉的段落 \(TimeFormat.string(range.lowerBound)) 到 \(TimeFormat.string(range.upperBound))，按一下恢复"))
        .frame(width: 0)
        .offset(x: (x0 + x1) / 2, y: 36)
    }

    private func playhead(width: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Rectangle().fill(Color.primary).frame(width: 2, height: Self.trackHeight - 8)
            Circle().fill(Color.primary).frame(width: 10, height: 10).offset(y: -4)
        }
        .frame(width: 10)
        .offset(x: x(editor.playhead, width) - 5, y: -2)
        .allowsHitTesting(false)
        .id("playhead")
        .accessibilityHidden(true)
    }
}

/// 开头、结尾的把手：拖动、焦点在把手上时 ← → 微调（⇧ 一秒），VoiceOver 念时间（R107.9）
private struct EditHandle: View {
    let editor: MeetingEditor
    let isStart: Bool
    let width: CGFloat
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let value = isStart ? editor.start : editor.end
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.celadon)
            .overlay(RoundedRectangle(cornerRadius: 1).fill(Color.black.opacity(0.35)).frame(width: 2, height: 22))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(focused ? Color.primary.opacity(0.75) : Color.black.opacity(0.3), lineWidth: focused ? 1.5 : 1))   // 焦点框不用强调色（R160.6）
            .frame(width: 9, height: EditTimelinePanel.trackHeight - 4)
            .contentShape(Rectangle().inset(by: -4))
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("editTrack"))
                .onChanged { drag in
                    let t = Double(min(max(0, drag.location.x), width) / width) * editor.total
                    if isStart { editor.setStart(t) } else { editor.setEnd(t) }
                })
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.leftArrow, phases: [.down, .repeat]) { press in nudge(press.modifiers.contains(.shift) ? -1 : -0.1); return .handled }
            .onKeyPress(.rightArrow, phases: [.down, .repeat]) { press in nudge(press.modifiers.contains(.shift) ? 1 : 0.1); return .handled }
            .help(isStart ? String(localized: "开头 \(TimeFormat.string(value))：拖到会议真正开始的地方") : String(localized: "结尾 \(TimeFormat.string(value))：拖到会议真正结束的地方"))
            .accessibilityElement()
            .accessibilityLabel(isStart ? String(localized: "开头") : String(localized: "结尾"))
            .accessibilityValue(String(localized: "\(TimeFormat.string(value))，剩下 \(TimeFormat.string(editor.keptDuration()))"))
            .accessibilityAdjustableAction { direction in nudge(direction == .increment ? 1 : -1) }
    }

    private func nudge(_ seconds: Double) {
        if isStart { editor.setStart(editor.start + seconds) } else { editor.setEnd(editor.end + seconds) }
    }
}

/// 时间轴上面的标签：开头、结尾（青瓷绿）、切点（琥珀色）、合并进来的那场的名字
private struct EditLabelsRow: View {
    let editor: MeetingEditor
    let width: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            if editor.start > 0.05 {
                label(String(localized: "开头 \(TimeFormat.string(editor.start))"), at: editor.start).foregroundStyle(Color.celadon)
            }
            if editor.end < editor.total - 0.05 {
                label(String(localized: "结尾 \(TimeFormat.string(editor.end))"), at: editor.end).foregroundStyle(Color.celadon)
            }
            if let cut = editor.cut {
                label(String(localized: "切点 \(TimeFormat.string(cut))"), at: cut).foregroundStyle(Color.signal)
            }
        }
        .frame(width: width, height: 18, alignment: .topLeading)
        .padding(.top, editor.mergedPart == nil ? 0 : 20)
        .overlay(alignment: .topLeading) {
            // 合并时多一行：每一场从哪里开始、叫什么
            if editor.mergedPart != nil {
                ZStack(alignment: .topLeading) {
                    ForEach(editor.parts) { part in
                        Text(part.title)
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 6)
                            .frame(maxWidth: max(40, CGFloat(part.length / max(1, editor.total)) * width - 8), alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.12)))
                            .fixedSize(horizontal: false, vertical: true)
                            .offset(x: CGFloat(part.offset / max(1, editor.total)) * width + 2)
                    }
                }
                .frame(width: width, height: 18, alignment: .topLeading)
            }
        }
    }

    private func label(_ text: String, at t: Double) -> some View {
        let x = CGFloat(t / max(1, editor.total)) * width
        return Text(text)
            .font(.system(size: 11).monospacedDigit())
            .fixedSize()
            .frame(width: 0, alignment: x < 50 ? .leading : x > width - 50 ? .trailing : .center)
            .offset(x: x)
    }
}

/// 下面的刻度：间隔跟着宽度挑（至少 70 点一格）
private struct EditRuler: View {
    let total: Double
    let width: CGFloat

    var body: some View {
        let steps: [Double] = [5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        let step = steps.first { total > 0 && CGFloat($0 / total) * width >= 70 } ?? 3600
        // 离结尾太近、字会跟右边的总长叠在一起的不画（窗口窄时 0.4 格可能不到一个字宽）。
        // 刻度的字置中（一半在右边），总长的字靠右
        let ticks = stride(from: 0, through: max(0, total - step * 0.4), by: step).filter { t in
            width - CGFloat(t / max(1, total)) * width >= Self.labelWidth(t) / 2 + Self.labelWidth(total) + 4
        }
        ZStack(alignment: .topLeading) {
            ForEach(ticks, id: \.self) { t in
                let x = CGFloat(t / max(1, total)) * width
                Text(TimeFormat.string(t))
                    .fixedSize()
                    .frame(width: 0, alignment: x < 30 ? .leading : .center)
                    .offset(x: x)
            }
            Text(TimeFormat.string(total))
                .frame(width: width, alignment: .trailing)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: width, height: 16, alignment: .topLeading)
    }

    /// 11 点等宽数字的时间大约多宽：数字约 6.3 点、冒号约 3.3 点
    private static func labelWidth(_ t: Double) -> CGFloat {
        TimeFormat.string(t).reduce(0) { $0 + ($1 == ":" ? 3.3 : 6.3) }
    }
}

/// 议题带、波形（依说话者着色）、标记重点、裁掉和删掉的部分、选中、切点、合并的分隔线（不含播放头：播放时才不会整张重画）
private struct EditWaveform: View {
    let editor: MeetingEditor
    let width: CGFloat
    let dark: Bool

    var body: some View {
        let bars = Self.bars(editor, width: width)
        let topics = editor.topics, marks = editor.marks, total = max(1, editor.total)
        let start = editor.start, end = editor.end, deleted = editor.deleted, selection = editor.selection, cut = editor.cut
        let boundary: Double? = editor.mergedPart.flatMap { other in editor.ownPart.map { max($0.offset, other.offset) } }
        let keptAt = { (t: Double) in t >= start && t <= end && !deleted.contains { t >= $0.lowerBound && t < $0.upperBound } }
        Canvas { context, size in
            let scale = size.width / CGFloat(total)
            let veil = dark ? Color.black.opacity(0.55) : Color.white.opacity(0.6)
            // 议题带
            for topic in topics {
                let rect = CGRect(x: CGFloat(topic.start) * scale, y: 0, width: max(2, CGFloat(topic.end - topic.start) * scale - 2), height: 18)
                let color = Color(hex: MindMap.color(topic.branch, dark: dark))
                let alpha = keptAt((topic.start + topic.end) / 2) ? 1.0 : 0.45
                context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(color.opacity(0.3 * alpha)))
                if rect.width >= 40 {
                    var text = context.resolve(Text(topic.title).font(.system(size: 11)))
                    text.shading = .color(.primary.opacity(alpha))
                    context.drawLayer { layer in
                        layer.clip(to: Path(rect.insetBy(dx: 5, dy: 0)))
                        layer.draw(text, at: CGPoint(x: rect.minX + 5, y: rect.midY), anchor: .leading)
                    }
                }
            }
            // 波形
            let waveTop: CGFloat = 26, waveHeight: CGFloat = 92
            for bar in bars {
                let h = max(2, CGFloat(bar.level.squareRoot()) * waveHeight)
                let rect = CGRect(x: bar.x, y: waveTop + (waveHeight - h) / 2, width: 2, height: h)
                let color = bar.speaker.map { Color.speaker($0) } ?? Color.secondary
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color.opacity(bar.kept ? 0.9 : 0.25)))
            }
            // 标记重点
            for t in marks {
                let x = CGFloat(t) * scale
                var diamond = Path()
                diamond.move(to: CGPoint(x: x, y: 120))
                diamond.addLine(to: CGPoint(x: x + 4, y: 124))
                diamond.addLine(to: CGPoint(x: x, y: 128))
                diamond.addLine(to: CGPoint(x: x - 4, y: 124))
                diamond.closeSubpath()
                context.fill(diamond, with: .color(Color.signal.opacity(keptAt(t) ? 1 : 0.35)))
            }
            // 裁掉的两端
            let fullHeight: CGFloat = 120
            context.fill(Path(CGRect(x: 0, y: 0, width: CGFloat(start) * scale, height: fullHeight)), with: .color(veil))
            context.fill(Path(CGRect(x: CGFloat(end) * scale, y: 0, width: size.width - CGFloat(end) * scale, height: fullHeight)), with: .color(veil))
            // 删掉的段落：斜线、虚线边
            for range in deleted {
                let rect = CGRect(x: CGFloat(range.lowerBound) * scale, y: 0, width: CGFloat(range.upperBound - range.lowerBound) * scale, height: fullHeight)
                context.fill(Path(rect), with: .color(veil))
                context.drawLayer { layer in
                    layer.clip(to: Path(rect))
                    var stripes = Path()
                    var sx = rect.minX - fullHeight
                    while sx < rect.maxX {
                        stripes.move(to: CGPoint(x: sx, y: fullHeight))
                        stripes.addLine(to: CGPoint(x: sx + fullHeight, y: 0))
                        sx += 8
                    }
                    layer.stroke(stripes, with: .color(.primary.opacity(0.16)), lineWidth: 3)
                }
                var edges = Path()
                edges.move(to: CGPoint(x: rect.minX, y: 0)); edges.addLine(to: CGPoint(x: rect.minX, y: fullHeight))
                edges.move(to: CGPoint(x: rect.maxX, y: 0)); edges.addLine(to: CGPoint(x: rect.maxX, y: fullHeight))
                context.stroke(edges, with: .color(.primary.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            // 选中
            if let selection {
                let rect = CGRect(x: CGFloat(selection.lowerBound) * scale, y: 0,
                                  width: max(1, CGFloat(selection.upperBound - selection.lowerBound) * scale), height: fullHeight)
                // 选中用系统蓝：把手、时间点是青瓷绿，同色分不出来
                let blue = Color(nsColor: .systemBlue)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(blue.opacity(0.22)))
                context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(blue.opacity(0.9)), lineWidth: 1)
                let label = context.resolve(Text("选中 \(TimeFormat.string(selection.upperBound - selection.lowerBound))")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.white))
                let labelSize = label.measure(in: size)
                let chip = CGRect(x: rect.midX - labelSize.width / 2 - 7, y: 36, width: labelSize.width + 14, height: labelSize.height + 4)
                context.fill(Path(roundedRect: chip, cornerRadius: 6), with: .color(blue))
                context.draw(label, at: CGPoint(x: chip.midX, y: chip.midY))
            }
            // 合并的分隔线
            if let boundary {
                let x = CGFloat(boundary) * scale
                context.fill(Path(CGRect(x: x - 1, y: -4, width: 2, height: fullHeight + 8)), with: .color(.primary.opacity(0.75)))
            }
            // 切点
            if let cut {
                var line = Path()
                line.move(to: CGPoint(x: CGFloat(cut) * scale, y: 0))
                line.addLine(to: CGPoint(x: CGFloat(cut) * scale, y: fullHeight + 8))
                context.stroke(line, with: .color(Color.signal), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            }
        }
        .overlay(alignment: .center) {
            if editor.isLoadingPeaks {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在读取录音…").font(.callout).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(.regularMaterial))
            }
        }
    }

    struct Bar { var x: CGFloat; var level: Float; var speaker: Int?; var kept: Bool }

    /// 每 3 点一条（2 点宽）：那段时间的峰值、说话者（那时候在说话的那句）、留不留
    static func bars(_ editor: MeetingEditor, width: CGFloat) -> [Bar] {
        let total = editor.total
        guard total > 0, width > 3 else { return [] }
        let count = Int(width / 3)
        let lines = editor.lines
        var cursor = 0
        var bars: [Bar] = []
        bars.reserveCapacity(count)
        for i in 0..<count {
            let t0 = Double(i) * 3 / Double(width) * total, t1 = Double(i + 1) * 3 / Double(width) * total
            let mid = (t0 + t1) / 2
            while cursor < lines.count - 1 && lines[cursor + 1].start <= mid { cursor += 1 }
            let line = lines.isEmpty ? nil : lines[cursor]
            let speaking = line.map { $0.start <= mid && $0.end >= t0 } ?? false
            bars.append(Bar(x: CGFloat(i) * 3, level: editor.level(from: t0, to: t1), speaker: speaking ? line?.speaker : nil, kept: editor.kept(mid)))
        }
        return bars
    }
}
