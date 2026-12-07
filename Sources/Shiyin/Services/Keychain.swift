import Foundation
import os
import Security

/// API key 存在 macOS 钥匙串（design §8.4、N6），不写进文件或 log
enum Keychain {
    /// 自签、ad-hoc 的拾音存的地方
    static let legacyService = "com.weiwei.shiyin.apikey"
    /// Developer ID 版存的地方（design §112.4）：旧的项目只信任自签证书，换了签名可能取代、删不掉，所以另开一个
    static let newService = "com.weiwei.shiyin.keys"
    /// 只有 Developer ID 签的拾音用新的；自签版不能先搬（自签版建的新项目，Developer ID 版一样可能取代不了）
    static let usesNewService = CodeSignature.isDeveloperID
    /// 这一版读写的地方
    static var service: String { usesNewService ? newService : legacyService }
    /// 不再读旧项目的账号（design §112.4）：搬过、存过、删过之后，旧的删不掉也不能又读回来
    static let legacyRetiredKey = "keychainLegacyRetired"

    /// 读不到、存不进去的原因（design §22.1、R21.2、R21.4）
    enum AccessError: LocalizedError {
        /// macOS 没有允许：用户按「拒绝」、关掉确认窗口
        case denied
        /// 钥匙串里有旧的 key，macOS 不让这一版取代
        case duplicate(String)
        case readFailed(OSStatus)
        case writeFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .denied:
                return String(localized: "macOS 没有让拾音读取钥匙串里的 API key。再试一次时，系统询问就输入这台 Mac 的登录密码（不是 API key），按「永远允许」；或到设置 → 整理工具重新粘贴 key。")
            case .duplicate(let account):
                return String(localized: "钥匙串里已经有旧的 key，macOS 没有让拾音取代它。请打开「钥匙串访问」，删除「拾音 API key（\(account)）」后再存一次。")
            case .readFailed(let status):
                return String(localized: "读取钥匙串里的 API key 失败（错误 \(Int(status))）")
            case .writeFailed(let status):
                return String(localized: "没办法把 API key 存进钥匙串（错误 \(Int(status))）")
            }
        }
    }

    /// 读到的 key 记在内存，拾音开着时同一个 key 只问钥匙串一次（design §22.1、D36）
    private static let cache = OSAllocatedUnfairLock(initialState: [String: String]())

    #if DEBUG
    /// shiyinctl llmkey：测试用的 key 只放内存，不写进钥匙串（design §19.5）
    nonisolated(unsafe) static var debugKeys: [String: String] = [:]
    /// shiyinctl keychainsim：模拟钥匙串回「拒绝」或「已经有旧的」（design §22.1）
    nonisolated(unsafe) static var debugSimulated: [String: String] = [:]
    /// 实际查钥匙串的次数（验证缓存用）
    nonisolated(unsafe) static var debugReads = 0
    /// llmkey、keychainsim 改了之后，记在内存的 key 要清掉
    static func debugForget(_ account: String) { cache.withLock { $0[account] = nil } }
    /// DEBUG 版默认不读真的钥匙串：每次重建签名都不同，读用户存的 key 会跳出系统的访问确认（design §20.7）。
    /// 要测钥匙串时用启动参数 -debugRealKeychain YES
    static var usesRealKeychain: Bool { UserDefaults.standard.bool(forKey: "debugRealKeychain") }

    /// shiyinctl keychainprobe：这个账号在新、旧的地方有没有、记成不再读了没、读不读得到（不含 key 本身，design §112.4 的验证）
    static func debugProbe(_ account: String) -> [String: Any] {
        var result: [String: Any] = ["usesNewService": usesNewService, "new": has(newService, account),
                                     "legacy": has(legacyService, account), "retired": isRetired(account)]
        do { result["read"] = try read(account) != nil ? "found" : "none" } catch { result["read"] = "\(error)" }
        return result
    }
    #endif

    /// 读出 key：没存回传 nil；macOS 没允许或其他错误丢出 AccessError
    static func read(_ account: String) throws -> String? {
        if let key = cache.withLock({ $0[account] }) { return key }
        #if DEBUG
        debugReads += 1
        if !usesRealKeychain || debugSimulated[account] != nil || debugKeys[account] != nil {
            if debugSimulated[account] == "denied" { throw AccessError.denied }
            guard let key = debugKeys[account] else { return nil }
            cache.withLock { $0[account] = key }
            return key
        }
        #endif
        if let key = try copy(service, account) {
            cache.withLock { $0[account] = key }
            return key
        }
        // Developer ID 版：新的没有就读旧的（macOS 会问一次），读到就搬进新的、试着删旧的，之后不再读旧的
        guard usesNewService, !isRetired(account), let key = try copy(legacyService, account) else { return nil }
        let status = add(newService, account, key)
        if status == errSecSuccess {
            retire(account)
            remove(legacyService, account)
        } else {
            // 搬不进去：这次照样用读到的，下次打开再搬（账号名称、状态码，不含 key）
            log.error("keychain move to new service failed: \(account, privacy: .public) \(Int(status))")
        }
        cache.withLock { $0[account] = key }
        return key
    }

    private static func copy(_ service: String, _ account: String) throws -> String? {
        var item: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecNoAccessForItem:
            throw AccessError.denied
        default:
            throw AccessError.readFailed(status)
        }
    }

    private static func isRetired(_ account: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: legacyRetiredKey)?.contains(account) == true
    }

    private static func retire(_ account: String) {
        let retired = UserDefaults.standard.stringArray(forKey: legacyRetiredKey) ?? []
        if !retired.contains(account) { UserDefaults.standard.set(retired + [account], forKey: legacyRetiredKey) }
    }

    /// 不需要分辨原因的地方用：读不到就是 nil
    /// 存或删 key 的次数（只在内存）：整理工具设置的指纹用，换了 key 就解除暂停（design §34.4）
    nonisolated(unsafe) static var generation = 0 {
        didSet { NotificationCenter.default.post(name: .summarizerStateChanged, object: nil) }
    }

    static func get(_ account: String) -> String? {
        try? read(account)
    }

    /// 有没有存这个 key：只读属性、不读内容。读内容要解密，换了签名会跳出系统的访问确认；只读属性不会（design §20.7、R18.7）
    static func exists(_ account: String) -> Bool {
        #if DEBUG
        if debugKeys[account] != nil || debugSimulated[account] != nil { return true }
        guard usesRealKeychain else { return false }
        #endif
        return has(service, account) || (usesNewService && !isRetired(account) && has(legacyService, account))
    }

    private static func has(_ service: String, _ account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// 存 key（空字符串等于删除）；存不进去丢出 AccessError
    static func set(_ account: String, _ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { generation += 1 }   // 存好之后才通知（通知里会查 exists）
        #if DEBUG
        if debugSimulated[account] == "duplicate" { throw AccessError.duplicate(account) }
        // 没加 -debugRealKeychain 时只存在内存：不能写进、删掉用户真的钥匙串（design §20.7）
        if !usesRealKeychain {
            debugKeys[account] = trimmed.isEmpty ? nil : trimmed
            cache.withLock { $0[account] = trimmed.isEmpty ? nil : trimmed }
            return
        }
        #endif
        delete(account)
        guard !trimmed.isEmpty else { return }
        let status = add(service, account, trimmed)
        switch status {
        case errSecSuccess: cache.withLock { $0[account] = trimmed }
        case errSecDuplicateItem: throw AccessError.duplicate(account)
        default: throw AccessError.writeFailed(status)
        }
    }

    static func delete(_ account: String) {
        defer { generation += 1 }
        cache.withLock { $0[account] = nil }
        #if DEBUG
        if !usesRealKeychain { debugKeys[account] = nil; return }
        #endif
        remove(service, account)
        // Developer ID 版：旧的也试着删（别的签名存的不一定删得掉），删不掉也不再读回来
        if usesNewService {
            retire(account)
            remove(legacyService, account)
        }
    }

    private static func add(_ service: String, _ account: String, _ value: String) -> OSStatus {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: String(localized: "拾音 API key（\(account)）"),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: Data(value.utf8),
        ]
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    private static func remove(_ service: String, _ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
