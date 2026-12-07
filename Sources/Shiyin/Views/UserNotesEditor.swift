import SwiftUI

// 我的笔记的输入框（录音中、会议页共用；从 RecordingView.swift 分出来，2026-12-01）

/// 用户笔记（R2.3）：换行时自动加上时间点，停下来 0.8 秒后存档
struct UserNotesEditor: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64
    let initial: String
    let now: () -> Double?
    @State private var text = ""
    @State private var savedText = ""
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        TextEditor(text: $text).meetingText()
            .contentFont()   // 文字大小（design §38.5）
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .onAppear {
                text = initial
                savedText = initial
            }
            .onChange(of: text) { old, new in
                if let stamp = now().map({ "[\(TimeFormat.string($0))] " }) {
                    if old.isEmpty && !new.isEmpty && !new.hasPrefix("[") {
                        text = stamp + new
                        return
                    }
                    if new.count == old.count + 1 && new.hasSuffix("\n") {
                        text = new + stamp
                        return
                    }
                }
                guard new != savedText else { return }
                saveTask?.cancel()
                saveTask = Task {
                    try? await Task.sleep(for: .milliseconds(800))
                    guard !Task.isCancelled else { return }
                    save()
                }
            }
            .onDisappear {
                saveTask?.cancel()
                // 只有用户改过才存，避免用旧内容盖掉别处写进去的笔记
                if text != savedText { save() }
            }
            // 别处改了笔记（例如导入 Markdown 笔记）：换成新的内容，不然下一次存档会盖回旧的
            .onChange(of: initial) { _, new in
                guard new != savedText else { return }
                saveTask?.cancel()
                text = new
                savedText = new
            }
    }

    private func save() {
        savedText = text
        model.saveUserNotes(meetingId, text)
    }
}

/// 逐字稿顶部的「我的笔记」（R44.3，design §33.1）：默认收起，标签写有几行；展开是录音中同一个编辑器，播放时换行会加上播放时间。
/// 展开状态只记这次选中期间（AppModel.userNotesExpanded，换会议收起）
struct UserNotesDisclosure: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail

    /// 有字的行数
    private var lineCount: Int {
        detail.meeting.userNotes.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { model.userNotesExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "note.text").foregroundStyle(.secondary)
                        Text(lineCount > 0 ? String(localized: "我的笔记（\(lineCount) 行）") : String(localized: "写笔记")).font(.callout)
                        Image(systemName: model.userNotesExpanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !detail.bookmarks.isEmpty {
                    // 每个标记：跳过去、重命名、删除（R100）；自己画的菜单（R105.5）
                    let title = String(localized: "重点标记 \(detail.bookmarks.count)")
                    FloatingMenuDropdown(title, bordered: true) { [model, bookmarks = detail.bookmarks] in
                        bookmarks.map { bookmark in
                            .submenu("\(TimeFormat.string(bookmark.time)) \(bookmark.label)", icon: "star", [
                                .action(String(localized: "跳到这里"), icon: "play") { model.player.seek(to: bookmark.time) },
                                .action(String(localized: "重命名…"), icon: "pencil") { if let id = bookmark.id { model.renameTarget = .bookmark(id) } },
                                .divider,
                                .action(String(localized: "删除"), icon: "trash", destructive: true) { if let id = bookmark.id { model.deleteBookmark(id) } },
                            ])
                        }
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            if model.userNotesExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    // 不能加 fixedSize：量最小高度时会用很窄的宽度，算出很高的高度，整个窗口的内容被往上推（2026-11-05 用户看到）
                    Text("播放录音时换行，会自动加上当下的播放时间。整理时 AI 会参考这些笔记；改完之后可以从「更多 → 重新处理」选「刷新会议记录」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    UserNotesEditor(meetingId: detail.meeting.id!, initial: detail.meeting.userNotes) {
                        model.player.isPlaying ? model.player.currentTime : nil
                    }
                    .frame(height: 180)
                    .id(detail.meeting.id)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
                .frame(maxWidth: 760, alignment: .leading)
            }
        }
    }
}
