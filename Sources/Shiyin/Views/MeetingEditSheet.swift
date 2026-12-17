import AppKit
import SwiftUI

/// 编辑画面打开的那场（sheet(item:) 要 Identifiable）
struct EditingMeeting: Identifiable { let id: Int64 }

/// 编辑会议（R107、design §81.5）：时间轴（议题带、波形、把手、删掉的段落、选中、切点）＋逐字稿＋套用
struct MeetingEditSheet: View {
    let meetingId: Int64
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var editor: MeetingEditor
    @State private var confirmation: ConfirmRequest?
    @State private var showMergePicker = false
    @FocusState private var timelineFocused: Bool

    /// sheet 照内容的最小尺寸开：依主窗口的大小给，比主窗口小一点（时间轴越宽越好拖），最宽 1000、最高 760
    private let size: CGSize

    init(meetingId: Int64) {
        self.meetingId = meetingId
        _editor = State(initialValue: MeetingEditor(meetingId: meetingId))
        let parent = (NSApp.windows.first { $0.identifier?.rawValue == "main" } ?? NSApp.mainWindow)?.frame.size ?? CGSize(width: 1200, height: 800)
        size = CGSize(width: min(1000, max(760, parent.width - 80)), height: min(760, max(580, parent.height - 60)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(title: String(localized: "编辑会议"), subtitle: subtitle, onClose: cancel)
            EditTimelinePanel(editor: editor, focused: $timelineFocused)
            transportRow
            actionsRow
            EditTranscriptList(editor: editor)
            footer
        }
        .padding(24)
        .frame(width: size.width, height: size.height)
        .onAppear {
            if model.player.isPlaying { model.player.toggle() }
            editor.load(db: model.db)
            timelineFocused = true
        }
        .onDisappear { editor.stopPlaying() }
        .sheet(isPresented: $showMergePicker) {
            MergePickerSheet(meetingId: meetingId) { other in
                // 那场的录音只在云端（R152）：先下载、这次不合并，不然套用时才挡，编辑画面里做的都白做
                if let id = other.id, let problem = model.cloudAudioProblem([id]) { model.noticeMessage = problem } else { editor.merge(with: other, db: model.db) }
            }
        }
        .sheet(item: $confirmation) { ConfirmSheet(request: $0) }
    }

    private var subtitle: String {
        guard let own = editor.ownPart else { return "" }
        var text = String(localized: "\(own.title)・原本 \(TimeFormat.string(own.length))")
        if let other = editor.mergedPart { text += String(localized: "（合并「\(other.title)」\(TimeFormat.string(other.length))）") }
        return text
    }

    // MARK: 播放列

    private var transportRow: some View {
        HStack(spacing: 12) {
            Button { editor.togglePlay() } label: {
                Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.primary.opacity(0.1)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(editor.isPlaying ? String(localized: "暂停（空白键）") : String(localized: "试听（空白键）：跳过删掉、裁掉的部分"))
            .accessibilityLabel(editor.isPlaying ? String(localized: "暂停") : String(localized: "试听"))
            Text(TimeFormat.string(editor.playhead))
                .font(.system(size: 15).monospacedDigit())
            Text("试听时跳过删掉、裁掉的部分")
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(-1)   // 窄的时候先缩这句，说话者的名字留完整
            Spacer(minLength: 8)
            speakerLegend
            zoomControl
        }
    }

    private var speakerLegend: some View {
        let speakers = editor.lines.reduce(into: [(name: String, idx: Int)]()) { list, line in
            guard let idx = line.speaker, !list.contains(where: { $0.name == line.speakerName }) else { return }
            list.append((line.speakerName, idx))
        }
        return HStack(spacing: 10) {
            ForEach(speakers.prefix(4), id: \.name) { s in
                HStack(spacing: 5) {
                    Circle().fill(Color.speaker(s.idx)).frame(width: 8, height: 8)
                    Text(s.name).font(.callout).lineLimit(1).fixedSize()
                }
            }
            if speakers.count > 4 { Text("+\(speakers.count - 4)").font(.callout).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private var zoomControl: some View {
        @Bindable var editor = editor
        return HStack(spacing: 4) {
            Button { editor.zoom = max(1, editor.zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless).help("缩小时间轴").accessibilityLabel("缩小时间轴").disabled(editor.zoom <= 1)
            Slider(value: Binding(get: { Foundation.log(editor.zoom) }, set: { editor.zoom = exp($0) }), in: 0...Foundation.log(40.0))
                .controlSize(.small).frame(width: 80)
                .accessibilityLabel("时间轴的缩放")
            Button { editor.zoom = min(40, editor.zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless).help("放大时间轴（也可以在时间轴上用触摸板捏合）").accessibilityLabel("放大时间轴").disabled(editor.zoom >= 40)
        }
        .foregroundStyle(.secondary)
    }

    // MARK: 动作

    private var actionsRow: some View {
        HStack(spacing: 8) {
            Button { editor.setStart(editor.playhead) } label: { Label("设成开头", systemImage: "arrow.right.to.line") }
                .help("把开头的把手移到播放头：前面的部分裁掉")
            Button { editor.setEnd(editor.playhead) } label: { Label("设成结尾", systemImage: "arrow.left.to.line") }
                .help("把结尾的把手移到播放头：后面的部分裁掉")
            Button { editor.deleteSelection() } label: { Label("删掉选中的范围", systemImage: "trash") }
                .disabled(editor.selection == nil && editor.selectedLines.isEmpty)
                .help("在波形上拖动选一段，再按这里（或 Delete）删掉")
            Button { editor.toggleCut() } label: {
                Label(editor.cut == nil ? String(localized: "在这里分成两场") : String(localized: "拿掉切点"), systemImage: "scissors")
            }
            .disabled(editor.cut == nil && !editor.canCut)
            .help(editor.mergedPart != nil ? String(localized: "合并时不能同时分成两场") : String(localized: "在播放头的位置切开，后半变成新的一场"))
            Button {
                if editor.mergedPart != nil { editor.unmerge(db: model.db) } else { showMergePicker = true }
            } label: {
                Label(editor.mergedPart == nil ? String(localized: "合并另一场…") : String(localized: "取消合并"),
                      systemImage: editor.mergedPart == nil ? "rectangle.stack.badge.plus" : "rectangle.stack.badge.minus")
            }
            .disabled(editor.cut != nil)
            .help(editor.cut != nil ? String(localized: "有切点时不能同时合并") : String(localized: "把另一场会议接到这场，照开始的时间排先后"))
            // 先后排错时对调（R107.11、GitHub #43）
            if editor.mergedPart != nil {
                Button { editor.swapMergeOrder(db: model.db) } label: { Label("对调先后", systemImage: "arrow.left.arrow.right") }
                    .help("把两场的先后对调：合并照会议开始的时间排，导入的会议记的是导入的时间，可能排错")
            }
        }
        .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
        .labelStyle(EditActionLabelStyle())
    }

    // MARK: 底下

    private var footer: some View {
        HStack(spacing: 12) {
            summary
            Spacer(minLength: 12)
            Button("取消", action: cancel)
                .buttonStyle(SheetPillButtonStyle(.secondary))
                .keyboardShortcut(.cancelAction)
            Button("套用…", action: confirmApply)
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!editor.hasChanges || editor.plan.duration < 1)
        }
    }

    private var summary: some View {
        let kept = editor.keptDuration()
        let removed = editor.removedLines
        let main: String, detail: String
        if let other = editor.mergedPart, let own = editor.ownPart {
            main = String(localized: "合并后 \(TimeFormat.string(kept))")
            // 照时间轴上的先后写（可以对调，R107.11）
            let ownKept = TimeFormat.string(editor.keptDuration(own.offset, own.offset + own.length))
            let otherKept = TimeFormat.string(editor.keptDuration(other.offset, other.offset + other.length))
            detail = other.offset < own.offset ? String(localized: "（「\(other.title)」\(otherKept)＋这场 \(ownKept)）")
                                               : String(localized: "（这场 \(ownKept)＋「\(other.title)」\(otherKept)）")
        } else if let cut = editor.cut {
            main = String(localized: "分成两场：\(TimeFormat.string(editor.keptDuration(0, cut))) 和 \(TimeFormat.string(editor.keptDuration(cut, nil)))")
            detail = removed > 0 ? String(localized: "（删掉 \(TimeFormat.string(editor.total - kept))、\(removed) 句）") : ""
        } else {
            main = String(localized: "剩 \(TimeFormat.string(kept))")
            let marks = editor.removedMarks
            detail = editor.hasChanges ? (marks > 0 ? String(localized: "（删掉 \(TimeFormat.string(editor.total - kept))、\(removed) 句、\(marks) 个标记重点）")
                                                    : String(localized: "（删掉 \(TimeFormat.string(editor.total - kept))、\(removed) 句）"))
                                       : String(localized: "（拖两端的把手裁切，或在波形上选一段删掉）")
        }
        // 前半粗体、后半灰字（Text 用 + 接起来在 macOS 26 不建议用）
        var head = AttributedString(main)
        head.font = .body.weight(.semibold)
        var tail = AttributedString(detail)
        tail.foregroundColor = .secondary
        return Text(head + tail)
            .font(.body)
            .lineLimit(2)
    }

    private func cancel() {
        guard editor.hasChanges else { close(); return }
        confirmation = ConfirmRequest(id: "discardEdit", title: String(localized: "放弃这些改动？"),
                                      message: String(localized: "编辑画面上的裁切、删掉的段落、切点和合并都不会套用。"),
                                      confirmTitle: String(localized: "放弃")) { close() }
    }

    private func close() {
        editor.stopPlaying()
        model.editingMeeting = nil
        dismiss()
    }

    private func confirmApply() {
        editor.stopPlaying()
        let plan = editor.plan, cut = editor.planCut
        confirmation = ConfirmRequest(id: "applyEdit", title: String(localized: "套用这些改动？"), message: applyMessage(),
                                      confirmTitle: String(localized: "套用"), destructive: false) {
            model.applyMeetingEdit(meetingId, plan: plan, cut: cut)
            close()
        }
    }

    /// 套用前说清楚会怎样（§81.5）
    private func applyMessage() -> String {
        var lines: [String] = []
        let kept = editor.keptDuration(), total = editor.total
        if let other = editor.mergedPart {
            lines.append(String(localized: "合并「\(other.title)」，合并后 \(TimeFormat.string(kept))。那场会移到垃圾桶，30 天内可以还原。"))
        } else {
            var parts: [String] = []
            if editor.start > 0.05 { parts.append(String(localized: "裁掉开头 \(TimeFormat.string(editor.start))")) }
            if editor.end < total - 0.05 { parts.append(String(localized: "结尾 \(TimeFormat.string(total - editor.end))")) }
            let middle = editor.deleted.filter { $0.lowerBound > editor.start && $0.upperBound < editor.end }
            if !middle.isEmpty {
                let seconds = middle.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
                parts.append(String(localized: "删掉中间 \(middle.count) 段（\(TimeFormat.string(seconds))）"))
            }
            if !parts.isEmpty {
                lines.append(String(localized: "会议从 \(TimeFormat.string(total)) 变成 \(TimeFormat.string(kept))：\(parts.joined(separator: MeetingLanguage.ui(zh: "，", en: ", ")))。"))
            }
        }
        if let cut = editor.cut {
            lines.append(String(localized: "从 \(TimeFormat.string(cut)) 分成两场：\(TimeFormat.string(editor.keptDuration(0, cut))) 和 \(TimeFormat.string(editor.keptDuration(cut, nil)))，后面那场叫「\(editor.ownPart?.title ?? "")（2）」。"))
        }
        let removed = editor.removedLines, marks = editor.removedMarks
        if removed > 0 || marks > 0 {
            lines.append(marks > 0 ? String(localized: "删掉 \(removed) 句逐字稿、\(marks) 个标记重点；我的笔记都留着。")
                                   : String(localized: "删掉 \(removed) 句逐字稿；我的笔记都留着。"))
        }
        lines.append(AppSettings.summarizerReady ? String(localized: "会议记录会刷新，现在这份留在版本记录。")
                                                 : String(localized: "会议记录要刷新：设置好整理工具后按「刷新」。"))
        lines.append(String(localized: "30 天内可以从「更多」还原成编辑前的样子。"))
        return lines.map { "・" + $0 }.joined(separator: "\n")  // l10n-skip
    }
}

/// 动作列的按钮：图标＋字，图标小一点
private struct EditActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 12))
            configuration.title
        }
    }
}

// MARK: - 逐字稿

/// 下半部的逐字稿：播放到哪句就反白、卷过去；点一句从那里播放，⌘、⇧ 点击好几句；右键删掉、恢复、设成开头结尾、分成两场
private struct EditTranscriptList: View {
    let editor: MeetingEditor
    @State private var anchor: Int64?
    @State private var hovered: Int64?

    var body: some View {
        let current = editor.lines.last { $0.start <= editor.playhead }?.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("逐字稿").font(.callout).fontWeight(.semibold).foregroundStyle(.secondary)
                Spacer()
                Text("点一句从那里播放；按住 ⌘、⇧ 选好几句，按右键删掉、设成开头或结尾、从这句分成两场")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if editor.lines.isEmpty {
                            Text("这场会议没有逐字稿，用上面的时间轴裁切。").foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(editor.lines) { line in
                            row(line, isCurrent: line.id == current).id(line.id)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onChange(of: current) { _, id in
                    if editor.isPlaying, let id { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
                }
                // 在时间轴上点了：卷到那一句（点逐字稿的句子时不卷，免得清单跳）
                .onChange(of: editor.revealPlayhead) {
                    if let id = editor.lines.last(where: { $0.start <= editor.playhead })?.id {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func row(_ line: MeetingEditor.Line, isCurrent: Bool) -> some View {
        let kept = editor.kept(line.mid)
        let selected = editor.selectedLines.contains(line.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(TimeFormat.string(line.start))
                .font(.callout.monospacedDigit()).foregroundStyle(Color.celadon)
                .frame(width: 56, alignment: .trailing)
            HStack(spacing: 5) {
                if let idx = line.speaker { Circle().fill(Color.speaker(idx)).frame(width: 8, height: 8) }
                Text(line.speakerName).lineLimit(1)
            }
            .font(.callout)
            .frame(width: 84, alignment: .leading)
            Text(line.text)
                .strikethrough(!kept)
                .foregroundStyle(kept ? .primary : .secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hovered == line.id || selected {
                Button(actionTitle(line)) { primaryAction(line) }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .font(.callout)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.primary.opacity(0.11) : isCurrent ? Color.primary.opacity(0.07) : .clear))   // 选到的是灰底（R160.6）
        .contentShape(Rectangle())
        .onHover { inside in hovered = inside ? line.id : (hovered == line.id ? nil : hovered) }
        .onTapGesture { click(line) }
        .floatingContextMenu { menu(line) }
        .accessibilityElement(children: .combine)
        .accessibilityValue(kept ? "" : String(localized: "删掉"))
        .accessibilityAction(named: Text(actionTitle(line))) { primaryAction(line) }
    }

    private func actionTitle(_ line: MeetingEditor.Line) -> String {
        if editor.kept(line.mid) { return String(localized: "删掉") }
        if line.mid < editor.start { return String(localized: "从这句开始") }
        if line.mid > editor.end { return String(localized: "到这句结束") }
        return String(localized: "恢复")
    }

    private func primaryAction(_ line: MeetingEditor.Line) {
        if editor.kept(line.mid) { editor.deleteLines(editor.targetLines(for: line)) }
        else if line.mid < editor.start { editor.setStart(line.start) }
        else if line.mid > editor.end { editor.setEnd(line.end) }
        else { editor.restoreLines(editor.targetLines(for: line)) }
    }

    private func click(_ line: MeetingEditor.Line) {
        // 这一下点击带的修饰键（NSEvent.modifierFlags 是键盘现在的状态）
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if flags.contains(.command) {
            if editor.selectedLines.contains(line.id) { editor.selectedLines.remove(line.id) } else { editor.selectedLines.insert(line.id) }
            anchor = line.id
        } else if flags.contains(.shift), let anchor, let a = editor.lines.firstIndex(where: { $0.id == anchor }),
                  let b = editor.lines.firstIndex(where: { $0.id == line.id }) {
            editor.selectedLines = Set(editor.lines[min(a, b)...max(a, b)].map(\.id))
        } else {
            editor.selectedLines = []
            anchor = line.id
            editor.seek(line.start)
        }
    }

    /// 一句的右键（自己画的菜单，R105.5）
    private func menu(_ line: MeetingEditor.Line) -> [MenuEntry] {
        let editor = editor
        let targets = editor.targetLines(for: line)
        let anyKept = targets.contains { editor.kept($0.mid) }
        let anyRemoved = targets.contains { !editor.kept($0.mid) && $0.mid >= editor.start && $0.mid <= editor.end }
        var items: [MenuEntry] = [
            .action(String(localized: "从这里播放"), icon: "play") { editor.seek(line.start); if !editor.isPlaying { editor.togglePlay() } },
            .divider,
        ]
        if anyKept {
            items.append(.action(targets.count > 1 ? String(localized: "删掉这 \(targets.count) 句") : String(localized: "删掉这句"), icon: "trash") {
                editor.deleteLines(targets)
            })
        }
        if anyRemoved {
            items.append(.action(targets.count > 1 ? String(localized: "恢复这 \(targets.count) 句") : String(localized: "恢复这句"), icon: "arrow.uturn.backward") {
                editor.restoreLines(targets)
            })
        }
        items += [
            .action(String(localized: "从这句开始（设成开头）"), icon: "arrow.right.to.line") { editor.setStart(targets.map(\.start).min() ?? line.start) },
            .action(String(localized: "到这句结束（设成结尾）"), icon: "arrow.left.to.line") { editor.setEnd(targets.map(\.end).max() ?? line.end) },
            .divider,
            .action(String(localized: "从这句分成两场"), icon: "scissors",
                    enabled: !(editor.mergedPart != nil || !editor.kept(line.mid) || line.start <= editor.start + 1)) { editor.cut(at: line.start) },
        ]
        return items
    }
}
