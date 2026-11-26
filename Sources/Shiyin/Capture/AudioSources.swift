import AVFoundation
import CoreAudio
import Foundation
import ObjCCatch
import Observation
import os

/// 所有音源输出的统一格式：16 kHz、单声道、Float32（design §5.1）
enum CaptureFormat {
    static let sampleRate: Double = 16_000
    static let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
}

/// 「录制系统音频」的权限（design §51.1、D161）：系统没有公开的查法，用私有的 TCCAccessPreflight
/// （0 允许、1 拒绝、其他还没问过）。符号找不到（系统改了做法）时是 nil，不提示
enum SystemAudioPermission: String {
    case granted, denied, notDetermined

    static func status() -> SystemAudioPermission? {
        #if DEBUG
        if let debugOverride { return debugOverride }
        #endif
        guard let preflight else { return nil }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .notDetermined
        }
    }

    #if DEBUG
    /// -debugSystemAudioPermission、shiyinctl systempermission 盖掉查到的权限（design §51.1）
    nonisolated(unsafe) static var debugOverride = UserDefaults.standard.string(forKey: "debugSystemAudioPermission").flatMap(SystemAudioPermission.init)
    #endif

    private static let preflight: (@convention(c) (CFString, CFDictionary?) -> Int32)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let symbol = dlsym(handle, "TCCAccessPreflight") else { return nil }
        // 回传的是 32 比特的枚举，读成更宽的类型会读到寄存器高位的垃圾
        return unsafeBitCast(symbol, to: (@convention(c) (CFString, CFDictionary?) -> Int32).self)
    }()
}

/// 音源：把收到的音频转成 16 kHz 单声道后交给 `onSamples`。callback 在音频线程上，不能做重的事。
protocol AudioSource: AnyObject {
    var onSamples: (([Float]) -> Void)? { get set }
    /// 音源发现设备变了（design §20.2），任何线程都可能调用；Recorder 收到后会 `restart()`
    var onInterruption: (() -> Void)? { get set }
    func start() throws
    func stop()
    func restart() throws
}

extension AudioSource {
    func restart() throws {
        stop()
        try start()
    }
}

/// 麦克风那一声道的音源（design §38.3）：可以换设备，看得到实际在收音的是哪一支
protocol MicrophoneInput: AudioSource {
    /// 指定的输入设备 UID，空字符串是系统默认；改了之后 `restart()` 才生效
    var deviceUID: String { get set }
    /// 实际在收音的设备（指定的不在时是系统默认）；`start()` 成功后才有
    var current: AudioDevices.Device? { get }
}

/// 把任意格式的 buffer 持续转成 16 kHz 单声道（保留重采样的状态，适合串流）。
/// buffer 的格式跟上一个不同（设备在收音中换了采样率、声道数）就重建（design §50.3）
final class StreamConverter {
    private var converter: AVAudioConverter?

    /// 从第一个 buffer 的格式开始
    init() {}

    /// 先确认这个格式转得过去
    init?(from format: AVAudioFormat) {
        guard let converter = Self.make(format) else { return nil }
        self.converter = converter
    }

    private static func make(_ format: AVAudioFormat) -> AVAudioConverter? {
        let converter = AVAudioConverter(from: format, to: CaptureFormat.mono)
        converter?.downmix = true
        return converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        if converter?.inputFormat != buffer.format { converter = Self.make(buffer.format) }
        guard let converter, buffer.format.sampleRate > 0 else { return [] }
        let ratio = CaptureFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: CaptureFormat.mono, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}

/// 麦克风（AVAudioEngine）。可以指定输入设备的 UID，空字符串表示系统默认。
final class MicrophoneSource: MicrophoneInput {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?
    private var engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    var deviceUID: String
    private(set) var current: AudioDevices.Device?

    init(deviceUID: String) {
        self.deviceUID = deviceUID
    }

    /// 每次开始都用新的 engine：重新开始时重读输入格式；指定的设备不在了，新的 engine 就跟着系统默认（design §20.2）。
    /// 重新开始在 Recorder 的背景队列（design §50.2）
    func start() throws {
        let engine = AVAudioEngine()
        self.engine = engine
        let uid = deviceUID
        var failure: Error?
        // 设备的格式在这段中间改变时（蓝牙耳机切换成通话模式）AVAudioEngine 会丢 Objective-C 的例外，当成开始失败（design §50.3）
        let exception = ShiyinCatch {
            do {
                let input = engine.inputNode
                if !uid.isEmpty, let id = AudioDevices.deviceID(forUID: uid) {
                    try input.auAudioUnit.setDeviceID(id)
                }
                guard input.outputFormat(forBus: 0).sampleRate > 0 else { throw CaptureError.noInput }
                // format 给 nil：用 input node 当下的格式，不先读出来再传进去（两次之间格式变了会丢例外）；
                // 转换照每个 buffer 实际的格式
                let converter = StreamConverter()
                input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
                    let samples = converter.convert(buffer)
                    if !samples.isEmpty { self?.onSamples?(samples) }
                }
                // 接上或拔掉耳机、蓝牙换协定、采样率改变时，engine 会自己停下来并送出这个通知
                observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                    self?.onInterruption?()
                }
                engine.prepare()
                try engine.start()
                // 用系统默认时，engine 收音的可能是它自己建的聚合设备（CADefaultDeviceAggregate-<pid>-0）：
                // 名字、蓝牙的判断（R58.3）要看真的那支麦克风，也就是系统默认的输入（2026-11-15 真的录音时发现）
                let device = AudioDevices.device(id: input.auAudioUnit.deviceID)
                current = device?.isEngineAggregate == true ? AudioDevices.defaultInput() ?? device : device
            } catch {
                failure = error
            }
        }
        if let exception {
            log.error("microphone engine exception: \(exception, privacy: .public)")
            stop()
            throw CaptureError.engine(exception)
        }
        if let failure {
            stop()
            throw failure
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let engine = engine
        _ = ShiyinCatch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }
}

/// 电脑播放的声音（Core Audio process tap，macOS 14.4+，design §5.1）
final class SystemAudioSource: AudioSource {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private let queue = DispatchQueue(label: "com.weiwei.shiyin.systemaudio", qos: .userInitiated)
    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    func start() throws {
        // 排除自己（播放录音时不要录进去）
        let own = AudioDevices.processObject(pid: ProcessInfo.processInfo.processIdentifier)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: own.map { [$0] } ?? [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tapID), String(localized: "创建系统声音截取"))

        guard let outputUID = AudioDevices.defaultOutputUID() else { throw CaptureError.noOutputDevice }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: String(localized: "拾音系统声音"),
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), String(localized: "创建聚合设备"))

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd), String(localized: "读取系统声音格式"))
        guard let format = AVAudioFormat(streamDescription: &asbd), let converter = StreamConverter(from: format) else {
            throw CaptureError.unsupportedFormat
        }
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            let samples = converter.convert(buffer)
            if !samples.isEmpty { self?.onSamples?(samples) }
        }, String(localized: "创建系统声音的 IO"))
        try check(AudioDeviceStart(aggregateID, procID), String(localized: "开始截取系统声音"))
        // 默认输出换了（接上耳机、换成蓝牙喇叭）：聚合设备还绑着旧的输出，要用新的重建（design §20.2）
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onInterruption?() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, queue, listener) == noErr {
            outputListener = listener
        }
    }

    /// 一定要依序清干净，否则 HAL 可能卡住（design §5.1）
    func stop() {
        if let outputListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.defaultOutputAddress, queue, outputListener)
        }
        outputListener = nil
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr {
            stop()
            throw CaptureError.coreAudio(step, status)
        }
    }
}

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
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var samples: [Float]?
    private var position = 0
    private var stalledUntil: [Int: Double] = [:]   // 声道 → 恢复送资料的时间（systemUptime）
    /// recordflap（design §50.4）：接下来几次开始收音后 0.5 秒送出「设备变了」；在背景重新开始时要花几秒（模拟蓝牙）
    private var flapsLeft = 0
    private var slowStart: Double = 0
    /// recordzero：麦克风那一声道照常送资料、但全是 0，直到下一次 start()（模拟设备那头断了、重新连接才好）
    private var zeroMic = false

    init(url: URL, speed: Double) {
        self.url = url
        self.speed = speed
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
        let url = url, speed = speed
        task = Task.detached { [weak self] in
            guard let self else { return }
            var decoded = self.lock.withLock { self.samples }
            if decoded == nil { decoded = try? await AudioDecoder.decode(url) }
            guard let samples = decoded else { return }
            self.lock.withLock { self.samples = samples }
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
                    mirror.onSamples?(mirror.silent ? [Float](repeating: 0, count: chunk.count) : chunk)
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

enum CaptureError: LocalizedError {
    case noInput
    case noOutputDevice
    case unsupportedFormat
    case coreAudio(String, OSStatus)
    /// AVAudioEngine 丢的 Objective-C 例外（design §50.3）
    case engine(String)

    var errorDescription: String? {
        switch self {
        case .noInput: return String(localized: "找不到可以用的麦克风")
        case .noOutputDevice: return String(localized: "找不到输出设备，没办法截取系统声音")
        case .unsupportedFormat: return String(localized: "不支持这个音频格式")
        case .coreAudio(let step, let status): return String(localized: "\(step)失败（错误代码 \(status)）。请确认已允许拾音「录制系统音频」")
        case .engine(let reason): return String(localized: "麦克风没办法开始收音（\(reason)）")
        }
    }
}

/// Core Audio 设备查询
enum AudioDevices {
    struct Device: Identifiable, Hashable {
        var id: String { uid }
        var uid: String
        var name: String
        /// 连接方式（`kAudioDevicePropertyTransportType`）：蓝牙、内置、USB…
        var transport: UInt32 = 0
        /// 输入的 data source（`kAudioDevicePropertyDataSource`）：内置的麦克风是 imic，耳机孔的「外接麦克风」是 emic
        var dataSource: UInt32 = 0

        var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
        /// 这台 Mac 本身的麦克风。耳机孔的输入连接方式也是内置，要用 data source 排除（2026-11-02：插着有线耳机时，
        /// 蓝牙提示的按钮变成「改用 外接麦克风」）
        var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn && dataSource != AudioDevices.externalMicSource }
        /// AVAudioEngine 用系统默认的设备时自己建的聚合设备，不是用户看得到、选得到的麦克风
        var isEngineAggregate: Bool { uid.hasPrefix("CADefaultDeviceAggregate") }
    }

    /// 四字码 emic（外接麦克风）
    static let externalMicSource: UInt32 = 0x656D_6963

    static func inputDevices() -> [Device] {
        allDevices().compactMap { id in hasInputStreams(id) ? device(id: id) : nil }.filter { !$0.isEngineAggregate }
    }

    static func device(id: AudioDeviceID) -> Device? {
        guard id != kAudioObjectUnknown, let uid = string(id, kAudioDevicePropertyDeviceUID),
              let name = string(id, kAudioObjectPropertyName) else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
        var source: UInt32 = 0
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeInput,
                                             mElement: kAudioObjectPropertyElementMain)
        size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &source)
        return Device(uid: uid, name: name, transport: transport, dataSource: source)
    }

    /// 系统默认的输入设备
    static func defaultInput() -> Device? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else { return nil }
        return device(id: id)
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDevices().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func defaultOutputUID() -> String? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// 这台电脑的麦克风清单和系统默认（design §38.1）：接上、拔掉设备或系统换了默认就更新。
/// 录音按钮的菜单、录音画面、设置页共用
@MainActor @Observable
final class MicrophoneMonitor {
    static let shared = MicrophoneMonitor()

    private(set) var inputs: [AudioDevices.Device] = []
    private(set) var defaultInput: AudioDevices.Device?
    #if DEBUG
    /// shiyinctl fakemic：假的麦克风（只在内存，模拟录音用，design §38.7）；`fakeDefault` 是假装的系统默认
    var fakes: [AudioDevices.Device] = [] { didSet { refresh() } }
    var fakeDefault: String? { didSet { refresh() } }
    #endif

    /// 录音的音源在背景重新开始（design §50.2），模拟录音的 FileSource 在那里读这份；`refresh()` 时更新
    private nonisolated static let snapshot = OSAllocatedUnfairLock<(inputs: [AudioDevices.Device], defaultInput: AudioDevices.Device?)>(
        initialState: ([], nil))

    nonisolated static func resolveSnapshot(_ uid: String) -> AudioDevices.Device? {
        let (inputs, preset) = snapshot.withLock { $0 }
        return (uid.isEmpty ? nil : inputs.first { $0.uid == uid }) ?? preset
    }

    private init() {
        refresh()
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// 值真的变了才设（design §25）
    func refresh() {
        var list = AudioDevices.inputDevices()
        var preset = AudioDevices.defaultInput()
        #if DEBUG
        list += fakes
        if let fakeDefault { preset = list.first { $0.uid == fakeDefault } }
        #endif
        if list != inputs { inputs = list }
        if preset != defaultInput { defaultInput = preset }
        let current = (list, preset)
        Self.snapshot.withLock { $0 = current }
    }

    /// 这个设置实际会用哪一支：指定的在就用它，不在或没指定就是系统默认
    func resolve(_ uid: String) -> AudioDevices.Device? {
        (uid.isEmpty ? nil : inputs.first { $0.uid == uid }) ?? defaultInput
    }

    /// 菜单的 `.id`：清单或默认变了就换一个新的菜单（工具列的菜单创建一次就不更新）
    var signature: String { inputs.map(\.uid).joined(separator: ",") + "|" + (defaultInput?.uid ?? "") }
}
