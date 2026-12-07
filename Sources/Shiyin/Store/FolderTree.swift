import Foundation

/// 文件夹的层次（R153、design §128.2）：最多三层，名字只在同一层里不重复。纯逻辑，数据库的规则、画面的菜单都用它
struct FolderTree {
    /// 第一层是 1，最多 3
    static let maxDepth = 3
    /// 完整路径的分隔（「产品 / 客户 / 2026-12」）；MCP、导出、依文件夹分组的组名都用它
    static let separator = " / "

    private(set) var byId: [Int64: Folder] = [:]
    /// 上层 → 直接的子文件夹（nil 是第一层），照 id
    private(set) var children: [Int64?: [Int64]] = [:]

    init(_ folders: [Folder] = []) {
        for folder in folders {
            guard let id = folder.id else { continue }
            byId[id] = folder
        }
        for folder in folders {
            guard let id = folder.id else { continue }
            // 上层不在（不该发生）时当成第一层
            let parent = folder.parentId.flatMap { byId[$0] == nil ? nil : $0 }
            children[parent, default: []].append(id)
        }
        for key in children.keys { children[key]?.sort() }
    }

    var isEmpty: Bool { byId.isEmpty }

    func folder(_ id: Int64?) -> Folder? { id.flatMap { byId[$0] } }

    /// 上层（第一层、找不到是 nil）
    func parent(_ id: Int64) -> Int64? {
        guard let parent = byId[id]?.parentId, byId[parent] != nil else { return nil }
        return parent
    }

    /// 第一层到上层（不含自己）；坏掉的资料（绕圈）停在绕回来的地方
    func ancestors(_ id: Int64) -> [Int64] {
        var chain: [Int64] = []
        var seen: Set<Int64> = [id]
        var current = parent(id)
        while let p = current, seen.insert(p).inserted {
            chain.append(p)
            current = parent(p)
        }
        return chain.reversed()
    }

    /// 名称数组：第一层到这一层；找不到是空的
    func path(_ id: Int64?) -> [String] {
        guard let id, let folder = byId[id] else { return [] }
        return ancestors(id).compactMap { byId[$0]?.name } + [folder.name]
    }

    /// 「A / B / C」；找不到是空字符串
    func pathText(_ id: Int64?) -> String { path(id).joined(separator: Self.separator) }

    /// 第一层是 1
    func depth(_ id: Int64) -> Int { ancestors(id).count + 1 }

    /// 直接的子文件夹（照 id）
    func childIds(_ parent: Int64?) -> [Int64] { children[parent] ?? [] }

    func hasChildren(_ id: Int64) -> Bool { !(children[id] ?? []).isEmpty }

    /// 所有子孙（不含自己），先上层再下层
    func descendants(_ id: Int64) -> [Int64] {
        var out: [Int64] = []
        var seen: Set<Int64> = [id]
        var queue = childIds(id)
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard seen.insert(next).inserted else { continue }
            out.append(next)
            queue += childIds(next)
        }
        return out
    }

    /// 自己和所有子孙（看某个文件夹时包含的范围，R153.3）
    func subtree(_ id: Int64) -> Set<Int64> { Set([id] + descendants(id)) }

    /// 子树的高度：自己算 1，有子文件夹 2、有孙文件夹 3
    func height(_ id: Int64) -> Int {
        var best = 1
        var stack: [(Int64, Int)] = [(id, 1)]
        var seen: Set<Int64> = []
        while let (node, level) = stack.popLast() {
            guard seen.insert(node).inserted else { continue }
            best = max(best, level)
            stack += childIds(node).map { ($0, level + 1) }
        }
        return best
    }

    /// 同一层里叫这个名字的文件夹（parent nil 是第一层）
    func sibling(named name: String, parent: Int64?, excluding: Int64? = nil) -> Int64? {
        childIds(parent).first { $0 != excluding && byId[$0]?.name == name }
    }

    /// 可不可以在这里建子文件夹：第一层一定可以；上层是第三层、共用文件夹不行（R153.1）
    func canCreate(under parent: Int64?) -> Bool {
        guard let parent else { return true }
        guard let folder = byId[parent] else { return false }
        return folder.shared == 0 && depth(parent) < Self.maxDepth
    }

    /// 移动文件夹不行的原因（R153.4、design §128.2）
    enum MoveProblem: Equatable {
        /// 放进自己或自己的子文件夹
        case intoItself
        /// 放完超过三层
        case tooDeep
        /// 新的那一层已经有同名的（不合并）
        case nameTaken(String)
        /// 自己是共用文件夹、新的上层是共用文件夹
        case shared
        case notFound
    }

    /// 移到 parent 底下（nil 是第一层）可不可以；可以是 nil。已经在那里也是 nil
    func moveProblem(_ id: Int64, to parent: Int64?) -> MoveProblem? {
        guard let folder = byId[id] else { return .notFound }
        if folder.shared != 0 { return .shared }
        if let parent {
            guard let target = byId[parent] else { return .notFound }
            if parent == id || descendants(id).contains(parent) { return .intoItself }
            if target.shared != 0 { return .shared }
            if depth(parent) + height(id) > Self.maxDepth { return .tooDeep }
        }
        if self.parent(id) == parent { return nil }
        if sibling(named: folder.name, parent: parent, excluding: id) != nil { return .nameTaken(folder.name) }
        return nil
    }

    /// 「移到…」的一个位置（R153.4、design §128.3）
    struct MoveTarget: Equatable {
        /// nil 是第一层
        var parent: Int64?
        /// 缩进几格（第一层 0）
        var indent: Int
        /// 现在就在这里（打勾、禁用）
        var current: Bool
        /// 放不进去的原因（禁用、滑过说明）；可以放是 nil
        var problem: MoveProblem?
    }

    /// 「移到…」列的位置：「第一层」和照路径顺序的文件夹；自己、自己的子孙、共用文件夹、第三层（本来就不能有子文件夹）不列，
    /// 放完超过三层、那一层有同名的禁用。自己是共用文件夹时是空的（共用文件夹不能移）
    func moveTargets(_ id: Int64) -> [MoveTarget] {
        guard let folder = byId[id], folder.shared == 0 else { return [] }
        let excluded = subtree(id)
        func target(_ parent: Int64?) -> MoveTarget {
            let current = self.parent(id) == parent
            return MoveTarget(parent: parent, indent: parent.map { depth($0) - 1 } ?? 0, current: current,
                              problem: current ? nil : moveProblem(id, to: parent))
        }
        return [target(nil)] + sortedByPath().filter { !excluded.contains($0) && canCreate(under: $0) }.map(target)
    }

    /// 依文件夹分组的顺序（R153.6）：照完整路径，不在文件夹（nil）的放最后
    func groupOrder(_ folders: Set<Int64?>) -> [Int64?] {
        folders.sorted { a, b in
            guard let a, let b else { return a != nil && b == nil }
            let pa = path(a), pb = path(b)
            return pa == pb ? a < b : Self.pathLess(pa, pb)
        }
    }

    /// 共用（R153.7）：第一层、里面没有子文件夹
    func canShare(_ id: Int64) -> Bool { byId[id] != nil && parent(id) == nil && !hasChildren(id) }

    /// 路径的排序：一层一层照名称比（短的在前）
    static func pathLess(_ a: [String], _ b: [String]) -> Bool {
        for (x, y) in zip(a, b) {
            switch x.localizedStandardCompare(y) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: continue
            }
        }
        return a.count < b.count
    }

    /// 所有文件夹照完整路径排序（菜单、自动加入的条件），id 小的在前
    func sortedByPath() -> [Int64] {
        let paths = Dictionary(uniqueKeysWithValues: byId.keys.map { ($0, path($0)) })
        return byId.keys.sorted { a, b in
            let pa = paths[a]!, pb = paths[b]!
            if pa == pb { return a < b }
            return Self.pathLess(pa, pb)
        }
    }
}
