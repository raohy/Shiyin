import SwiftUI
import UniformTypeIdentifiers

// 全文搜索的结果清单（从 MainWindow.swift 分出来，2026-12-01）

/// 全文搜索结果（R9.1）：依会议分组，显示摘录
struct SearchResultsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let groups = Dictionary(grouping: model.searchResults, by: \.meetingId)
        let order = model.searchResults.map(\.meetingId).reduce(into: [Int64]()) { if !$0.contains($1) { $0.append($1) } }
        // 这几场的标题和语言先查好，不要每一笔结果都扫一次整份清单
        let meetings = Dictionary(model.meetings.filter { groups[$0.id] != nil }.map { ($0.id, $0.meeting) }, uniquingKeysWith: { a, _ in a })
        List {
            // 还在等、还在查的时候不说找不到（结果是上一次查的）
            if model.searchResults.isEmpty && model.searchedQuery == model.searchQuery {
                Text("找不到「\(model.searchQuery)」").foregroundStyle(.secondary)
            }
            ForEach(order, id: \.self) { meetingId in
                Section(meetings[meetingId]?.displayTitle ?? String(localized: "会议")) {
                    ForEach(groups[meetingId] ?? []) { hit in
                        Button { model.openSearchHit(hit) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kindLabel(hit.kind)).font(.caption2).foregroundStyle(.secondary)
                                Text(hit.snippet).font(.callout).lineLimit(3)
                                    .contentGlyphs(meetings[meetingId]?.meetingLanguage ?? .zh)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func kindLabel(_ kind: SearchHit.Kind) -> String {
        switch kind {
        case .title: return String(localized: "标题")
        case .segment: return String(localized: "逐字稿")
        case .notes: return String(localized: "会议记录")
        case .userNotes: return String(localized: "我的笔记")
        case .screen: return String(localized: "会议中的画面")
        }
    }
}
