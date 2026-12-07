import CloudKit
import CryptoKit
import Foundation

/// iCloud（CloudKit）当云端记录的远程（R147、design §124.2、D236、D237）：
///
///     Meeting（recordName 是云端 id）  revision、deleted、purged、meta（加密字段）、content／audio（加密过的 asset）、
///                                      contentBytes、audioSha、audioBytes、audioChannels、updatedAt
///     Folders（folders）               revision、list（加密字段）
///     Key（key）                       key（加密字段，AES 密钥）
///
/// 写之前比版本、存的时候 ifServerRecordUnchanged（同服务器的 409）；删除留墓碑
@MainActor
struct CloudKitRecordsRemote: RecordsRemote {
    let store: CloudKitStore
    let cache: CloudKitCache

    nonisolated static let meetingType = "Meeting"
    nonisolated static let foldersType = "Folders"
    nonisolated static let keyType = "Key"
    /// 拉变更时只拿这些（asset 套用时才抓那一场）
    nonisolated static let listKeys = ["revision", "deleted", "purged", "meta", "audioSha", "contentBytes", "audioBytes"]

    // MARK: 密钥（D237）

    func key() async throws -> SymmetricKey {
        if let key = cache.key { return key }
        for _ in 0..<2 {
            if let record = try await store.fetch(["key"], keys: nil)["key"] {
                guard let data = record.encryptedValues["key"] as? Data, data.count == 32 else { throw KeyLost() }
                cache.key = SymmetricKey(data: data)
                return cache.key!
            }
            // 第一台：建一把。同时有别台也在建（存的时候已经有了）就再抓一次用别台的
            let record = store.newRecord(type: Self.keyType, name: "key")
            let data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            record.encryptedValues["key"] = data
            switch try await store.save([record])["key"] {
            case .saved:
                cache.key = SymmetricKey(data: data)
                return cache.key!
            case .conflict: continue
            case .quotaExceeded: throw ICloudFull()
            case .failed(let error): throw error
            case nil: throw KeyLost()
            }
        }
        throw KeyLost()
    }

    /// 密钥的 record 在、但加密字段读不到（用户重置了 iCloud 的加密资料，D237）
    struct KeyLost: LocalizedError {
        var errorDescription: String? {
            String(localized: "iCloud 里的加密密钥读不到（可能重置过 iCloud 的加密资料）：在设置删除 iCloud 里的会议，再重新打开同步")
        }
    }

    struct ICloudFull: LocalizedError {
        var errorDescription: String? { String(localized: "iCloud 的空间不够") }
    }

    // MARK: RecordsRemote

    func prepare() async {}

    func noSpace() -> Int64? { nil }

    func deleteAll() async throws {
        // 每场改成 purged 的墓碑：别台照「云端整个清掉」处理（会议留着、停止同步）；密钥留着
        var token: Data?
        var tombstones: [CKRecord] = []
        repeat {
            let page = try await store.changes(since: token, keys: ["revision", "deleted", "purged"])
            for record in page.records where record.recordType == Self.meetingType && record.int("purged") == 0 {
                record["revision"] = record.int("revision") + 1
                record["deleted"] = 1
                record["purged"] = 1
                Self.clearContent(record)
                tombstones.append(record)
            }
            token = page.token
            if !page.more { break }
        } while true
        try await store.overwrite(tombstones)
        try await store.delete(["folders"])
        cache.sizes = [:]
    }

    func delete(_ cloudId: String, base: Int) async throws {
        // 不在了、别台又改了（版本对不上）、已经是墓碑：同服务器的 404、409，下一轮拉下来
        guard let record = try await store.fetch([cloudId], keys: ["revision", "deleted"])[cloudId],
              record.int("revision") == base, record.int("deleted") == 0 else { return }
        record["revision"] = base + 1
        record["deleted"] = 1
        Self.clearContent(record)
        record["updatedAt"] = Clock.now()
        if case .failed(let error) = try await store.save([record])[cloudId] { throw error }
        cache.sizes[cloudId] = nil
    }

    func folders() async throws -> (revision: Int, folders: [RecordFolder]) {
        guard let record = try await store.fetch(["folders"], keys: nil)["folders"] else { return (0, []) }
        let list = (record.encryptedValues["list"] as? String).flatMap { try? JSONDecoder().decode([RecordFolder].self, from: Data($0.utf8)) } ?? []
        return (record.int("revision"), list)
    }

    func putFolders(_ folders: [RecordFolder], base: Int) async throws -> Int? {
        let record: CKRecord
        if let current = try await store.fetch(["folders"], keys: ["revision"])["folders"] {
            guard current.int("revision") == base else { return nil }
            record = current
        } else {
            guard base == 0 else { return nil }
            record = store.newRecord(type: Self.foldersType, name: "folders")
        }
        record["revision"] = base + 1
        record.encryptedValues["list"] = String(decoding: try JSONEncoder().encode(folders), as: UTF8.self)
        switch try await store.save([record])["folders"] {
        case .saved: return base + 1
        case .conflict: return nil
        case .quotaExceeded: throw ICloudFull()
        case .failed(let error): throw error
        case nil: return nil
        }
    }

    func changes(since cursor: String) async throws -> (records: [RemoteRecord], next: String, more: Bool) {
        let token = cursor == "0" ? nil : Data(base64Encoded: cursor)
        let page = try await store.changes(since: token, keys: Self.listKeys)
        // 从头拿的（包括 token 太旧、CloudKit 要从头来的）：之前记的每场大小清掉，不然中间删掉的还算在用量里
        if page.fromStart { cache.sizes = [:] }
        var records: [RemoteRecord] = []
        for record in page.records where record.recordType == Self.meetingType {
            let id = record.recordID.recordName
            let deleted = record.int("deleted") != 0
            cache.sizes[id] = deleted ? nil : Int64(record.int("contentBytes") + record.int("audioBytes"))
            var value: [String: Any] = ["id": id, "revision": record.int("revision"), "deleted": deleted, "purged": record.int("purged") != 0]
            if let meta = record.encryptedValues["meta"] as? String, let object = try? JSONSerialization.jsonObject(with: Data(meta.utf8)) {
                value["meta"] = object
            }
            if let sha = record["audioSha"] as? String { value["audio"] = ["sha256": sha] }
            if let remote = RemoteRecord(value) { records.append(remote) }
        }
        if page.fromStart, !page.more { cache.complete = true }
        return (records, page.token?.base64EncodedString() ?? cursor, page.more)
    }

    func content(_ cloudId: String, revision: Int) async throws -> URL {
        let key = try await key()
        guard let record = try await store.fetch([cloudId], keys: ["content"])[cloudId],
              let asset = record["content"] as? CKAsset, let file = asset.fileURL else { throw RecordsRemoteNotReady() }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("shiyin-icloud-\(UUID().uuidString).shiyin")
        try RecordCrypto.open(file, to: destination, key: key)
        return destination
    }

    /// sharedFolder 不用（共用文件夹只在公司的服务器，design §126）
    func put(_ cloudId: String, base: Int, meta: [String: Any], content: URL, audio: RecordAudio, sharedFolder: String?) async throws -> RecordPutResult {
        let key = try await key()
        let record: CKRecord
        if let current = try await store.fetch([cloudId], keys: ["revision", "deleted", "audioBytes"])[cloudId] {
            // 别台先改了、删了：同服务器的 409
            guard current.int("revision") == base, current.int("deleted") == 0 else {
                return .conflict(remote: current.int("deleted") != 0 ? -1 : current.int("revision"))
            }
            record = current
        } else {
            guard base == 0 else { return .conflict(remote: -1) }   // 云端整个没了（删除 iCloud 里的会议之后）
            record = store.newRecord(type: Self.meetingType, name: cloudId)
        }
        let temp = try Paths.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let sealedContent = temp.appendingPathComponent("content")
        try RecordCrypto.seal(content, to: sealedContent, key: key)
        let contentBytes = Int64((try content.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        record["revision"] = base + 1
        record["deleted"] = 0
        record["purged"] = 0
        record.encryptedValues["meta"] = String(decoding: try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]), as: UTF8.self)
        record["content"] = CKAsset(fileURL: sealedContent)
        record["contentBytes"] = contentBytes
        var audioBytes = Int64(record.int("audioBytes"))
        switch audio {
        case .none:
            for field in ["audio", "audioSha", "audioBytes", "audioChannels"] { record[field] = nil }
            audioBytes = 0
        case .keep:
            break   // 没碰的字段存的时候不送，云端的录音照旧
        case .file(let encoded):
            let sealedAudio = temp.appendingPathComponent("audio")
            try RecordCrypto.seal(encoded.url, to: sealedAudio, key: key)
            record["audio"] = CKAsset(fileURL: sealedAudio)
            record["audioSha"] = encoded.sha256
            record["audioBytes"] = encoded.bytes
            record["audioChannels"] = encoded.channels
            audioBytes = encoded.bytes
        }
        record["updatedAt"] = Clock.now()
        switch try await store.save([record])[cloudId] {
        case .saved:
            cache.sizes[cloudId] = contentBytes + audioBytes
            return .done(revision: base + 1)
        case .conflict(let server):
            // 抓完到存之间别台先存了
            var remote = server
            if remote == nil { remote = try await store.fetch([cloudId], keys: ["revision", "deleted"])[cloudId] }
            guard let remote, remote.int("deleted") == 0 else { return .conflict(remote: -1) }
            return .conflict(remote: remote.int("revision"))
        case .quotaExceeded:
            return .full(used: cache.sizes.values.reduce(0, +), quota: 0, message: ICloudFull().errorDescription ?? "")
        case .failed(let error):
            throw error
        case nil:
            throw CKError(.internalError)
        }
    }

    func audio(_ cloudId: String, revision: Int, sha: String) async throws -> URL {
        let key = try await key()
        // 云端换了录音：这次的不是要的那份，下一轮照新的来
        guard let record = try await store.fetch([cloudId], keys: ["audio", "audioSha"])[cloudId], record["audioSha"] as? String == sha,
              let asset = record["audio"] as? CKAsset, let file = asset.fileURL else { throw RecordsRemoteNotReady() }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("shiyin-icloud-\(UUID().uuidString).m4a")
        // AES-GCM 解得开就是上传的那一份、没有坏（D237），不再比 sha：2026-12-02 以前，这台自己上传过的录音会被当成「别的账号下载来的那份」
        // 沿用，源文件配上压缩档的 sha 传上去（design §124.7）；比 sha 的话那几场在别台永远下载不了
        try RecordCrypto.open(file, to: destination, key: key)
        return destination
    }

    /// 用了多少：拉变更时记的每场大小；这次开 app 还没从头拉过就先扫一次（只拿大小）
    func usage() async -> CloudRecords.Usage? {
        if !cache.complete {
            var token: Data?
            var sizes: [String: Int64] = [:]
            repeat {
                guard let page = try? await store.changes(since: token, keys: ["deleted", "contentBytes", "audioBytes"]) else { return nil }
                for record in page.records where record.recordType == Self.meetingType {
                    sizes[record.recordID.recordName] = record.int("deleted") != 0 ? nil : Int64(record.int("contentBytes") + record.int("audioBytes"))
                }
                token = page.token
                if !page.more { break }
            } while true
            cache.sizes = sizes
            cache.complete = true
        }
        return CloudRecords.Usage(count: cache.sizes.count, used: cache.sizes.values.reduce(0, +), quota: nil)
    }

    /// 墓碑：拿掉内容、录音、meta
    private static func clearContent(_ record: CKRecord) {
        for field in ["content", "contentBytes", "audio", "audioSha", "audioBytes", "audioChannels"] { record[field] = nil }
        record.encryptedValues["meta"] = nil
    }
}

/// 这次开 app 的密钥、每场的大小（ICloudSync 留着，CloudKitRecordsRemote 每次用同一份）
@MainActor
final class CloudKitCache {
    var key: SymmetricKey?
    var sizes: [String: Int64] = [:]
    /// sizes 是从头拉过的完整一份
    var complete = false
}

extension CKRecord {
    /// 整数字段（没有是 0）
    func int(_ field: String) -> Int { (self[field] as? NSNumber)?.intValue ?? 0 }
}
