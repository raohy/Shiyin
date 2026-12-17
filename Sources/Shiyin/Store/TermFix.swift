import Foundation

/// 在记录、标题改字之后，建议一起改逐字稿（R163、design §137）：判断改的是不是「换掉一个词」、要建议的写法。
/// 纯函数，Mac、Windows 一致（共用例子 shared/fixtures/term-fix.json）
enum TermFix {
    struct Offer: Equatable {
        var from: String
        var to: String
        /// 逐字稿有几段写成 from
        var segments: Int
    }

    /// 换掉的部分最多几个字；超过改前整段的这个比例时是改写、不算
    static let maxLength = 20
    static let maxShare = 0.6

    /// count：逐字稿有几段含有这个字（规则同取代：区分大小写、子字符串）。不是「换掉一个词」、逐字稿都找不到时回 nil
    static func offer(old: String, new: String, count: (String) -> Int) -> Offer? {
        let a = Array(old), b = Array(new)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        let from = Array(a[prefix..<(a.count - suffix)]), to = Array(b[prefix..<(b.count - suffix)])
        // 只加字、只删字、换行、太长、改写都不算
        guard !from.isEmpty, !to.isEmpty, from.count <= maxLength, to.count <= maxLength,
              !from.contains(where: \.isNewline), !to.contains(where: \.isNewline),
              Double(from.count) <= Double(a.count) * maxShare else { return nil }
        let before = a[..<prefix], after = a[(a.count - suffix)...]
        // 英文、数字：前后紧接着的也是英文字母或数字时扩到整个单字
        if isWordChar(from.first!) || isWordChar(to.first!) || isWordChar(from.last!) || isWordChar(to.last!) {
            let left = String(before.reversed().prefix { isWordChar($0) }.reversed())
            let right = String(after.prefix { isWordChar($0) })
            let word = left + String(from) + right
            let fixed = left + String(to) + right
            let found = count(word)
            return found > 0 ? Offer(from: word, to: fixed, segments: found) : nil
        }
        // 中文：换掉两个字以上时它本身就是词，直接用（带字的候选都含有它，它找不到时带字的也找不到）；
        // 只差一个字时往前后带字（只换「佳」会改到不相干的字）：前后各带一个、只带前一个、只带后一个，带的字要是字母或数字；取逐字稿找得到的第一个
        let l = before.last.flatMap { isLetter($0) ? String($0) : nil }
        let r = after.first.flatMap { isLetter($0) ? String($0) : nil }
        var candidates: [(String, String)] = []
        if from.count >= 2 {
            candidates.append(("", ""))
        } else {
            if let l, let r { candidates.append((l, r)) }
            if let l { candidates.append((l, "")) }
            if let r { candidates.append(("", r)) }
        }
        for (left, right) in candidates {
            let word = left + String(from) + right
            let found = count(word)
            if found > 0 { return Offer(from: word, to: left + String(to) + right, segments: found) }
        }
        return nil
    }

    /// 英文字母、数字（ASCII）：扩到整个单字用
    private static func isWordChar(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }

    /// 字母、数字（含中文）：中文往前后带的字要是这种，标点、空白不带
    private static func isLetter(_ c: Character) -> Bool { c.isLetter || c.isNumber }
}

/// 这场会议的「一起改逐字稿」建议（R163）
struct TermFixOffer: Equatable {
    var meetingId: Int64
    var offer: TermFix.Offer
}

/// 辅助工作做完的结果（GitHub #67）：哪一场、要说的话
struct HelperResult: Equatable {
    var meetingId: Int64
    var text: String
}

/// 带好字的用词修正（R163.2）
struct ReplacePrefill: Identifiable, Equatable {
    let id = UUID()
    var find: String
    var replacement: String
}

extension AppModel {
    /// 存好改过的记录、标题之后：改的是换掉一个词、逐字稿还有旧的写法时出现提示条；不是就清掉（R163.1）
    func offerTermFix(meetingId: Int64, old: String, new: String) {
        // 逐字稿读一次、候选在内存里数（最多三个候选，长会议不要每个都读一次数据库）；规则同 countOccurrences 的段数
        var texts: [String]?
        let offer = TermFix.offer(old: old, new: new) { word in
            if texts == nil { texts = (try? db.segmentTexts(meetingId)) ?? [] }
            return texts!.count { $0.contains(word) }
        }
        termFix = offer.map { TermFixOffer(meetingId: meetingId, offer: $0) }
    }

    /// 「一起改…」：打开带好字的用词修正，提示条收起来（R163.2）
    func openTermFix() {
        guard let fix = termFix else { return }
        termFix = nil
        replacePrefill = ReplacePrefill(find: fix.offer.from, replacement: fix.offer.to)
    }
}
