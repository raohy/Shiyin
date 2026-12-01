import AVFoundation
import Foundation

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

/// 音源的 IO proc 和 Core Audio 监听的回呼只拿这个、不拿音源本身（design §50.6）：回呼不会暂时留住音源，
/// 音源的 deinit 不会跑在 IO 队列或 HAL 的线程上、在自己的回呼里停掉自己
final class SourceCallbacks {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?
    /// log 里的名字（microphone、system audio）
    private let name: String

    init(_ name: String) { self.name = name }

    /// 设备变了、要重新开始：log 写原因（只有设备编号）
    func interrupted(_ reason: String) {
        log.info("\(self.name, privacy: .public) interrupted: \(reason, privacy: .public)")
        onInterruption?()
    }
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

enum CaptureError: LocalizedError {
    case noInput
    case noOutputDevice
    case unsupportedFormat
    case coreAudio(String, OSStatus)
    /// 麦克风的 IO proc 建不起来、开始不了（design §50.6）
    case microphone(OSStatus)

    var errorDescription: String? {
        switch self {
        case .noInput: return String(localized: "找不到可以用的麦克风")
        case .noOutputDevice: return String(localized: "找不到输出设备，没办法截取系统声音")
        case .unsupportedFormat: return String(localized: "不支持这个音频格式")
        case .coreAudio(let step, let status): return String(localized: "\(step)失败（错误代码 \(status)）。请确认已允许拾音「录制系统音频」")
        case .microphone(let status): return String(localized: "麦克风没办法开始收音（错误代码 \(status)）")
        }
    }
}
