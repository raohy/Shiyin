import Foundation

/// 词汇页「找或添加」的框（R138.2、design §110）：打字筛选，Return 加入新的词、已经有的选到它
extension AppModel {
    /// 框下面那一行：按 Return 会做什么；框是空的时没有
    func glossaryFindHint(_ text: String) -> String? {
        let terms = GlossaryInput.split(text)
        guard !terms.isEmpty else { return nil }
        let existing = Set(glossary.map { $0.term.lowercased() })
        let fresh = terms.filter { !existing.contains($0.lowercased()) }
        if fresh.isEmpty {
            return terms.count == 1 ? String(localized: "已经有「\(spelling(terms[0]))」，按 Return 选到它")
                                    : String(localized: "这 \(terms.count) 个都已经有了，按 Return 选到它们")
        }
        let add = fresh.count == 1 ? String(localized: "按 Return 加入「\(fresh[0])」") : String(localized: "按 Return 加入 \(fresh.count) 个词")
        let skipped = terms.count - fresh.count
        return skipped > 0 ? add + String(localized: "（已经有 \(skipped) 个，会跳过）") : add
    }

    /// 词汇表里的写法（打「redis」时写「Redis」）
    private func spelling(_ text: String) -> String {
        glossary.first { $0.term.lowercased() == text.lowercased() }?.term ?? text
    }

    /// 这个词是不是框里打的字要找的（打了好几个词时，含其中一个就算）
    func glossaryMatches(_ term: GlossaryTerm, query: String) -> Bool {
        let terms = GlossaryInput.split(query)
        let words = terms.count > 1 ? terms : [query.trimmingCharacters(in: .whitespacesAndNewlines)]
        return words.contains { !$0.isEmpty && term.term.range(of: $0, options: .caseInsensitive) != nil }
    }

    /// 按 Return：有新的词就加进去（看着群组时放进那一组），清空框；回传要卷过去的词。
    /// 只加一个、或全部都已经有时选到它们；一次加好几个时不选（整张清单变灰、跳出「已选 N 个」太重），只卷到第一个
    @discardableResult
    func submitGlossaryFind(group: Int64?) -> [Int64] {
        let text = glossaryQuery
        let terms = GlossaryInput.split(text)
        guard !terms.isEmpty else { return [] }
        let existing = Set(glossary.map { $0.term.lowercased() })
        let wanted = Set(terms.map { $0.lowercased() })
        let before = Set(glossary.compactMap(\.id))
        let hasFresh = terms.contains { !existing.contains($0.lowercased()) }
        if hasFresh { addTerms(text, group: group) }
        glossaryQuery = ""
        let added = glossary.filter { !before.contains($0.id ?? -1) }.compactMap(\.id)
        let matched = glossary.filter { wanted.contains($0.term.lowercased()) }.compactMap(\.id)
        glossarySelection = added.isEmpty ? Set(matched) : added.count == 1 ? Set(added) : []
        if !hasFresh { noticeMessage = String(localized: "已经有「\(spelling(terms[0]))」") }
        return added.isEmpty ? matched : added
    }
}
