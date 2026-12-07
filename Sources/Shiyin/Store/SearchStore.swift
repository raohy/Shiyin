import Foundation
import Observation

/// 全文搜索的状态（R9.1、design §118.2、§120.2）：打的字、结果、结果是哪一次查的。
/// 自己一个 @Observable，只认数据库，不认 AppModel：可以用暂存数据库单独测。AppModel 的 searchQuery、searchResults、searchedQuery 是它的别名
@MainActor
@Observable
final class SearchStore {
    var query = "" { didSet { if query != oldValue { run() } } }
    private(set) var results: [SearchHit] = []
    /// results 是哪一次查的：还在等、还在查的时候画面不说「找不到」
    private(set) var searchedQuery = ""
    @ObservationIgnored private let db: AppDatabase
    @ObservationIgnored private var task: Task<Void, Never>?
    /// 停多久没再打字才查
    @ObservationIgnored var delay: Duration = .milliseconds(200)

    init(db: AppDatabase) { self.db = db }

    /// 停 0.2 秒没再打字才查、在背景查：中文一两个字走全表的 LIKE，逐字稿多了每个按键都在主线程查会顿。
    /// 清空马上清；回来时字已经变了的结果不用
    private func run() {
        task?.cancel()
        let query = query
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []
            searchedQuery = query
            return
        }
        let (db, delay) = (db, delay)
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let hits = await Task.detached(priority: .userInitiated) { (try? db.search(query)) ?? [] }.value
            guard !Task.isCancelled, let self, self.query == query else { return }
            self.results = hits
            self.searchedQuery = query
        }
    }
}
