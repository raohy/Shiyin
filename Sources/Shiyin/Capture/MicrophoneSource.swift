import AVFoundation
import CoreAudio
import os

/// 麦克风：用 Core Audio 的 IO proc 直接向那支麦克风收（design §50.6、D228）。可以指定输入设备的 UID，空字符串表示系统默认。
/// 不用 AVAudioEngine：engine 跟系统默认时收的是「默认输入＋默认输出」的聚合设备，输出一变、别的 app 开关语音处理（在线会议）
/// 都会让它停下来，只能整个重开，麦克风一直关掉又打开（GitHub #8、#34、#37）。IO proc 在格式变了时照样送资料：
/// 声道数照每次收到的 buffer、采样率听设备的变化；只有设备不在了、跟着的系统默认换了才要重新开始
final class MicrophoneSource: MicrophoneInput {
    private let callbacks = SourceCallbacks("microphone")
    var onSamples: (([Float]) -> Void)? {
        get { callbacks.onSamples }
        set { callbacks.onSamples = newValue }
    }
    var onInterruption: (() -> Void)? {
        get { callbacks.onInterruption }
        set { callbacks.onInterruption = newValue }
    }
    /// 录音画面换麦克风时在主线程改，重新开始在 Recorder 的背景队列读（那时可能正好在重新连接）：用锁
    private let chosenUID: OSAllocatedUnfairLock<String>
    var deviceUID: String {
        get { chosenUID.withLock { $0 } }
        set { chosenUID.withLock { $0 = newValue } }
    }
    private(set) var current: AudioDevices.Device?
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// 输入串流的格式、采样率换成设备现在的；声道数照每次 IO 实际的 buffer。每次开始都换一个新的：
    /// 旧设备的监听在拿掉的同时可能还在跑，不会把旧设备的格式写进新的这一份
    private var format = OSAllocatedUnfairLock<AudioStreamBasicDescription?>(initialState: nil)
    private var listeners: [PropertyListener] = []
    private let queue = DispatchQueue(label: "com.weiwei.shiyin.microphone", qos: .userInitiated)

    init(deviceUID: String) {
        chosenUID = OSAllocatedUnfairLock(initialState: deviceUID)
    }

    /// IO proc 不会跟着对象消失（engine 会），没停的话麦克风一直开着
    deinit {
        stop()
    }

    /// 指定的设备不在了就用系统默认（design §20.2）。重新开始在 Recorder 的背景队列（design §50.2）
    func start() throws {
        let uid = deviceUID
        let chosen = uid.isEmpty ? nil : AudioDevices.deviceID(forUID: uid)
        guard let id = chosen ?? AudioDevices.defaultInputID(), let initial = Self.inputFormat(id) else { throw CaptureError.noInput }
        deviceID = id
        let shared = OSAllocatedUnfairLock<AudioStreamBasicDescription?>(initialState: initial)
        format = shared
        let callbacks = self.callbacks
        let reader = InputReader()
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, id, queue) { _, input, _, _, _ in
            guard let format = shared.withLock({ $0 }) else { return }
            let samples = reader.read(input, format: format)
            if !samples.isEmpty { callbacks.onSamples?(samples) }
        })
        if let procID { Self.inputOnly(id, procID) }
        try check(AudioDeviceStart(id, procID))
        // 采样率、声道数变了（别的 app 开关语音处理时内置麦克风 1 声道⇄3 声道、在「音频 MIDI 设置」改）：照新的格式解读，不重新开始。
        // 设备的通知可能比串流的格式早到，串流的也听
        let refresh = { Self.refreshFormat(id, into: shared) }
        listen(id, kAudioDevicePropertyNominalSampleRate, refresh)
        listen(id, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput, refresh)
        let stream = Self.inputStream(id)
        if let stream { listen(stream, kAudioStreamPropertyVirtualFormat, refresh) }
        // 设备不在了、输入的串流换了或没了（蓝牙耳机换回听音乐的协定）：重新开始，接上现在的系统默认
        listen(id, kAudioDevicePropertyDeviceIsAlive) {
            if !AudioDevices.isAlive(id) { callbacks.interrupted("device \(id) gone") }
        }
        listen(id, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput) {
            if Self.inputStream(id) != stream { callbacks.interrupted("device \(id) input streams changed") }
        }
        // 同一个设备换了输入来源（插上有线耳机，内置的换成「外接麦克风」）：重新开始，正在收音的是哪一支（内置、蓝牙的判断）跟着更新
        listen(id, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeInput) {
            callbacks.interrupted("device \(id) data source changed")
        }
        // 跟着系统默认时，默认的输入换了（接上耳机、蓝牙耳机切换）
        if chosen == nil {
            listen(AudioHAL.system, kAudioHardwarePropertyDefaultInputDevice) {
                if AudioDevices.defaultInputID() != id { callbacks.interrupted("default input changed from \(id)") }
            }
        }
        current = AudioDevices.device(id: id)
        log.info("microphone started: device \(id), \(Int(initial.mSampleRate)) Hz \(initial.mChannelsPerFrame) ch")
    }

    func stop() {
        listeners.forEach { $0.remove() }
        listeners = []
        if deviceID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        deviceID = AudioObjectID(kAudioObjectUnknown)
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ action: @escaping () -> Void) {
        if let listener = PropertyListener(object, selector, scope: scope, action: action) { listeners.append(listener) }
    }

    /// 格式跟正在用的不同就换掉
    private static func refreshFormat(_ id: AudioObjectID, into format: OSAllocatedUnfairLock<AudioStreamBasicDescription?>) {
        guard let updated = inputFormat(id) else { return }
        let previous = format.withLock { (current: inout AudioStreamBasicDescription?) -> AudioStreamBasicDescription? in
            guard let old = current, old.mSampleRate != updated.mSampleRate || old.mChannelsPerFrame != updated.mChannelsPerFrame
                    || old.mFormatFlags != updated.mFormatFlags || old.mBitsPerChannel != updated.mBitsPerChannel
                    || old.mBytesPerFrame != updated.mBytesPerFrame else { return nil }
            current = updated
            return old
        }
        if let previous {
            log.info("microphone format changed: \(Int(previous.mSampleRate)) Hz \(previous.mChannelsPerFrame) ch → \(Int(updated.mSampleRate)) Hz \(updated.mChannelsPerFrame) ch")
        }
    }

    #if DEBUG
    /// 验证用（design §50.6）：正在用的格式
    var debugFormat: [String: Double] {
        let format = format.withLock { $0 }
        return ["rate": format?.mSampleRate ?? 0, "channels": Double(format?.mChannelsPerFrame ?? 0)]
    }
    #endif

    /// 第一个输入串流；没有是 nil
    private static func inputStream(_ id: AudioObjectID) -> AudioObjectID? {
        AudioHAL.object(id, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
    }

    /// 第一个输入串流的格式（IO proc 收到的就是这个），采样率照设备现在的；没有输入串流是 nil
    private static func inputFormat(_ id: AudioObjectID) -> AudioStreamBasicDescription? {
        guard let stream = inputStream(id),
              var asbd = AudioHAL.value(stream, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self),
              asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        if let rate = AudioDevices.nominalRate(id), rate > 0 { asbd.mSampleRate = rate }
        return asbd.mSampleRate > 0 ? asbd : nil
    }

    /// 只收输入：输入输出在同一个设备上时（USB 耳机、蓝牙耳机的通话模式），这个 IO proc 不用输出那一端，不让它跟着跑。
    /// `kAudioDevicePropertyIOProcStreamUsage` 是不定长度的结构：前面是 IO proc 和串流数，后面每个串流一个开关
    private static func inputOnly(_ id: AudioObjectID, _ proc: AudioDeviceIOProcID) {
        var address = AudioHAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<AudioHardwareIOProcStreamUsage>.size else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr, usage.pointee.mNumberStreams > 0,
              let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) else { return }
        let count = Int(usage.pointee.mNumberStreams)
        raw.advanced(by: offset).bindMemory(to: UInt32.self, capacity: count).update(repeating: 0, count: count)
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, size, raw)
        log.info("microphone: output streams off for device \(id) (\(count), status \(status))")
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr {
            stop()
            throw CaptureError.microphone(status)
        }
    }
}

/// 把麦克风 IO proc 收到的 buffer 转成 16 kHz 单声道（只在麦克风的 IO 队列上用）。声道数照这次的 buffer：一个 buffer 是交错的
/// N 声道；好几个单声道的 buffer（不交错，或设备有好几个单声道的输入串流）都当成这支麦克风的声道；好几个多声道的串流只用第一个。
/// 自己混成单声道再交给 StreamConverter：超过 2 声道时 AVAudioFormat 要另外给声道配置，AVAudioConverter 的 downmix 也只输出 0
/// （别的 app 开语音处理时内置麦克风是 3 声道）。不是 32 比特浮点的（少见）先转成同样声道数的浮点
private final class InputReader {
    private typealias Channel = (data: UnsafePointer<Float>, stride: Int)
    private let converter = StreamConverter()
    /// 两个单声道 buffer 轮流用（IO 大约每 10 毫秒一次，不要每次配内存）：转换器还没读完上一个时不会被这一次覆写
    private var monos: [AVAudioPCMBuffer?] = [nil, nil]
    private var slot = 0
    /// 超过 2 声道时每个声道平滑后的音量、正在平均的声道（louder）
    private var power: [Float] = []
    private var included: Set<Int> = []
    /// 整数格式换成浮点用的转换器（输入格式变了才重建）
    private var toFloat: (input: AVAudioFormat, converter: AVAudioConverter)?

    func read(_ input: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) -> [Float] {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, first.mNumberChannels > 0, first.mDataByteSize > 0 else { return [] }
        let separate = list.count > 1 && list.allSatisfy { $0.mNumberChannels == 1 }
        let buffers = separate ? Array(list) : [first]
        let channels = separate ? buffers.count : Int(first.mNumberChannels)
        // 每个声道：资料的开头和样本之间的间隔（不交错是各自的 buffer、间隔 1；交错是同一个 buffer、间隔声道数）
        var sources: [Channel] = []
        let frames: Int
        var floats: AVAudioPCMBuffer?   // 整数格式换成的浮点，用完才能放掉
        if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
            if separate {
                for item in buffers { if let data = item.mData { sources.append((UnsafePointer(data.assumingMemoryBound(to: Float.self)), 1)) } }
            } else if let data = first.mData {
                let base = UnsafePointer(data.assumingMemoryBound(to: Float.self))
                for c in 0..<channels { sources.append((base + c, channels)) }
            }
            frames = buffers.map { Int($0.mDataByteSize) / MemoryLayout<Float>.size / (separate ? 1 : channels) }.min() ?? 0
        } else {
            floats = floatCopy(buffers, channels: channels, format: format)
            guard let floats, let data = floats.floatChannelData else { return [] }
            for c in 0..<channels { sources.append((UnsafePointer(data[c]), 1)) }
            frames = Int(floats.frameLength)
        }
        guard frames > 0, !sources.isEmpty, let buffer = monoBuffer(rate: format.mSampleRate, frames: frames),
              let out = buffer.floatChannelData?[0] else { return [] }
        let used = sources.count > 2 ? louder(sources, frames: frames) : sources
        let scale = 1 / Float(used.count)
        out.update(repeating: 0, count: frames)
        for source in used {
            for i in 0..<frames { out[i] += source.data[i * source.stride] * scale }
        }
        withExtendedLifetime(floats) {}
        return converter.convert(buffer)
    }

    /// 超过 2 声道时只平均跟最大声的差 20 dB 以内的声道：多输入的录音界面只有一个孔接麦克风时，不会被其他没接的声道稀释；
    /// 别的 app 开语音处理时内置麦克风的 3 个收音孔差不多大声，照样平均。音量平滑约 0.2 秒、加上迟滞（低于最大的 1/300 才拿掉，
    /// 回到 1/100 以上才加回来），不会每个 buffer 换一次、大小声一跳一跳
    private func louder(_ sources: [Channel], frames: Int) -> [Channel] {
        if power.count != sources.count {
            power = Array(repeating: 0, count: sources.count)
            included = Set(sources.indices)
        }
        for (c, source) in sources.enumerated() {
            var sum: Float = 0
            for i in 0..<frames {
                let v = source.data[i * source.stride]
                sum += v * v
            }
            power[c] += (sum / Float(frames) - power[c]) * 0.05
        }
        guard let peak = power.max(), peak > 0 else { return sources }
        for c in sources.indices {
            if power[c] < peak / 300 { included.remove(c) } else if power[c] >= peak / 100 { included.insert(c) }
        }
        let chosen = sources.indices.filter { included.contains($0) }.map { sources[$0] }
        return chosen.isEmpty ? sources : chosen
    }

    private func monoBuffer(rate: Double, frames: Int) -> AVAudioPCMBuffer? {
        slot ^= 1
        if let mono = monos[slot], mono.format.sampleRate == rate, Int(mono.frameCapacity) >= frames {
            mono.frameLength = AVAudioFrameCount(frames)
            return mono
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 4096))) else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        monos[slot] = buffer
        return buffer
    }

    /// 整数格式（少见）：用 AVAudioConverter 换成同样声道数、不交错的 32 比特浮点（不混音）。超过 2 声道给「依序的独立声道」配置
    private func floatCopy(_ buffers: [AudioBuffer], channels: Int, format: AudioStreamBasicDescription) -> AVAudioPCMBuffer? {
        var asbd = format
        let separate = buffers.count > 1
        let sampleBytes = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            ? format.mBytesPerFrame : format.mBytesPerFrame / max(1, format.mChannelsPerFrame)
        asbd.mChannelsPerFrame = UInt32(channels)
        if separate { asbd.mFormatFlags |= kAudioFormatFlagIsNonInterleaved } else { asbd.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved }
        asbd.mBytesPerFrame = separate ? sampleBytes : sampleBytes * UInt32(channels)
        asbd.mFramesPerPacket = 1
        asbd.mBytesPerPacket = asbd.mBytesPerFrame
        let layout = channels > 2 ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) : nil
        guard let input = layout.map({ AVAudioFormat(streamDescription: &asbd, channelLayout: $0) }) ?? AVAudioFormat(streamDescription: &asbd) else { return nil }
        if toFloat?.input != input {
            let output = layout.map { AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: asbd.mSampleRate, interleaved: false, channelLayout: $0) }
                ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: asbd.mSampleRate, channels: AVAudioChannelCount(channels), interleaved: false)
            guard let output, let converter = AVAudioConverter(from: input, to: output) else { return nil }
            toFloat = (input, converter)
        }
        guard let (input, converter) = toFloat else { return nil }
        let list = AudioBufferList.allocate(maximumBuffers: buffers.count)
        defer { free(list.unsafeMutablePointer) }
        for (i, item) in buffers.enumerated() { list[i] = item }
        guard let source = AVAudioPCMBuffer(pcmFormat: input, bufferListNoCopy: list.unsafePointer, deallocator: nil),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: source.frameLength) else { return nil }
        do { try converter.convert(to: output, from: source) } catch { return nil }
        return output
    }
}
