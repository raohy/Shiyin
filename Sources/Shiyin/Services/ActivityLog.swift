import Foundation
import Observation

/// 动态（R146、design §123.1）：这台的事（录音、转录、整理完成…）和登录的服务器发的公告，新的在前。
/// 存在 SHIYIN_HOME/activity.json（D234，不进数据库）；文件不在、读不了、格式不对都当成空的
@MainActor @Observable
final class ActivityLog {
    static let shared = ActivityLog(file: Paths.home.appendingPathComponent("activity.json"))

    enum Kind: String, Codable {
        case recorded, transcribed, transcribeFailed, draft, summarized, summarizeFailed, serverFallback, shared, announcement
        case downloadFailed   // 从网址导入的下载失败（R156.7）
    }

    struct Item: Codable, Identifiable, Equatable {
        var id: String
        var kind: Kind
        /// 这台收到、发生的时间：排序、算有没有看过都用它
        var date: Date
        var meetingId: Int64?
        /// 当时的会议标题（会议删了才用，平常显示现在的标题）；分享的是分享的标题
        var title: String?
        /// 错误的第一行、待确认几题、自动停止的原因（idle、timer、meetingEnd）、分享的人
        var detail: String?
        var shareId: String?
        /// 分享的内容更新了（不是第一次分享）
        var updated: Bool?
        var announcement: Announcement?
    }

    struct Announcement: Codable, Equatable {
        enum Level: String, Codable { case info, maintenance, important }
        /// 服务器的 key（同云端记录的账号：网址＋邮箱，CloudRecords.accountKey）
        var server: String
        var id: String
        var level: Level
        var title: String
        var body: String
        var url: URL?
        var publishedAt: Date?
        var startsAt: Date?
        var endsAt: Date?
        /// 拾音云端会推播到 iPhone 的（iPhone 登记过推播时，拿到这则不再跳本地通知，design §123.3）
        var push: Bool? = nil

        var key: String { "\(server) \(id)" }
    }

    static let maxItems = 200
    static let maxAge: TimeInterval = 30 * 86400
    /// 一次拿到很多则新的公告（例如第一次登录）时最多跳几则通知，其他的只在动态里
    static let maxNotifications = 3

    private(set) var items: [Item] = []
    private(set) var lastSeen: Date = .distantPast
    /// 删掉的公告（key）：之后拿到同一则不再加
    private var dismissed: [String] = []
    /// 新的公告：跳系统通知（AppModel 接到 Notifier）
    @ObservationIgnored var onNewAnnouncement: ((Item) -> Void)?

    private let file: URL

    init(file: URL) {
        self.file = file
        load()
    }

    var hasUnseen: Bool { items.contains { $0.date > lastSeen } }

    // MARK: 这台的事

    /// 录音存好、排了转录（reason：idle、timer、meetingEnd 是自动停止的原因）
    func recorded(meetingId: Int64, title: String, reason: String?) {
        add(Item(id: UUID().uuidString, kind: .recorded, date: Date(), meetingId: meetingId, title: title, detail: reason))
    }

    func jobFinished(_ kind: Kind, meetingId: Int64, title: String, detail: String? = nil) {
        add(Item(id: UUID().uuidString, kind: kind, date: Date(), meetingId: meetingId, title: title, detail: detail))
    }

    func serverFallback(meetingId: Int64, title: String) {
        add(Item(id: UUID().uuidString, kind: .serverFallback, date: Date(), meetingId: meetingId, title: title))
    }

    /// 有人分享了会议：同一场分享只留最新的一条
    func shared(id: String, title: String, from: String, updated: Bool) {
        items.removeAll { $0.kind == .shared && $0.shareId == id }
        add(Item(id: UUID().uuidString, kind: .shared, date: Date(), title: title, detail: from, shareId: id, updated: updated))
    }

    private func add(_ item: Item) {
        items.insert(item, at: 0)
        save()
    }

    // MARK: 看过、删除

    /// 打开动态：回传这次算新的那几条（照样标着），之后都算看过
    func opened() -> Set<String> {
        let unseen = Set(items.filter { $0.date > lastSeen }.map(\.id))
        lastSeen = Date()
        save()
        return unseen
    }

    func delete(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let announcement = items[index].announcement { dismiss(announcement.key) }
        items.remove(at: index)
        save()
    }

    func clear() {
        for item in items { if let announcement = item.announcement { dismiss(announcement.key) } }
        items = []
        save()
    }

    private func dismiss(_ key: String) {
        dismissed.removeAll { $0 == key }
        dismissed.append(key)
        if dismissed.count > Self.maxItems { dismissed.removeFirst(dismissed.count - Self.maxItems) }
    }

    // MARK: 公告（design §123.2）

    /// 这次从服务器拿到的公告（已经检查过，新的在前）放进动态：新的加、改了的更新、没拿到的拿掉；
    /// server 是 nil（没登录）时拿掉所有公告。回传新加的（跳通知用）
    @discardableResult
    func mergeAnnouncements(_ list: [Announcement], server: String?) -> [Item] {
        var next = items
        let incoming = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        // 别台服务器的、撤掉或过期的
        next.removeAll { item in
            guard let announcement = item.announcement else { return false }
            return announcement.server != server || incoming[announcement.key] == nil
        }
        var added: [Item] = []
        let now = Date()
        for announcement in list where announcement.server == server {
            if let index = next.firstIndex(where: { $0.announcement?.key == announcement.key }) {
                next[index].announcement = announcement
            } else if !dismissed.contains(announcement.key), !added.contains(where: { $0.announcement?.key == announcement.key }) {
                added.append(Item(id: "announcement \(announcement.key)", kind: .announcement, date: now, announcement: announcement))
            }
        }
        next.insert(contentsOf: added, at: 0)
        if next != items {
            items = next
            save()
        }
        return added
    }

    @ObservationIgnored private var lastFetch = Date.distantPast
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var knownServer: String??

    /// 目前登录的服务器（网址＋邮箱）
    private var serverKey: String? {
        let server = EnterpriseServer.shared
        guard let url = server.savedURL, let email = server.account?.email else { return nil }
        return CloudRecords.accountKey(url, email: email)
    }

    /// 登录、退出登录、换账号之后（AppModel.refreshEnvironment）：马上拿一次，原本那台的公告拿掉。
    /// 同一个账号重新登录也算（登录失效后再登录：中间的失效不一定经过这里，所以比登录的次数，不比登录状态）
    func accountChanged() {
        let key = serverKey.map { "\($0) \(EnterpriseServer.shared.loginGeneration)" }
        guard knownServer != .some(key) else { return }
        knownServer = .some(key)
        Task { await refreshAnnouncements(force: true) }
    }

    /// 跟登录的服务器拿公告（启动、回到前景、登录之后、每 15 分钟）；60 秒内不重拿（force 不管）。
    /// 拿不到（连不上、服务器错误）这次略过，动态不动；旧的服务器回 404 当成没有公告
    func refreshAnnouncements(force: Bool = false) async {
        let server = EnterpriseServer.shared
        guard let key = serverKey else {
            mergeAnnouncements([], server: nil)
            return
        }
        guard server.isSignedIn, !fetching, force || Date().timeIntervalSince(lastFetch) >= 60 else { return }
        fetching = true
        defer { fetching = false }
        lastFetch = Date()
        do {
            let (data, response) = try await server.call("GET", "api/v1/announcements", timeout: 15, expireOnForbidden: false)
            // 中途退出登录、换了账号：这次的不算
            guard serverKey == key else { return }
            let list: [Announcement]
            switch response.statusCode {
            case 200: list = Self.parseAnnouncements(data, server: key)
            case 404: list = []
            default: return
            }
            let added = mergeAnnouncements(list, server: key)
            for item in added.prefix(Self.maxNotifications) { onNewAnnouncement?(item) }
        } catch {
            log.error("announcements failed: \(error.localizedDescription)")
        }
    }

    /// 服务器回的公告（design §123.2 的检查，Windows 同一个规则，测试资料 shared/fixtures/announcements.json）
    nonisolated static func parseAnnouncements(_ data: Data, server: String) -> [Announcement] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["announcements"] as? [Any] else { return [] }
        var result: [Announcement] = []
        for case let entry as [String: Any] in list {
            guard result.count < 50 else { break }
            let id = (entry["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (entry["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.utf16.count <= 100, !title.isEmpty, !result.contains(where: { $0.id == id }) else { continue }
            let body = (entry["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let url = (entry["url"] as? String).flatMap { $0.hasPrefix("https://") ? URL(string: $0) : nil }
            result.append(Announcement(server: server, id: id, level: (entry["level"] as? String).flatMap(Announcement.Level.init) ?? .info,
                                       title: Self.prefix(title, 200), body: Self.prefix(body, 4000), url: url,
                                       publishedAt: Self.date(entry["publishedAt"]), startsAt: Self.date(entry["startsAt"]),
                                       endsAt: Self.date(entry["endsAt"]), push: entry["push"] as? Bool == true ? true : nil))
        }
        return result
    }

    /// 前 n 个 UTF-16 单位（Windows 的 string 长度同一个算法）；切在代理对中间时少留那半个
    nonisolated private static func prefix(_ text: String, _ limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var index = text.utf16.index(text.utf16.startIndex, offsetBy: limit)
        if String.Index(index, within: text.unicodeScalars) == nil { index = text.utf16.index(before: index) }
        return String(text.unicodeScalars[..<index])
    }

    nonisolated static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: 文件

    private struct Stored: Codable {
        var version = 1
        var lastSeen: Date?
        var dismissed: [String]?
        var items: [Lenient]?
    }

    /// 一条读不懂（之后的版本多了种类）就略过那一条，不要整份当成坏掉
    private struct Lenient: Codable {
        var item: Item?
        init(_ item: Item) { self.item = item }
        init(from decoder: Decoder) throws { item = try? Item(from: decoder) }
        func encode(to encoder: Encoder) throws { try item?.encode(to: encoder) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: file), let stored = try? Self.decoder.decode(Stored.self, from: data) else { return }
        lastSeen = stored.lastSeen ?? .distantPast
        dismissed = stored.dismissed ?? []
        items = (stored.items ?? []).compactMap(\.item)
        prune()
    }

    private func save() {
        prune()
        let stored = Stored(lastSeen: lastSeen == .distantPast ? nil : lastSeen, dismissed: dismissed, items: items.map(Lenient.init))
        do {
            try Self.encoder.encode(stored).write(to: file, options: .atomic)
        } catch {
            log.error("activity save failed: \(error.localizedDescription)")
        }
    }

    /// 最近 200 条、30 天内的
    private func prune() {
        let cutoff = Date().addingTimeInterval(-Self.maxAge)
        items = Array(items.filter { $0.date >= cutoff }.prefix(Self.maxItems))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = ActivityLog.date(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "date")
            }
            return date
        }
        return decoder
    }()
}

extension ActivityLog {
    /// 动态的时间：「刚刚」「5 分钟前」「昨天」「12/1」
    static func when(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if now.timeIntervalSince(date) < 60 { return String(localized: "刚刚") }
        if calendar.isDate(date, inSameDayAs: now) {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            return formatter.localizedString(for: date, relativeTo: now)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "昨天")
        }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(date, equalTo: now, toGranularity: .year) ? "Md" : "yMd")
        return formatter.string(from: date)
    }
}

// MARK: - 显示的字（Mac、iPhone 共用；Windows 同一套字）

extension ActivityLog.Item {
    /// 标题、说明；meeting 是数据库里现在的那场（删了是 nil，用存的标题）
    func display(meeting: Meeting?) -> (title: String, detail: String) {
        let name = meeting?.displayTitle ?? title ?? ""
        switch kind {
        case .recorded:
            var detail = [name, TimeFormat.duration(meeting?.durationSeconds)].filter { !$0.isEmpty }.joined(separator: " · ")
            switch self.detail {
            case "idle": detail += "\n" + String(localized: "30 分钟没有人说话，已自动停止")
            case "timer": detail += "\n" + String(localized: "已到设置的时间，自动停止")
            case "meetingEnd": detail += "\n" + String(localized: "会议结束，已自动停止")
            default: break
            }
            return (String(localized: "录音完成"), detail)
        case .transcribed:
            return (String(localized: "转录完成"), name)
        case .transcribeFailed:
            return (String(localized: "转录失败"), self.detail.map { String(localized: "\(name)：\($0)") } ?? name)
        case .draft:
            return (String(localized: "会议记录草稿好了"), name)
        case .summarized:
            let count = Int(self.detail ?? "") ?? 0
            return (String(localized: "会议记录整理好了"), count > 0 ? String(localized: "\(name)，有 \(count) 题待确认") : name)
        case .summarizeFailed:
            return (String(localized: "整理失败"), self.detail.map { String(localized: "\(name)：\($0)") } ?? name)
        case .downloadFailed:
            return (String(localized: "下载失败"), self.detail.map { String(localized: "\(name)：\($0)") } ?? name)
        case .serverFallback:
            // 拾音云端用中性的说法（R164；显示时才组字，不知道当时有没有网络）
            return (EnterpriseServer.named(String(localized: "企业服务器连不上，已改在这台电脑转录"), cloud: String(localized: "拾音云端忙碌中，已改在这台电脑转录")), name)
        case .shared:
            return (String(localized: "\(self.detail ?? "")分享了「\(title ?? "")」给你"),
                    updated == true ? String(localized: "分享的内容更新了，可以再导入一次") : String(localized: "在侧栏的「与我分享」导入"))
        case .announcement:
            guard let announcement else { return ("", "") }
            return (announcement.shownTitle, announcement.summary)
        }
    }

    /// 图标（SF Symbols，跟字同色）
    var symbol: String {
        switch kind {
        case .recorded: "waveform"
        case .transcribed: "text.quote"
        case .draft, .summarized: "doc.text"
        case .transcribeFailed, .summarizeFailed, .downloadFailed: "exclamationmark.triangle"
        case .serverFallback: "icloud.slash"
        case .shared: "person.2"
        case .announcement:
            switch announcement?.level ?? .info {
            case .info: "megaphone"
            case .maintenance: "wrench.and.screwdriver"
            case .important: "exclamationmark.circle"
            }
        }
    }
}

extension ActivityLog.Announcement {
    /// 维护时间「12/5 22:00～12/6 02:00」（没有时间是 nil）
    var window: String? {
        guard startsAt != nil || endsAt != nil else { return nil }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MdHHmm")
        let text = [startsAt, endsAt].map { $0.map(formatter.string(from:)) ?? "" }.joined(separator: "～")  // l10n-skip
        return String(localized: "维护时间：\(text)")
    }

    /// 界面上的标题、内容：服务器给的中文是繁体，简体界面转成简体（design §123.2）
    var shownTitle: String { Self.ui(title) }
    var shownBody: String { Self.ui(body) }

    private static func ui(_ text: String) -> String {
        MeetingLanguage.simplifiedInterface ? ChineseScript.toSimplifiedUI(text) : text
    }

    /// 清单上的说明：维护的先写时间，再接内容的第一段
    var summary: String {
        let first = shownBody.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return [level == .maintenance ? window : nil, first].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
