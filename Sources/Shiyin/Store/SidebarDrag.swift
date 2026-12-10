import AppKit
import UniformTypeIdentifiers

// MARK: - 拖动（R103、design §77）

extension UTType {
    /// 拖的会议（id 用逗号分开），只在拾音里面（Info.plist 声明）
    static let shiyinMeetingIDs = UTType(exportedAs: "com.weiwei.shiyin.meeting-ids")
    /// 拖的文件夹（键：folderid:<id>）
    static let shiyinSidebarItem = UTType(exportedAs: "com.weiwei.shiyin.sidebar-item")
}

/// 侧栏「文件夹」那一段的一列
struct SidebarFolderItem: Identifiable {
    var folderId: Int64
    var name: String
    var count: Int
    /// 第一层是 0（子文件夹一层缩进一格，R153.3）
    var depth = 0

    var key: String { AppModel.folderKey(folderId) }
    var id: String { key }
}

/// 侧栏「文件夹」那一段看得到的一行（R153.3）：文件夹，或展开的文件夹这一层最近的会议（排在它的子文件夹后面）
enum SidebarFolderLine: Identifiable {
    case folder(SidebarFolderItem)
    case peek(folderId: Int64, depth: Int)

    var id: String {
        switch self {
        case .folder(let item): item.key
        case .peek(let folderId, _): "peek-" + AppModel.folderKey(folderId)
        }
    }
}

extension AppModel {
    /// 拖动排序的键 → 文件夹 id
    nonisolated static func folderId(fromKey key: String) -> Int64? {
        key.hasPrefix("folderid:") ? Int64(key.dropFirst("folderid:".count)) : nil
    }

    /// 同一层的文件夹（parent nil 是第一层）：拖动排过的照 sidebarOrder，没排过的（新的）在后面，照名称
    func sidebarChildren(_ parent: Int64?) -> [SidebarFolderItem] { sidebarChildren(parent, sidebarOrderContext) }

    /// 排侧栏要用的：各文件夹的场数、拖动排过的顺序。走整棵树（每次重画）时只算一次，
    /// 原本每个文件夹都把所有会议重算一次（O(文件夹 × 会议)，code review 2026-12-07）
    private struct SidebarOrderContext {
        let counts: [Int64: Int]
        let rank: [String: Int]
    }

    private var sidebarOrderContext: SidebarOrderContext {
        SidebarOrderContext(counts: Dictionary(grouping: meetings.compactMap(\.meeting.folderId), by: { $0 }).mapValues(\.count),
                            rank: Dictionary(sidebarOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    private func sidebarChildren(_ parent: Int64?, _ context: SidebarOrderContext) -> [SidebarFolderItem] {
        let tree = folderTree
        let counts = context.counts
        let depth = parent.map { tree.depth($0) } ?? 0
        let defaults = tree.childIds(parent).compactMap { id in tree.folder(id).map { SidebarFolderItem(folderId: id, name: $0.name, count: counts[id] ?? 0, depth: depth) } }
            .sorted { a, b in
                let order = a.name.localizedStandardCompare(b.name)
                return order == .orderedSame ? a.folderId < b.folderId : order == .orderedAscending
            }
        let rank = context.rank
        return defaults.enumerated().sorted { a, b in
            switch (rank[a.element.key], rank[b.element.key]) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// 所有文件夹照侧栏的顺序：每个文件夹后面接它的子文件夹（不管有没有展开）
    var sidebarFolderItems: [SidebarFolderItem] { sidebarFolderItems(replacing: nil) }

    /// replacing：某一层换成这个顺序（拖动排序后写回 sidebarOrder 用）
    private func sidebarFolderItems(replacing: (parent: Int64?, items: [SidebarFolderItem])?) -> [SidebarFolderItem] {
        var out: [SidebarFolderItem] = []
        var seen: Set<Int64> = []
        let context = sidebarOrderContext
        func visit(_ parent: Int64?) {
            let items = replacing.flatMap { $0.parent == parent ? $0.items : nil } ?? sidebarChildren(parent, context)
            for item in items where seen.insert(item.folderId).inserted {
                out.append(item)
                visit(item.folderId)
            }
        }
        visit(nil)
        return out
    }

    /// 侧栏「文件夹」那一段看得到的行（R153.3）：展开的文件夹先列子文件夹（各自可以再展开），再列这一层最近的会议；
    /// 收起时子文件夹一起藏起来
    var sidebarFolderLines: [SidebarFolderLine] {
        var out: [SidebarFolderLine] = []
        var seen: Set<Int64> = []
        let context = sidebarOrderContext
        func visit(_ parent: Int64?) {
            for item in sidebarChildren(parent, context) where seen.insert(item.folderId).inserted {
                out.append(.folder(item))
                guard isRowExpanded(item.key) else { continue }
                visit(item.folderId)
                out.append(.peek(folderId: item.folderId, depth: item.depth))
            }
        }
        visit(nil)
        return out
    }

    /// 把一个文件夹拖到另一个的前面或后面（R103.2）：排序只在同一层里；不同层时先移到那一层再排序（R153.4，不能放的不动）
    func moveSidebarItem(_ key: String, to target: String, before: Bool) {
        guard key != target, let dragged = Self.folderId(fromKey: key), let targetId = Self.folderId(fromKey: target),
              folderTree.folder(dragged) != nil, folderTree.folder(targetId) != nil else { return }
        let parent = folderTree.parent(targetId)
        if folderTree.parent(dragged) != parent {
            guard folderTree.moveProblem(dragged, to: parent) == nil else { return }
            moveFolder(dragged, parent: parent)
            guard folderTree.parent(dragged) == parent else { return }
        }
        var items = sidebarChildren(parent)
        guard let from = items.firstIndex(where: { $0.key == key }) else { return }
        let moved = items.remove(at: from)
        guard let to = items.firstIndex(where: { $0.key == target }) else { return }
        items.insert(moved, at: before ? to : to + 1)
        sidebarOrder = sidebarFolderItems(replacing: (parent, items)).map(\.key)
    }

    /// 往上、往下移一格（VoiceOver 的动作）：同一层里
    func moveSidebarItem(_ key: String, by offset: Int) {
        guard let id = Self.folderId(fromKey: key), folderTree.folder(id) != nil else { return }
        let keys = sidebarChildren(folderTree.parent(id)).map(\.key)
        guard let i = keys.firstIndex(of: key), keys.indices.contains(i + offset) else { return }
        moveSidebarItem(key, to: keys[i + offset], before: offset < 0)
    }

    /// 拖一个文件夹放到另一个文件夹上（R153.4）：放进去、放在前面或后面（那一层）可不可以
    func canDropSidebarItem(_ key: String, on target: String, _ state: SidebarDropState) -> Bool {
        guard let dragged = Self.folderId(fromKey: key), let targetId = Self.folderId(fromKey: target), dragged != targetId else { return false }
        switch state {
        case .into: return folderTree.moveProblem(dragged, to: targetId) == nil && folderTree.parent(dragged) != targetId
        case .before, .after:
            let parent = folderTree.parent(targetId)
            return folderTree.parent(dragged) == parent || folderTree.moveProblem(dragged, to: parent) == nil
        }
    }

    /// 拖一场会议时带的会议：在多选里就是整个多选（列表的顺序）
    func dragIDs(for id: Int64) -> [Int64] {
        let multi = multiSelected
        return multi.count > 1 && multi.contains(id) ? multi : [id]
    }

    /// 点下面列表的会议（design §77）：一般是只选这场；⌘ 加入或拿掉；⇧ 从上一次点的那场选到这场（照列表看到的顺序）
    func clickMeetingRow(_ id: Int64, modifiers: NSEvent.ModifierFlags) {
        // 看着词汇表时点会议：回到会议（R129）
        if sidebarMode == .glossary { sidebarMode = .meetings }
        if modifiers.contains(.command) {
            var ids = listSelection
            if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
            listSelection = ids
            selectionAnchor = id
        } else if modifiers.contains(.shift), let anchor = selectionAnchor ?? selection {
            let order = meetingGroups.flatMap(\.rows).map(\.id)
            if let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id) {
                listSelection = Set(order[min(a, b)...max(a, b)])
            } else {
                listSelection = [id]
            }
        } else {
            listSelection = [id]
            selectionAnchor = id
        }
    }

    /// 会议拖到下面列表的标题：移进现在看的文件夹；「其他会议」是移出文件夹
    func dropOnListHeader(_ ids: [Int64]) {
        if let folder = folderFilter {
            moveToFolder(ids, folderId: folder)
        } else if listShowsOthersOnly {
            let inFolder = ids.filter { id in meetings.first { $0.id == id }?.meeting.folderId != nil }
            if inFolder.isEmpty {
                noticeMessage = ids.count == 1 ? String(localized: "这场会议没有在任何文件夹里") : String(localized: "这些会议都没有在文件夹里")
            } else {
                moveToFolder(inFolder, folderId: nil)
            }
        }
    }

    /// 下面列表的标题能不能收会议（看所有会议、有筛选时不行）
    var listHeaderAcceptsMeetings: Bool {
        !showTrash && (folderFilter != nil || listShowsOthersOnly)
    }

    /// 从 Finder 拖到文件夹上的文件：导入到那个文件夹（R103.3）；参考文件（PDF 这类）要拖到会议页
    func importDropped(_ urls: [URL], into folder: Int64) {
        let files = urls.filter { !DocumentReader.isDroppedDocument($0) }
        if files.isEmpty {
            errorMessage = String(localized: "参考文件请拖到会议页，会加进那场会议")
            return
        }
        importFolderOverride = folder
        requestImport(files)
        importFolderOverride = nil
        if showImportSheet { pendingImportFolder = folder }
    }
}
