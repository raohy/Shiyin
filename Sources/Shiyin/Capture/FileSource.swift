import Foundation

#if DEBUG
/// 只在 DEBUG：用音频档模拟音源，speed 是播放倍速（验证录音流程用，见 design §13 of v2）
final class FileSource: MicrophoneInput {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?
    /// 模拟录音的麦克风（design §38.7）：照 `MicrophoneMonitor` 的清单（含 `fakemic` 的假设备）决定是哪一支
    var deviceUID = ""
    private(set) var current: AudioDevices.Device?
    /// 模拟「麦克风＋电脑声音」时，同一段音频在同一个循环里也送给第二个声道。
    /// 两个声道各开一个 FileSource 的话，高倍速时两边的速度会不一样，造成真实设备不会有的「晚到」
    var mirror: MirroredSource?
    /// 文件送完了：之后没有资料是正常的，不是设备停了
    var onEnded: (() -> Void)?
    private let url: URL
    private let speed: Double
    /// 双声道的音档：左边送麦克风、右边送 mirror（design §97.5）；false 时混成单声道两边送一样的
    private let stereo: Bool
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var samples: [Float]?
    private var right: [Float]?
    private var position = 0
    private var stalledUntil: [Int: Double] = [:]   // 声道 → 恢复送资料的时间（systemUptime）
    /// recordflap（design §50.4）：接下来几次开始收音后 0.5 秒送出「设备变了」；在背景重新开始时要花几秒（模拟蓝牙）
    private var flapsLeft = 0
    private var slowStart: Double = 0
    /// recordzero：麦克风那一声道照常送资料、但全是 0，直到下一次 start()（模拟设备那头断了、重新连接才好）
    private var zeroMic = false

    init(url: URL, speed: Double, stereo: Bool = false) {
        self.url = url
        self.speed = speed
        self.stereo = stereo
    }

    /// 从上次停下的位置接着送，所以 restart()（stop 再 start）等于继续送
    func start() throws {
        let uid = deviceUID
        // 重新开始在 Recorder 的背景队列（design §50.2）：那里读麦克风清单的快照
        current = Thread.isMainThread ? MainActor.assumeIsolated { MicrophoneMonitor.shared.resolve(uid) } : MicrophoneMonitor.resolveSnapshot(uid)
        let (flap, slow) = lock.withLock { () -> (Bool, Double) in
            defer { flapsLeft = max(0, flapsLeft - 1) }
            zeroMic = false
            return (flapsLeft > 0, slowStart)
        }
        if slow > 0 && !Thread.isMainThread { Thread.sleep(forTimeInterval: slow) }
        if flap {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.onInterruption?() }
        }
        let url = url, speed = speed, stereo = stereo
        task = Task.detached { [weak self] in
            guard let self else { return }
            var (decoded, right) = self.lock.withLock { (self.samples, self.right) }
            if decoded == nil {
                if stereo, let channels = try? await AudioDecoder.decodeChannels(url), channels.count == 2 {
                    (decoded, right) = (channels[0], channels[1])
                } else {
                    decoded = try? await AudioDecoder.decode(url)
                }
            }
            guard let samples = decoded else { return }
            self.lock.withLock { (self.samples, self.right) = (samples, right) }
            let chunk = Int(CaptureFormat.sampleRate / 10)    // 0.1 秒一段
            while !Task.isCancelled {
                let (start, stalled, zeroMic) = self.lock.withLock { () -> (Int, Set<Int>, Bool) in
                    let now = ProcessInfo.processInfo.systemUptime
                    return (self.position, Set(self.stalledUntil.filter { $0.value > now }.keys), self.zeroMic)
                }
                guard start < samples.count else {
                    self.onEnded?()
                    return
                }
                let end = min(samples.count, start + chunk)
                let chunk = Array(samples[start..<end])
                // 先记下位置再送：restart() 时新的 task 不会重送同一段
                self.lock.withLock { self.position = end }
                // 停住的声道照样往前走（时间在过），只是没有送出资料，跟真的设备停了一样
                if !stalled.contains(0) { self.onSamples?(zeroMic ? [Float](repeating: 0, count: chunk.count) : chunk) }
                if !stalled.contains(1), let mirror = self.mirror {
                    // 电脑声音那一声道全是 0：模拟「录制系统音频」被拒绝（design §51.1）
                    mirror.onSamples?(mirror.silent ? [Float](repeating: 0, count: chunk.count) : right.map { Array($0[start..<min($0.count, end)]) } ?? chunk)
                }
                try? await Task.sleep(for: .seconds(0.1 / speed))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// recordstall：这个声道停止送资料几秒（nil 是马上恢复）。restart() 不会提早恢复，模拟设备真的停了（design §20.2）
    func stall(channel: Int, seconds: Double?) {
        lock.withLock { stalledUntil[channel] = seconds.map { ProcessInfo.processInfo.systemUptime + $0 } }
    }

    /// recordzero：麦克风那一声道从现在起全是 0，下一次 start()（重新连接）才恢复
    func sendZeros() {
        lock.withLock { zeroMic = true }
    }

    /// recordflap：接下来 times 次开始收音后都送出「设备变了」，每次在背景重新开始花 seconds 秒；马上先送一次（design §50.4）
    func flap(times: Int, seconds: Double) {
        lock.withLock { (flapsLeft, slowStart) = (times, seconds) }
        onInterruption?()
    }
}

/// 只负责接收 FileSource 转送的音频，自己不产生资料
final class MirroredSource: AudioSource {
    var onSamples: (([Float]) -> Void)?
    /// 送全是 0 的音频（record-sim 的第三个参数 2）
    var silent = false
    var onInterruption: (() -> Void)?
    func start() throws {}
    func stop() {}
}
#endif
