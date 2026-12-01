import CoreAudio
import Foundation
import Observation
import os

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
    }

    /// 四字码 emic（外接麦克风）
    static let externalMicSource: UInt32 = 0x656D_6963

    static func inputDevices() -> [Device] {
        allDevices().compactMap { id in hasInputStreams(id) ? device(id: id) : nil }
    }

    static func device(id: AudioDeviceID) -> Device? {
        guard id != kAudioObjectUnknown, let uid = AudioHAL.string(id, kAudioDevicePropertyDeviceUID),
              let name = AudioHAL.string(id, kAudioObjectPropertyName) else { return nil }
        return Device(uid: uid, name: name, transport: AudioHAL.value(id, kAudioDevicePropertyTransportType, as: UInt32.self) ?? 0,
                      dataSource: AudioHAL.value(id, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeInput, as: UInt32.self) ?? 0)
    }

    /// 设备还在（没有拔掉、蓝牙没有断）
    static func isAlive(_ id: AudioObjectID) -> Bool {
        (AudioHAL.value(id, kAudioDevicePropertyDeviceIsAlive, as: UInt32.self) ?? 0) != 0
    }

    /// 系统默认的输入设备
    static func defaultInput() -> Device? {
        defaultInputID().flatMap(device(id:))
    }

    /// 设备现在的采样率
    static func nominalRate(_ id: AudioObjectID) -> Double? {
        AudioHAL.value(id, kAudioDevicePropertyNominalSampleRate, as: Float64.self)
    }

    static func defaultInputID() -> AudioDeviceID? {
        AudioHAL.object(AudioHAL.system, kAudioHardwarePropertyDefaultInputDevice)
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDevices().first { AudioHAL.string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static func defaultOutputUID() -> String? {
        AudioHAL.object(AudioHAL.system, kAudioHardwarePropertyDefaultOutputDevice).flatMap { AudioHAL.string($0, kAudioDevicePropertyDeviceUID) }
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioHAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(AudioHAL.system, &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func allDevices() -> [AudioDeviceID] {
        AudioHAL.objects(AudioHAL.system, kAudioHardwarePropertyDevices)
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        !AudioHAL.objects(id, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput).isEmpty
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
            var address = AudioHAL.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioHAL.system, &address, .main) { [weak self] _, _ in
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

    /// 菜单的 `.id`：清单或默认变了就换一个新的菜单（工具列的菜单建立一次就不更新）
    var signature: String { inputs.map(\.uid).joined(separator: ",") + "|" + (defaultInput?.uid ?? "") }
}
