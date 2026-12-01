import CoreAudio
import Foundation

/// Core Audio 对象的属性（AudioObjectGetPropertyData 的样板）：读不到是 nil
enum AudioHAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// 固定大小、可以直接复制的值（UInt32、Float64、AudioObjectID、AudioStreamBasicDescription）。
    /// 数组的属性只给一个的空间时 HAL 回传第一个（例如第一个输入串流）
    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, as type: T.Type = T.self) -> T? {
        guard object != kAudioObjectUnknown else { return nil }
        var address = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, raw) == noErr, Int(size) == MemoryLayout<T>.size else { return nil }
        return raw.load(as: T.self)
    }

    /// 对象编号，0（kAudioObjectUnknown）当成没有
    static func object(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectID? {
        value(object, selector, scope: scope, as: AudioObjectID.self).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// 长度不定的对象编号数组（设备、串流）
    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

/// Core Audio 属性的监听（design §50.6）：用函数指针的 API。区块版的在 Swift 里拿不掉：`AudioObjectRemovePropertyListenerBlock`
/// 回传成功、通知照来（连同一个 `let` 常数也一样，2026-11-30 实测），重新开始后旧设备的监听还在，会对已经换掉的设备送「设备变了」。
/// 通知在 HAL 自己的线程上。注册期间自己留着（HAL 拿着指向它的指针），`remove()` 之后才放掉
final class PropertyListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let action: () -> Void
    private var registered = false

    init?(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          action: @escaping () -> Void) {
        self.object = object
        address = AudioHAL.address(selector, scope)
        self.action = action
        let context = Unmanaged.passRetained(self)
        guard AudioObjectAddPropertyListener(object, &address, Self.proc, context.toOpaque()) == noErr else {
            context.release()
            return nil
        }
        registered = true
    }

    func remove() {
        guard registered else { return }
        registered = false
        let context = Unmanaged.passUnretained(self)
        AudioObjectRemovePropertyListener(object, &address, Self.proc, context.toOpaque())
        // 拿掉的同时 HAL 的线程可能正在跑这个监听：等一下才放掉，不然回呼跑到一半对象就没了
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { context.release() }
    }

    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, data in
        if let data { Unmanaged<PropertyListener>.fromOpaque(data).takeUnretainedValue().action() }
        return noErr
    }
}
