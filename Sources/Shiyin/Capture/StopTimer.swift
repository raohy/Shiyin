import Foundation

/// 定时停止录音（design §84、R110）：选项、输入的时间、画面上的字。Windows 的 StopTimer 写同样的规则和测试例子
enum StopTimer {
    /// 菜单的选项：从现在起几分钟后
    static let presets: [(minutes: Int, title: String)] = [
        (30, String(localized: "30 分钟后")),
        (60, String(localized: "1 小时后")),
        (90, String(localized: "1 小时 30 分钟后")),
        (120, String(localized: "2 小时后")),
        (180, String(localized: "3 小时后")),
    ]

    /// 「指定时间…」输入的时间：15:30、15：30、1530、930、9:05、15（整点）；全角数字也可以
    static func parse(_ text: String) -> (hour: Int, minute: Int)? {
        let t = (text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text).trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) else { return nil }
        let hour: Int, minute: Int
        if parts.count == 2 {
            guard parts[0].count <= 2, parts[1].count <= 2 else { return nil }
            (hour, minute) = (Int(parts[0])!, Int(parts[1])!)
        } else {
            let digits = parts[0]
            guard digits.count <= 4 else { return nil }
            (hour, minute) = digits.count <= 2 ? (Int(digits)!, 0) : (Int(digits.dropLast(2))!, Int(digits.suffix(2))!)
        }
        return (0...23).contains(hour) && (0...59).contains(minute) ? (hour, minute) : nil
    }

    /// 下一个那个时间：今天的还没到就是今天，到了（或就是现在这一分）就是明天
    static func next(hour: Int, minute: Int, after now: Date, calendar: Calendar = .current) -> Date {
        calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime)
            ?? now.addingTimeInterval(86_400)
    }

    /// 「15:30」（24 小时制，两位数）：「指定时间…」的字段也用这个
    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// 画面上写的：「15:30」；跟现在不是同一天时「明天 09:00」
    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        calendar.isDate(date, inSameDayAs: now) ? clock(date, calendar: calendar) : String(localized: "明天 \(clock(date, calendar: calendar))")
    }

    /// 还有多久：分钟无条件进位，「1 小时 25 分钟」「5 分钟」（不到 1 分钟也写 1 分钟）
    static func remaining(_ date: Date, now: Date = Date()) -> String {
        TimeFormat.duration(Int((max(0, date.timeIntervalSince(now)) / 60).rounded(.up)) * 60)
    }

    /// 倒数还剩几秒（R110.3）：无条件进位，同录音岛的倒数
    static func secondsLeft(_ deadline: Date, now: Date = Date()) -> Int {
        max(0, Int(deadline.timeIntervalSince(now).rounded(.up)))
    }

    /// 「指定时间…」没设置过时带的值：一小时后，分钟往上取到 5 的倍数
    static func defaultTime(now: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: now.addingTimeInterval(3600))
        var hour = c.hour ?? 0, minute = ((c.minute ?? 0) + 4) / 5 * 5
        if minute == 60 { (hour, minute) = ((hour + 1) % 24, 0) }
        return String(format: "%02d:%02d", hour, minute)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
