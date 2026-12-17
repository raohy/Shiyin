import Foundation

/// 读到一半的 JSON（design §136.3）：回答边产生边显示时，整理工具交来的是「到目前为止的 JSON 原文」。
/// 任何地方断掉都回到目前为止的值：字符串没结束就用到目前的字；对象、数组没结束就用已经有的成员，
/// 还没结束的对象加一个键 `__partial: true`；键没有值的丢掉；结尾还在写的数字、true／false／null 丢掉（可能还没写完）
enum PartialJSON {
    static let partialKey = "__partial"

    /// 开头不是 `{` 的字（OpenAI 兼容 API 的围栏、前面的说明）跳过到第一个 `{`；什么都还没有时回 nil
    static func parse(_ text: String) -> Any? {
        let scalars = Array(text.unicodeScalars)
        guard let start = scalars.firstIndex(of: "{") else { return nil }
        var parser = Parser(scalars: scalars, index: start)
        return parser.value()?.value
    }

    private struct Parser {
        let scalars: [Unicode.Scalar]
        var index: Int

        var atEnd: Bool { index >= scalars.count }

        mutating func skipSpace() {
            while !atEnd, [" ", "\n", "\r", "\t"].contains(scalars[index]) { index += 1 }
        }

        /// 值和它结束了没；连一个字都还没有时是 nil
        mutating func value() -> (value: Any, complete: Bool)? {
            skipSpace()
            guard !atEnd else { return nil }
            switch scalars[index] {
            case "{": return object()
            case "[": return array()
            case "\"": return string()
            case "t": return literal("true", true)
            case "f": return literal("false", false)
            case "n": return literal("null", NSNull())
            default: return number()
            }
        }

        mutating func object() -> (value: Any, complete: Bool) {
            index += 1   // {
            var result: [String: Any] = [:]
            while true {
                skipSpace()
                guard !atEnd else { break }
                if scalars[index] == "}" { index += 1; return (result, true) }
                if scalars[index] == "," { index += 1; continue }
                guard scalars[index] == "\"" else { break }   // 不是键：格式不对，停在这里
                let key = string()
                guard key.complete, let name = key.value as? String else { break }
                skipSpace()
                guard !atEnd, scalars[index] == ":" else { break }
                index += 1
                guard let item = value() else { break }
                // 结尾还在写的数字、字面值不算（可能还没写完），还没结束的字符串、对象、数组先用
                if item.complete || item.value is String || item.value is [String: Any] || item.value is [Any] {
                    result[name] = item.value
                }
                if !item.complete { break }
            }
            result[PartialJSON.partialKey] = true
            return (result, false)
        }

        mutating func array() -> (value: Any, complete: Bool) {
            index += 1   // [
            var result: [Any] = []
            while true {
                skipSpace()
                guard !atEnd else { break }
                if scalars[index] == "]" { index += 1; return (result, true) }
                if scalars[index] == "," { index += 1; continue }
                guard let item = value() else { break }
                if item.complete || item.value is String || item.value is [String: Any] || item.value is [Any] {
                    result.append(item.value)
                }
                if !item.complete { break }
            }
            return (result, false)
        }

        mutating func string() -> (value: Any, complete: Bool) {
            index += 1   // "
            var out = String.UnicodeScalarView()
            while !atEnd {
                let c = scalars[index]
                if c == "\"" { index += 1; return (String(out), true) }
                if c == "\\" {
                    // 结尾不完整的跳脱丢掉
                    guard index + 1 < scalars.count else { index = scalars.count; break }
                    let e = scalars[index + 1]
                    switch e {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "u":
                        guard index + 5 < scalars.count else { index = scalars.count; return (String(out), false) }
                        let hex = String(String.UnicodeScalarView(scalars[(index + 2)...(index + 5)]))
                        guard var code = UInt32(hex, radix: 16) else { index = scalars.count; return (String(out), false) }
                        index += 6
                        // 代理对：后面接着 \uDC00～\uDFFF；还没写完的话这个字先不放
                        if (0xD800...0xDBFF).contains(code) {
                            guard index + 5 < scalars.count, scalars[index] == "\\", scalars[index + 1] == "u" else {
                                if index + 5 >= scalars.count { index = scalars.count; return (String(out), false) }
                                continue
                            }
                            let low = String(String.UnicodeScalarView(scalars[(index + 2)...(index + 5)]))
                            guard let lowCode = UInt32(low, radix: 16), (0xDC00...0xDFFF).contains(lowCode) else { continue }
                            code = 0x10000 + ((code - 0xD800) << 10) + (lowCode - 0xDC00)
                            index += 6
                        }
                        if let scalar = Unicode.Scalar(code) { out.append(scalar) }
                        continue
                    default: out.append(e)   // \" \\ \/
                    }
                    index += 2
                    continue
                }
                out.append(c)
                index += 1
            }
            return (String(out), false)
        }

        mutating func literal(_ word: String, _ result: Any) -> (value: Any, complete: Bool)? {
            let letters = Array(word.unicodeScalars)
            var i = 0
            while i < letters.count, index + i < scalars.count {
                guard scalars[index + i] == letters[i] else { index = scalars.count; return nil }
                i += 1
            }
            guard i == letters.count else { index = scalars.count; return (NSNull(), false) }
            index += letters.count
            return (result, true)
        }

        mutating func number() -> (value: Any, complete: Bool)? {
            let start = index
            while !atEnd, "+-0123456789.eE".unicodeScalars.contains(scalars[index]) { index += 1 }
            guard index > start else { index = scalars.count; return nil }
            let text = String(String.UnicodeScalarView(scalars[start..<index]))
            // 到结尾才停：可能还没写完
            guard !atEnd, let number = Double(text) else { return (NSNull(), false) }
            if let int = Int(text) { return (int, true) }
            return (number, true)
        }
    }
}
