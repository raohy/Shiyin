import SwiftUI

// 会议记录的编辑器（从 NotesTabs.swift 分出来，2026-12-01）

extension Binding {
    /// 编辑中的草稿（可能是 nil）给编辑器用：草稿已经是 nil 时读到 fallback，写入不理会。
    /// 不能用 `Binding($editing)`：按「完成」「取消」把草稿设成 nil 时，同一次更新里编辑器的字段还会再读一次，
    /// 它会强制解开 nil 而闪退（3.2.0 的错误，3.2.1 修正）
    init(draft base: Binding<Value?>, fallback: Value) {
        self.init(get: { base.wrappedValue ?? fallback },
                  set: { if base.wrappedValue != nil { base.wrappedValue = $0 } })
    }
}

/// 编辑清单用的数组元素绑定：删掉一条之后 SwiftUI 可能还会用旧的位置读写一次，越界时读到空值、不写入，不会闪退
extension Binding where Value: MutableCollection & RangeReplaceableCollection, Value.Index == Int {
    func safe(_ index: Int, fallback: Value.Element) -> Binding<Value.Element> {
        Binding<Value.Element>(
            get: { wrappedValue.indices.contains(index) ? wrappedValue[index] : fallback },
            set: { if wrappedValue.indices.contains(index) { wrappedValue[index] = $0 } })
    }

    func remove(_ index: Int) {
        if wrappedValue.indices.contains(index) { wrappedValue.remove(at: index) }
    }

    func move(_ index: Int, to target: Int) {
        if wrappedValue.indices.contains(index) && wrappedValue.indices.contains(target) { wrappedValue.swapAt(index, target) }
    }
}

/// 手动编辑会议记录（R6.6）：每一条都是可以改的字段，可以添加、删除、上下移动；按「完成」才存成新版本
struct NotesEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var notes: MeetingNotes
    let onFinish: (Bool) -> Void
    /// 打开时有每个人的重点才显示那一段（删光了也留着，可以再添加）
    @State private var showsPeople: Bool

    init(notes: Binding<MeetingNotes>, onFinish: @escaping (Bool) -> Void) {
        _notes = notes
        self.onFinish = onFinish
        _showsPeople = State(initialValue: !notes.wrappedValue.people.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("编辑会议记录").font(.title3).fontWeight(.bold)
                Spacer()
                Button("取消") { onFinish(false) }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .keyboardShortcut(.cancelAction)
                Button("完成") { onFinish(true) }
                    .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    TextField("标题", text: $notes.title).contentTitleFont(18)
                    EditorSection(title: String(localized: "摘要")) { ItemsEditor(items: $notes.summary) }
                    EditorSection(title: String(localized: "决议")) { ItemsEditor(items: $notes.decisions) }
                    EditorSection(title: String(localized: "待办")) { ActionItemsEditor(items: $notes.actionItems) }
                    EditorSection(title: String(localized: "未决问题")) { ItemsEditor(items: $notes.openQuestions) }
                    // 议题（原「详细」标签页的编辑器，R44.1 合并成一份）
                    EditorSection(title: String(localized: "议题")) {
                        ForEach(notes.topics.indices, id: \.self) { i in
                            let topic = $notes.topics.safe(i, fallback: .init(title: "", start: "", points: []))
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    TextField("时间", text: topic.start).frame(width: 70 * scale).monospacedDigit()
                                    TextField("议题", text: topic.title).contentTitleFont(16)
                                    Button { if notes.topics.indices.contains(i) { notes.topics.remove(at: i) } } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless).help("删除这个议题").accessibilityLabel("删除这个议题")
                                }
                                ItemsEditor(items: topic.points)
                            }
                        }
                        Button("添加议题", systemImage: "plus") {
                            notes.topics.append(.init(title: "", start: "", points: []))
                        }
                        .buttonStyle(.borderless)
                        .contentFont(.callout)
                    }
                    ForEach(notes.custom.indices, id: \.self) { i in
                        let section = $notes.custom.safe(i, fallback: .init(title: "", items: []))
                        EditorSection(title: section.wrappedValue.title) { ItemsEditor(items: section.items) }
                    }
                    // 每个人的重点（R92，「人物」显示的那一段）：有这一段时才出现，原本的编辑器不变；同议题，名字栏＋重点
                    if showsPeople {
                        EditorSection(title: String(localized: "每个人的重点")) {
                            ForEach(notes.people.indices, id: \.self) { i in
                                let person = $notes.people.safe(i, fallback: .init(name: "", points: []))
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        TextField("名字", text: person.name).contentTitleFont(16)
                                        Button { if notes.people.indices.contains(i) { notes.people.remove(at: i) } } label: { Image(systemName: "trash") }
                                            .buttonStyle(.borderless).help("删除这个人的重点").accessibilityLabel("删除这个人的重点")
                                    }
                                    ItemsEditor(items: person.points)
                                }
                            }
                            Button("添加一个人", systemImage: "plus") {
                                notes.people.append(.init(name: "", points: []))
                            }
                            .buttonStyle(.borderless)
                            .contentFont(.callout)
                        }
                    }
                    if !notes.reviewItems.isEmpty {
                        EditorSection(title: String(localized: "待确认")) {
                            ForEach(Array(notes.reviewItems.enumerated()), id: \.offset) { index, item in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.time).monospacedDigit().foregroundStyle(.secondary)
                                    Text(item.question).meetingText()
                                    Spacer()
                                    Button { if notes.reviewItems.indices.contains(index) { notes.reviewItems.remove(at: index) } } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless).help("删除这一题").accessibilityLabel("删除这一题")
                                }
                            }
                        }
                    }
                }
                .textFieldStyle(.sheetCompact)
                .contentFont()   // 文字大小（design §38.5）
                .frame(maxWidth: 720 * scale, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct EditorSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).contentTitleFont(16)
            content
        }
    }
}

private struct ItemsEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var items: [MeetingNotes.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { i in
                let item = $items.safe(i, fallback: .init(text: ""))
                HStack(spacing: 6) {
                    TextField("内容", text: item.text, axis: .vertical).meetingText()
                    TextField("时间", text: item.time).frame(width: 64 * scale).monospacedDigit()
                    RowButtons(index: i, count: items.count, move: { $items.move(i, to: $0) }, delete: { $items.remove(i) })
                }
            }
            Button("添加一条", systemImage: "plus") { items.append(.init(text: "")) }
                .buttonStyle(.borderless)
                .contentFont(.callout)
        }
    }
}

private struct ActionItemsEditor: View {
    @Environment(\.textScale) private var scale
    @Binding var items: [MeetingNotes.ActionItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { i in
                let item = $items.safe(i, fallback: .init(owner: "", task: "", due: ""))
                HStack(spacing: 6) {
                    TextField("负责人", text: item.owner).frame(width: 90 * scale)
                    TextField("事项", text: item.task, axis: .vertical).meetingText()
                    TextField("yyyy-MM-dd", text: item.due).frame(width: 100 * scale).monospacedDigit()
                    TextField("时间", text: item.time).frame(width: 64 * scale).monospacedDigit()
                    RowButtons(index: i, count: items.count, move: { $items.move(i, to: $0) }, delete: { $items.remove(i) })
                }
            }
            Button("添加待办", systemImage: "plus") { items.append(.init(owner: "", task: "", due: "")) }
                .buttonStyle(.borderless)
                .contentFont(.callout)
        }
    }
}

private struct RowButtons: View {
    let index: Int
    let count: Int
    let move: (Int) -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            // VoiceOver 念得出名字（R160.14）
            Button { move(index - 1) } label: { Image(systemName: "chevron.up") }.disabled(index == 0).help("往上移").accessibilityLabel("往上移")
            Button { move(index + 1) } label: { Image(systemName: "chevron.down") }.disabled(index >= count - 1).help("往下移").accessibilityLabel("往下移")
            Button(action: delete) { Image(systemName: "trash") }.help("删除").accessibilityLabel("删除")
        }
        .buttonStyle(.borderless)
    }
}
