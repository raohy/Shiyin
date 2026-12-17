#if DEBUG
import Foundation

/// 只在 DEBUG：验证性能用的计数（design §21.12、§21.13）。`shiyinctl metrics <输出.json> [reset]` 读出或归零
@MainActor
enum DebugMetrics {
    /// 各种事件发生的次数，例如逐字稿列表重算、会议列表重读
    static var counts: [String: Int] = [:]
    /// 各种工作最近一次花的毫秒数，例如 reloadDetail
    static var timings: [String: Double] = [:]
    /// 最近一次 AppModel.perform（含重读）花的毫秒数，以及最慢的一次
    static var lastPerformMs = 0.0
    static var maxPerformMs = 0.0
    /// 主线程最长卡住多久：每 10 毫秒一次的计时器，两次之间隔了多久
    static var maxMainGapMs = 0.0
    /// 超过 20 毫秒的每一次卡顿：[归零后第几毫秒开始, 卡了几毫秒]，留归零后最早的 100 笔和最新的 100 笔（分批画的每一块各卡多久，design §21.12）
    static var mainGaps: [[Double]] = []
    private static var resetAt = Date()
    private static var lastTick = Date()
    private static var timer: Timer?

    static func bump(_ name: String) {
        counts[name, default: 0] += 1
    }

    static func recordPerform(_ ms: Double) {
        lastPerformMs = ms
        maxPerformMs = max(maxPerformMs, ms)
    }

    static func time(_ name: String, since start: Date) {
        timings[name] = Date().timeIntervalSince(start) * 1000
    }

    static func reset() {
        counts = [:]
        timings = [:]
        lastPerformMs = 0
        maxPerformMs = 0
        maxMainGapMs = 0
        mainGaps = []
        resetAt = Date()
        lastTick = Date()
    }

    /// 启动时开始量主线程的间隔（common modes，菜单、滚动时也量得到）
    static func startMainThreadWatch() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                let gap = now.timeIntervalSince(lastTick) * 1000
                maxMainGapMs = max(maxMainGapMs, gap)
                if gap > 20 {
                    mainGaps.append([(lastTick.timeIntervalSince(resetAt) * 1000).rounded(), gap.rounded()])
                    if mainGaps.count > 200 { mainGaps.remove(at: 100) }
                }
                lastTick = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    static var snapshot: [String: Any] {
        ["counts": counts, "timings": timings, "lastPerformMs": lastPerformMs, "maxPerformMs": maxPerformMs, "maxMainGapMs": maxMainGapMs, "mainGaps": mainGaps]
    }
}

/// 只在 DEBUG：量转录各阶段的内存（design §21.16）。背景线程每 50 毫秒读一次 phys_footprint，记下每个阶段的最大值；
/// 也记每个阶段花的秒数（同一个阶段出现好几次时加起来）
final class MemoryMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var stage = "开始"   // l10n-skip
    private var order: [String] = []
    private var peaks: [String: UInt64] = [:]
    private var seconds: [String: Double] = [:]
    private var stageStarted = Date()
    private var running = true
    let baseline = MemoryMeter.footprint()

    init() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let value = Self.footprint()
                lock.withLock {
                    if peaks[stage] == nil { order.append(stage) }
                    peaks[stage] = max(peaks[stage] ?? 0, value)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    func set(stage: String) {
        lock.withLock {
            guard stage != self.stage else { return }
            closeStage()
            self.stage = stage
        }
    }

    /// 在锁里调用
    private func closeStage() {
        let now = Date()
        seconds[stage, default: 0] += now.timeIntervalSince(stageStarted)
        stageStarted = now
    }

    /// 停止量测，回传各阶段的峰值（MB，依出现顺序）、秒数和整个程序到目前为止的峰值
    func stop() -> [String: Any] {
        lock.withLock { running = false; closeStage() }
        let mb = { (value: UInt64) in Double(value) / 1_048_576 }
        return lock.withLock {
            ["baselineMB": mb(baseline),
             "stages": order.map { ["stage": $0, "peakMB": mb(peaks[$0] ?? 0), "seconds": seconds[$0] ?? 0] },
             "peakMB": mb(peaks.values.max() ?? 0), "processPeakMB": mb(Self.lifetimePeak())]
        }
    }

    static func footprint() -> UInt64 { vmInfo()?.phys_footprint ?? 0 }
    static func lifetimePeak() -> UInt64 { UInt64(vmInfo()?.ledger_phys_footprint_peak ?? 0) }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}
#endif
