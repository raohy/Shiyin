import Foundation

/// 云端记录的「远程」（design §124.1）：登录的服务器（§117）或用户的 iCloud（§124、D236）。
/// 同步的流程、冲突、数据库在 CloudRecords，这里只管把东西放上去、拿下来
@MainActor
protocol RecordsRemote {
    /// 一轮开始前（服务器：重拿账号资料，看方案的空间）
    func prepare() async
    /// 推之前：方案没有空间（拾音云端的方案上限是 0）就不打包，回目前用了多少
    func noSpace() -> Int64?
    /// 删掉远程的全部（这台的不删）
    func deleteAll() async throws
    /// 删掉一场：base 是这台知道的版本；别台又改了（冲突）、已经不在也算处理完
    func delete(_ cloudId: String, base: Int) async throws
    /// 文件夹的清单和版本（远程整份没了是版本 0）
    func folders() async throws -> (revision: Int, folders: [RecordFolder])
    /// 推文件夹：版本对不上（别台先改了）回 nil，下一轮先拉再推
    func putFolders(_ folders: [RecordFolder], base: Int) async throws -> Int?
    /// 别台的变更：cursor 之后的（套用时看版本略过自己推的、套用过的）
    func changes(since cursor: String) async throws -> (records: [RemoteRecord], next: String, more: Bool)
    /// 一场的内容封包（不含录音），下载到暂存档
    func content(_ cloudId: String, revision: Int) async throws -> URL
    /// 推一场。sharedFolder：所在的文件夹是共用的（design §126.1，明码字段，只有服务器用；iCloud 不管）
    func put(_ cloudId: String, base: Int, meta: [String: Any], content: URL, audio: RecordAudio, sharedFolder: String?) async throws -> RecordPutResult
    /// 一场的录音，下载到暂存档（sha256 对不上算失败）
    func audio(_ cloudId: String, revision: Int, sha: String) async throws -> URL
    /// 用了多少（设置页显示）
    func usage() async -> CloudRecords.Usage?
}

extension RecordsRemote {
    /// 不在共用文件夹的一场
    func put(_ cloudId: String, base: Int, meta: [String: Any], content: URL, audio: RecordAudio) async throws -> RecordPutResult {
        try await put(cloudId, base: base, meta: meta, content: content, audio: audio, sharedFolder: nil)
    }
}

/// 云端记录的文件夹（名称、顺序同步，§117.5）。parent：上层的云端 id，第一层是 ""（design §128.4）；
/// nil（没有这个字段）＝旧版的拾音推的，不知道层次，拉到时本机的层次不动
struct RecordFolder: Codable, Equatable {
    var id: String
    var name: String
    var order: Int
    var parent: String? = nil
}

/// 推一场时的录音：没有、沿用远程的、换一个新的
enum RecordAudio {
    case none
    case keep
    case file(CloudAudio.Encoded)
}

enum RecordPutResult {
    case done(revision: Int)
    /// 别台先改了：远程的版本（被删掉的是 -1）
    case conflict(remote: Int)
    /// 空间满了
    case full(used: Int64, quota: Int64, message: String)
}

/// 远程的一场（§117.3）
struct RemoteRecord {
    var id: String
    var revision: Int
    var deleted: Bool
    var meta: [String: Any]
    var audioSha: String?
    /// 整个清掉的（别台按了「删除云端上的记录」、管理者删除）：这台的留着，只停止同步
    var purged: Bool

    init?(_ value: Any?) {
        guard let o = value as? [String: Any], let id = o["id"] as? String, let revision = o["revision"] as? Int else { return nil }
        self.id = id
        self.revision = revision
        deleted = o["deleted"] as? Bool ?? false
        meta = o["meta"] as? [String: Any] ?? [:]
        audioSha = (o["audio"] as? [String: Any])?["sha256"] as? String
        purged = o["purged"] as? Bool ?? false
    }
}

/// 远程的这一笔暂时拿不到（刚好在换录音、内容）：这一笔这一轮略过、不算失败，下一轮再来
struct RecordsRemoteNotReady: Error {}

// MARK: - 登录的服务器（§117，原本 CloudRecords 里的调用搬过来，行为不变）

@MainActor
struct ServerRecordsRemote: RecordsRemote {
    private var server: EnterpriseServer { .shared }

    func prepare() async {
        // 拾音云端：方案有没有空间、到期日跟着账号资料（30 秒内不重拿）
        await server.refreshCloudAccount()
    }

    func noSpace() -> Int64? {
        // 拾音云端的方案没有空间（R144.10）：不打包、不转录音就知道传不上去；升级后账号资料的上限变了，下一轮接着传
        guard server.kind == .cloud, let records = server.cloudAccount?.records, records.limit == 0 else { return nil }
        return Int64(records.used)
    }

    func deleteAll() async throws {
        let (data, response) = try await server.call("DELETE", "api/v1/records?confirm=all", expireOnForbidden: false)
        guard response.statusCode == 200 else { throw EnterpriseServer.failure(data, response) }
    }

    func delete(_ cloudId: String, base: Int) async throws {
        let (data, response) = try await server.call("DELETE", "api/v1/records/\(cloudId)?baseRevision=\(base)", expireOnForbidden: false)
        // 409：删之前别台又改了，下一轮拉下来当成新的一场（不默默丢掉别台的修改）
        guard [200, 404, 409].contains(response.statusCode) else { throw EnterpriseServer.failure(data, response) }
    }

    func folders() async throws -> (revision: Int, folders: [RecordFolder]) {
        let (data, response) = try await server.call("GET", "api/v1/records/folders", expireOnForbidden: false)
        guard response.statusCode == 200 else { throw EnterpriseServer.failure(data, response) }
        struct Reply: Decodable { var revision: Int; var folders: [RecordFolder] }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        return (reply.revision, reply.folders)
    }

    func putFolders(_ folders: [RecordFolder], base: Int) async throws -> Int? {
        let body: [String: Any] = ["baseRevision": base, "folders": folders.map { folder -> [String: Any] in
            var item: [String: Any] = ["id": folder.id, "name": folder.name, "order": folder.order]
            if let parent = folder.parent { item["parent"] = parent }
            return item
        }]
        let (data, response) = try await server.call("PUT", "api/v1/records/folders", json: body, expireOnForbidden: false)
        if response.statusCode == 409 { return nil }
        guard response.statusCode == 200, let revision = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["revision"] as? Int
        else { throw EnterpriseServer.failure(data, response) }
        return revision
    }

    func changes(since cursor: String) async throws -> (records: [RemoteRecord], next: String, more: Bool) {
        let (data, response) = try await server.call("GET", "api/v1/records/changes?since=\(cursor)", expireOnForbidden: false)
        guard response.statusCode == 200, let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let next = reply["cursor"] as? String else { throw EnterpriseServer.failure(data, response) }
        return ((reply["records"] as? [Any] ?? []).compactMap(RemoteRecord.init), next, (reply["more"] as? Bool) == true)
    }

    func content(_ cloudId: String, revision: Int) async throws -> URL {
        try await download("api/v1/records/\(cloudId)/content", revision: revision)
    }

    func put(_ cloudId: String, base: Int, meta: [String: Any], content: URL, audio: RecordAudio, sharedFolder: String?) async throws -> RecordPutResult {
        let contentSha = try await Task.detached { try CloudAudio.sha256(content) }.value
        let contentBytes = Int64((try content.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let audioBody: Any = switch audio {
        case .none: NSNull()
        case .keep: "keep"
        case .file(let encoded): ["bytes": encoded.bytes, "sha256": encoded.sha256, "channels": encoded.channels] as [String: Any]
        }
        var body: [String: Any] = [
            "baseRevision": base, "meta": meta, "content": ["bytes": contentBytes, "sha256": contentSha], "audio": audioBody,
        ]
        // 共用文件夹（design §126.1）：明码的 sharedFolder，服务器靠它决定谁读得到；不在共用文件夹时不带（服务器清掉）
        if let sharedFolder { body["sharedFolder"] = sharedFolder }
        let (data, response) = try await server.call("PUT", "api/v1/records/\(cloudId)", json: body, timeout: 120, expireOnForbidden: false)
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch response.statusCode {
        case 200:
            return .done(revision: reply["revision"] as? Int ?? base + 1)
        case 202:
            guard let token = reply["pending"] as? String else { throw EnterpriseServer.Failure.badResponse }
            var revision: Int?
            for part in reply["uploads"] as? [String] ?? [] {
                let file: URL? = part == "audio" ? { if case .file(let encoded) = audio { encoded.url } else { nil } }() : content
                guard let file else { throw EnterpriseServer.Failure.badResponse }
                if let done = try await upload(cloudId: cloudId, token: token, part: part, file: file) { revision = done }
            }
            guard let revision else { throw EnterpriseServer.Failure.badResponse }
            return .done(revision: revision)
        case 409:
            return .conflict(remote: reply["deleted"] as? Bool == true ? -1 : reply["revision"] as? Int ?? 0)
        case 413:
            return .full(used: (reply["usedBytes"] as? NSNumber)?.int64Value ?? 0, quota: (reply["quotaBytes"] as? NSNumber)?.int64Value ?? 0,
                         message: reply["message"] as? String ?? "")
        default:
            throw EnterpriseServer.failure(data, response)
        }
    }

    func audio(_ cloudId: String, revision: Int, sha: String) async throws -> URL {
        try await download("api/v1/records/\(cloudId)/audio", revision: revision, expectedSha: sha)
    }

    func usage() async -> CloudRecords.Usage? {
        guard let (data, response) = try? await server.call("GET", "api/v1/records/usage", expireOnForbidden: false), response.statusCode == 200,
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return CloudRecords.Usage(count: o["count"] as? Int ?? 0, used: (o["usedBytes"] as? NSNumber)?.int64Value ?? 0,
                                  quota: (o["quotaBytes"] as? NSNumber)?.int64Value)
    }

    /// 传一个档（8 MB 一块，从服务器收到的地方接着传）；最后一块收齐时服务器回新的版本（冲突时这场记成冲突、回 nil）
    private func upload(cloudId: String, token: String, part: String, file: URL) async throws -> Int? {
        let bytes = Int64((try file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset: Int64 = 0, stalled = 0
        while true {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: EnterpriseShares.chunkSize) ?? Data()
            let (data, response) = try await server.call("PATCH", "api/v1/records/\(cloudId)/uploads/\(token)/\(part)", body: chunk, headers: [
                "Upload-Offset": String(offset), "Content-Type": "application/offset+octet-stream",
            ], timeout: 300, expireOnForbidden: false)
            let before = offset
            switch response.statusCode {
            case 200:
                let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                return reply?["revision"] as? Int
            case 204:
                offset = EnterpriseShares.offset(response, bytes: bytes) ?? offset + Int64(chunk.count)
                if offset >= bytes { return nil }   // 这个档好了，还要等另一个
            case 409 where ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["kind"] as? String == "offset":
                offset = EnterpriseShares.offset(response, bytes: bytes) ?? 0
            default:
                throw EnterpriseServer.failure(data, response)
            }
            stalled = offset > before ? 0 : stalled + 1
            if stalled >= 3 { throw EnterpriseServer.Failure.server(kind: "upload_stalled", message: "") }
        }
    }

    /// 下载到暂存档（8 MB 一段，用 Range；中途换了版本从头来）
    private func download(_ path: String, revision: Int, expectedSha: String? = nil) async throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shiyin-cloud-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while true {
            try Task.checkCancellation()
            let end = offset + Int64(EnterpriseShares.chunkSize) - 1
            let (data, response) = try await server.call("GET", "\(path)?revision=\(revision)", headers: ["Range": "bytes=\(offset)-\(end)"],
                                                         timeout: 300, expireOnForbidden: false)
            guard response.statusCode == 200 || response.statusCode == 206 else {
                try? FileManager.default.removeItem(at: file)
                throw EnterpriseServer.failure(data, response)
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            // 总长度在 Content-Range 的斜线后面；200 是整个档
            let total = response.statusCode == 200 ? offset
                : response.value(forHTTPHeaderField: "Content-Range").flatMap { $0.split(separator: "/").last.flatMap { Int64($0) } } ?? offset
            if offset >= total || data.isEmpty { break }
        }
        try handle.close()
        if let expectedSha, try CloudAudio.sha256(file) != expectedSha {
            try? FileManager.default.removeItem(at: file)
            throw EnterpriseServer.Failure.server(kind: "bad_download", message: "")
        }
        return file
    }
}
