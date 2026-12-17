import Foundation

/// 拾音云端（R136、design §109.1）：app 内置的网址。登录、转录、整理、分享都照企业服务器的做法（同一个 EnterpriseServer，D220）；
/// 还没开放时界面上不出现云端（R136.8）
enum CloudService {
    /// 云端开放了没：2026-12-14 起开放（6.1.0，R136.12）
    static let released = true
    /// 服务器项目的网址还没定（Q8），先放这个
    static let defaultURL = URL(string: "https://shiyin-api.weibuilds.com")!  // l10n-skip

    /// DEBUG 的 -cloudServerURL <网址>：打开云端、接本机的假服务器（design §109.6）
    nonisolated static var debugURL: URL? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "cloudServerURL").flatMap { EnterpriseServer.normalized($0) }
        #else
        return nil
        #endif
    }

    nonisolated static var isAvailable: Bool { released || debugURL != nil }
    nonisolated static var url: URL { debugURL ?? defaultURL }

    /// 这台电脑的云端服务算在哪个工作区（个人、团队；服务器 SR18.5）：送给云端的请求带 X-Shiyin-Workspace
    static let workspaceKey = "cloudWorkspace"
}

/// 云端的账号、方案、用量（GET /api/v1/account，design §109.2）：只放内存
struct CloudAccount: Equatable {
    struct Workspace: Equatable, Identifiable {
        var id: String
        var kind: String
        var name: String
        var role: String
    }

    /// 这个月用了多少；limit 是 nil 表示不限
    struct Meter: Equatable {
        var used: Int
        var limit: Int?
    }

    var email: String
    var name: String
    var workspaces: [Workspace]
    var workspace: String?
    var planId: String
    var planName: String
    var resetsAt: String?
    var transcribeMinutes: Meter?
    var summaries: Meter?
    /// 云端记录的空间（字节，R144.10）：limit 是 0 表示这个方案没有云端记录；服务器没给是 nil
    var records: Meter?
    /// 方案没有空间、云端上还留着记录时，哪一天清掉
    var recordsExpiresAt: String?
    var pricingURL: URL?
    var accountURL: URL?
    /// 云端记录的网页版（官网的页面）
    var recordsURL: URL?

    /// email 是空的、不是对象就是 nil；工作区少了 id 的略过；数字是负的、不是整数的不算；链接不是 http(s) 的不用
    nonisolated static func parse(_ value: Any?) -> CloudAccount? {
        guard let json = value as? [String: Any], let email = json["email"] as? String, !email.isEmpty else { return nil }
        func text(_ value: Any?) -> String? {
            if let string = value as? String { return string }
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
            return nil
        }
        func count(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue >= 0,
                  number.doubleValue == number.doubleValue.rounded(), number.doubleValue < 1e12 else { return nil }
            return number.intValue
        }
        func meter(_ value: Any?) -> Meter? {
            guard let object = value as? [String: Any], let used = count(object["used"]) else { return nil }
            return Meter(used: used, limit: count(object["limit"]))
        }
        func link(_ value: Any?) -> URL? {
            guard let string = value as? String, let url = URL(string: string), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host() != nil else { return nil }
            return url
        }
        let workspaces = (json["workspaces"] as? [Any] ?? []).compactMap { item -> Workspace? in
            guard let object = item as? [String: Any], let id = text(object["id"]), !id.isEmpty else { return nil }
            return Workspace(id: id, kind: object["kind"] as? String ?? "personal", name: object["name"] as? String ?? "", role: object["role"] as? String ?? "member")
        }
        let plan = json["plan"] as? [String: Any] ?? [:]
        let planId = plan["id"] as? String ?? ""
        let usage = json["usage"] as? [String: Any] ?? [:]
        let links = json["links"] as? [String: Any] ?? [:]
        return CloudAccount(email: email, name: json["name"] as? String ?? "", workspaces: workspaces, workspace: text(json["workspace"]),
                            planId: planId, planName: (plan["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? planId,
                            resetsAt: usage["resetsAt"] as? String, transcribeMinutes: meter(usage["transcribeMinutes"]), summaries: meter(usage["summaries"]),
                            records: meter(usage["records"]), recordsExpiresAt: (usage["records"] as? [String: Any])?["expiresAt"] as? String,
                            pricingURL: link(links["pricing"]), accountURL: link(links["account"]), recordsURL: link(links["records"]))
    }

    /// 这个方案没有云端记录的空间（R144.10）：不给打开，已经打开的不再上传
    var planHasNoRecords: Bool { records?.limit == 0 }

    /// 现在算在哪个工作区的名字（个人的是「个人」）
    var workspaceName: String? {
        guard let workspace, let found = workspaces.first(where: { $0.id == workspace }) else { return nil }
        return found.kind == "personal" ? String(localized: "个人") : found.name
    }
}
