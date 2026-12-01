import AVFoundation
import CoreAudio
import os

/// 电脑播放的声音（Core Audio process tap，macOS 14.4+，design §5.1）
final class SystemAudioSource: AudioSource {
    private let callbacks = SourceCallbacks("system audio")
    var onSamples: (([Float]) -> Void)? {
        get { callbacks.onSamples }
        set { callbacks.onSamples = newValue }
    }
    var onInterruption: (() -> Void)? {
        get { callbacks.onInterruption }
        set { callbacks.onInterruption = newValue }
    }
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// 默认输出、采样率、tap 格式的监听
    private var listeners: [PropertyListener] = []
    /// IO 收到的资料照这个格式解读。输出设备换了采样率（蓝牙耳机切换成通话模式、在「音频 MIDI 设置」改）时 tap 的格式跟着变，
    /// 监听到就换成新的；不换的话资料被当成旧的采样率，电脑声音录起来会变快或变慢（design §50.5；GitHub #33）。
    /// 每次开始都换一个新的（同麦克风）
    private var format = OSAllocatedUnfairLock<AVAudioFormat?>(initialState: nil)
    private let queue = DispatchQueue(label: "com.weiwei.shiyin.systemaudio", qos: .userInitiated)

    /// 没停的话 tap 和聚合设备一直留着（同麦克风）
    deinit {
        stop()
    }

    func start() throws {
        // 排除自己（播放录音时不要录进去）
        let own = AudioDevices.processObject(pid: ProcessInfo.processInfo.processIdentifier)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: own.map { [$0] } ?? [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tapID), String(localized: "建立系统声音截取"))

        guard let outputUID = AudioDevices.defaultOutputUID() else {
            stop()
            throw CaptureError.noOutputDevice
        }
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
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), String(localized: "建立聚合设备"))

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioHAL.address(kAudioTapPropertyFormat)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd), String(localized: "读取系统声音格式"))
        let tapRate = asbd.mSampleRate
        // 资料照聚合设备的采样率送来（跟着输出设备），tap 的格式不一定跟着变（design §50.5）
        if let rate = AudioDevices.nominalRate(aggregateID), rate > 0 { asbd.mSampleRate = rate }
        guard let format = AVAudioFormat(streamDescription: &asbd), let converter = StreamConverter(from: format) else {
            stop()
            throw CaptureError.unsupportedFormat
        }
        log.info("system audio format: tap \(Int(tapRate)) Hz, device \(Int(asbd.mSampleRate)) Hz")
        let shared = OSAllocatedUnfairLock<AVAudioFormat?>(initialState: format)
        self.format = shared
        let callbacks = self.callbacks
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { _, input, _, _, _ in
            // 格式换了时 converter 自己重建（StreamConverter 看每个 buffer 的格式）
            guard let format = shared.withLock({ $0 }),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            let samples = converter.convert(buffer)
            if !samples.isEmpty { callbacks.onSamples?(samples) }
        }, String(localized: "建立系统声音的 IO"))
        try check(AudioDeviceStart(aggregateID, procID), String(localized: "开始截取系统声音"))
        // 默认输出换了（接上耳机、换成蓝牙喇叭）：聚合设备还绑着旧的输出，要用新的重建（design §20.2）
        let output = PropertyListener(AudioHAL.system, kAudioHardwarePropertyDefaultOutputDevice) {
            callbacks.interrupted("default output changed")
        }
        // 输出设备换了采样率：聚合设备的采样率跟着变，照新的采样率解读（不用重新连接，录音不中断）。tap 的格式也听，哪个先到都一样
        let (tap, device) = (tapID, aggregateID)
        let refresh = { Self.refreshFormat(tap: tap, aggregate: device, into: shared) }
        listeners = [output, PropertyListener(tapID, kAudioTapPropertyFormat, action: refresh),
                     PropertyListener(aggregateID, kAudioDevicePropertyNominalSampleRate, action: refresh)].compactMap { $0 }
    }

    /// tap 的格式配上聚合设备现在的采样率，跟正在用的不同就换掉
    private static func refreshFormat(tap: AudioObjectID, aggregate: AudioObjectID, into format: OSAllocatedUnfairLock<AVAudioFormat?>) {
        guard var asbd = tapFormat(tap) else { return }
        let tapRate = asbd.mSampleRate
        if let rate = AudioDevices.nominalRate(aggregate), rate > 0 { asbd.mSampleRate = rate }
        guard let updated = AVAudioFormat(streamDescription: &asbd) else { return }
        let previous = format.withLock { (current: inout AVAudioFormat?) -> Double? in
            guard current != updated else { return nil }
            defer { current = updated }
            return current?.sampleRate ?? 0
        }
        if let previous { log.info("system audio format changed: \(Int(previous)) Hz → \(Int(updated.sampleRate)) Hz (tap \(Int(tapRate)) Hz)") }
    }

    #if DEBUG
    /// 验证用（design §50.4）：正在用的采样率。不在主线程读 HAL 的属性（重新连接时会等很久）
    var debugFormat: [String: Double] { ["rate": format.withLock { $0?.sampleRate } ?? 0] }
    #endif

    /// tap 现在的格式
    private static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        AudioHAL.value(tap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self)
    }

    /// 一定要依序清干净，否则 HAL 可能卡住（design §5.1）
    func stop() {
        listeners.forEach { $0.remove() }
        listeners = []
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
