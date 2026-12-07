import Foundation

/// 共用文件夹的 API（R151、design §126.1）：`/api/v1/records/shared`。建在云端记录上，只有公司的服务器有
/// （info 的 `sharedFolders`）；会议照样是放的人自己的那一份，共用只是让成员也读得到。
/// 403 的 `not_member`、`not_owner` 不是登录失效（EnterpriseServer.failure 照种类处理），写出服务器的消息
enum SharedFolders {
    /// GET shared 的一笔：我建立的（owner）或我加入的
    struct Remote: Equatable {
        var id: String
        var name: String
        var isOwner: Bool
        var owner: EnterpriseShares.Person
        /// 不含建立的人、不列禁用的账号
        var members: [EnterpriseShares.Person]
        var mine: Int
        var others: Int
        /// 网页版的位置（相对路径，接在服务器网址后面）
        var webPath: String
    }

    // MARK: 解析（纯函数，测试用）

    nonisolated static func parseList(_ value: Any?) -> [Remote] {
        ((value as? [String: Any])?["folders"] as? [Any] ?? []).compactMap(parseFolder)
    }

    nonisolated static func parseFolder(_ value: Any?) -> Remote? {
        guard let json = value as? [String: Any], let id = json["id"] as? String, !id.isEmpty, let name = json["name"] as? String else { return nil }
        let meetings = json["meetings"] as? [String: Any] ?? [:]
        return Remote(id: id.lowercased(), name: name, isOwner: json["role"] as? String == "owner",
                      owner: EnterpriseShares.parsePerson(json["owner"]) ?? EnterpriseShares.Person(email: "", name: nil),
                      members: (json["members"] as? [Any] ?? []).compactMap(EnterpriseShares.parsePerson),
                      mine: meetings["mine"] as? Int ?? 0, others: meetings["others"] as? Int ?? 0,
                      webPath: json["webUrl"] as? String ?? "/records/shared/\(id.lowercased())")
    }

    /// 400 unknown_member：不在员工名单、账号禁用的是哪几个邮箱
    nonisolated static func unknownEmails(_ data: Data) -> [String] {
        let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
        guard error?["kind"] as? String == "unknown_member" else { return [] }
        return error?["emails"] as? [String] ?? []
    }

    /// 网页版：服务器网址＋webUrl（相对路径）
    nonisolated static func webURL(base: URL, path: String) -> URL {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return EnterpriseServer.url(base, trimmed)
    }

    // MARK: 调用

    /// 不在员工名单的邮箱（unknown_member）：消息是服务器写的，另外带是哪几个（弹窗里留在输入框）
    struct UnknownMembers: LocalizedError {
        var emails: [String]
        var message: String
        var errorDescription: String? { message }
    }

    @MainActor private static var server: EnterpriseServer { .shared }

    @MainActor private static func call(_ method: String, _ path: String, json: Any? = nil) async throws -> (Any?, Int) {
        let (data, response) = try await server.call(method, path, json: json, timeout: 30, expireOnForbidden: false)
        guard (200..<300).contains(response.statusCode) else {
            let unknown = unknownEmails(data)
            if !unknown.isEmpty { throw UnknownMembers(emails: unknown, message: EnterpriseServer.failure(data, response).errorDescription ?? "") }
            throw EnterpriseServer.failure(data, response)
        }
        return (data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data), response.statusCode)
    }

    /// 我建立的和我加入的；公司关掉了这个模块（404 module_off）回 nil
    @MainActor static func list() async throws -> [Remote]? {
        do {
            let (json, _) = try await call("GET", "api/v1/records/shared")
            return parseList(json)
        } catch let failure as EnterpriseServer.Failure {
            if case .server(let kind, _) = failure, kind == "module_off" { return nil }
            throw failure
        }
    }

    /// 共用（id 用本机文件夹的 cloud_id）；同一个 id 重送是把名称、成员换成这次的
    @MainActor static func create(id: String, name: String, members: [String]) async throws -> Remote {
        let (json, _) = try await call("POST", "api/v1/records/shared", json: ["id": id, "name": name, "members": members])
        guard let folder = parseFolder(json) else { throw EnterpriseServer.Failure.badResponse }
        return folder
    }

    /// 改名、加人、移除人（只有建立的人）
    @MainActor static func update(id: String, name: String? = nil, add: [String] = [], remove: [String] = []) async throws -> Remote {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if !add.isEmpty { body["add"] = add }
        if !remove.isEmpty { body["remove"] = remove }
        let (json, _) = try await call("PATCH", "api/v1/records/shared/\(id)", json: body)
        guard let folder = parseFolder(json) else { throw EnterpriseServer.Failure.badResponse }
        return folder
    }

    /// 停止共用（建立的人）；已经不在了（404）也算停了
    @MainActor static func stop(id: String) async throws {
        do { _ = try await call("DELETE", "api/v1/records/shared/\(id)") } catch let failure as EnterpriseServer.Failure where failure.isNotFound {}
    }

    /// 离开（成员）；已经不是成员（404）也算离开了
    @MainActor static func leave(id: String) async throws {
        do { _ = try await call("POST", "api/v1/records/shared/\(id)/leave") } catch let failure as EnterpriseServer.Failure where failure.isNotFound {}
    }
}

extension EnterpriseServer.Failure {
    /// 404 not_found（共用文件夹不是成员、已经停止共用）
    var isNotFound: Bool {
        if case .server(let kind, _) = self { return kind == "not_found" }
        return false
    }

    /// 409 exists（建共用文件夹时，这个 id 已经是别人的共用文件夹）
    var isTaken: Bool {
        if case .server(let kind, _) = self { return kind == "exists" }
        return false
    }
}
