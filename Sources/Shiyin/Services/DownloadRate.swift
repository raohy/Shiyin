import Foundation

/// 下载速度（design §134.1、R159）：记每次进度回报的时间和已经收到的字节，用「现在往前 3 秒」算平均；
/// 卡住没有新资料时会降到 0，刚开始不到 1 秒不给
struct DownloadRate: Sendable {
    static let window: TimeInterval = 3
    static let minimum: TimeInterval = 1

    private var samples: [(time: TimeInterval, bytes: Int64)] = []

    mutating func record(_ bytes: Int64, at time: TimeInterval) {
        // 比上一笔少：重新下载了，从头算
        if let last = samples.last, bytes < last.bytes { samples.removeAll() }
        samples.append((time, bytes))
        // 只留起点（3 秒前以前的最后一笔）和之后的
        while samples.count > 1, samples[1].time <= time - Self.window { samples.removeFirst() }
    }

    /// 每秒几个字节；第一笔到现在不到 1 秒是 nil
    func bytesPerSecond(at now: TimeInterval) -> Double? {
        guard let first = samples.first, let last = samples.last, now - first.time >= Self.minimum else { return nil }
        let start = samples.last { $0.time <= now - Self.window } ?? first
        let span = now - start.time
        return span > 0 ? Double(max(0, last.bytes - start.bytes)) / span : nil
    }

    /// 「3.4 MB/s」（0 是「0 bytes/s」，不要「Zero KB」）
    static func text(_ bytesPerSecond: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(bytesPerSecond.rounded())) + "/s"   // l10n-skip
    }
}
