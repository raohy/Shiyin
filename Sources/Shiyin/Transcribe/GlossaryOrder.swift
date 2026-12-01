import Foundation

/// 转录排词汇用的文字（R124、design §98.2）：这场会议、同文件夹之前的几场、之前的几场（一段是一场）
struct GlossaryContext {
    var meeting = ""
    var folder: [String] = []
    var recent: [String] = []
}

/// 转录时先放跟这场会议有关的词（R124、design §98.1）：提示有长度上限，放不下的会被略过
enum GlossaryOrder {
    struct Ranked: Equatable {
        var terms: [String]
        /// 前几层（这场出现过的、同组的、同文件夹、最近几场出现过）的词数
        var related: Int
    }

    /// groups[i] 是 terms[i] 在哪些群组（design §100.2；公司的词是空的，长度不够当成没有）
    static func rank(_ terms: [String], _ context: GlossaryContext, groups: [[Int64]] = []) -> Ranked {
        let meeting = folded(context.meeting), folder = context.folder.map(folded), recent = context.recent.map(folded)
        let keys = terms.map(folded)
        var placed = Array(repeating: false, count: terms.count)
        var order: [Int] = []
        for i in terms.indices where occurs(keys[i], in: meeting) {
            order.append(i)
            placed[i] = true
        }
        // 跟这场出现过的词在同一组的其他词（R126.6）
        func groupsOf(_ i: Int) -> [Int64] { i < groups.count ? groups[i] : [] }
        let hit = Set(order.flatMap(groupsOf))
        if !hit.isEmpty {
            for i in terms.indices where !placed[i] && groupsOf(i).contains(where: hit.contains) {
                order.append(i)
                placed[i] = true
            }
        }
        // 几场出现过，大的先；一样的照原本的顺序
        for texts in [folder, recent] {
            let scored = terms.indices.filter { !placed[$0] }
                .map { i in (i, texts.count(where: { occurs(keys[i], in: $0) })) }
                .filter { $0.1 > 0 }
                .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            for (i, _) in scored {
                order.append(i)
                placed[i] = true
            }
        }
        let related = order.count
        order += terms.indices.filter { !placed[$0] }
        return Ranked(terms: order.map { terms[$0] }, related: related)
    }

    /// 英文字母不分大小写；头尾是英文字母或数字时，前后不能接着英文字母或数字（R124.2）
    static func occurs(_ term: String, in text: String) -> Bool {
        occurs(folded(term), in: folded(text))
    }

    /// 只把 ASCII 的 A–Z 换成 a–z：系统的大小写表两平台不一样（ß、İ、全角字），比对照 UTF-16 码位
    private static func folded(_ s: String) -> [UInt16] {
        s.utf16.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }

    private static func isWordUnit(_ u: UInt16) -> Bool {
        (0x30...0x39).contains(u) || (0x41...0x5A).contains(u) || (0x61...0x7A).contains(u)
    }

    private static func occurs(_ term: [UInt16], in text: [UInt16]) -> Bool {
        guard let first = term.first, let last = term.last, term.count <= text.count else { return false }
        let checkStart = isWordUnit(first), checkEnd = isWordUnit(last)
        var i = 0
        while i <= text.count - term.count {
            if text[i] == first, text[i..<(i + term.count)].elementsEqual(term),
               !(checkStart && i > 0 && isWordUnit(text[i - 1])),
               !(checkEnd && i + term.count < text.count && isWordUnit(text[i + term.count])) {
                return true
            }
            i += 1
        }
        return false
    }
}
