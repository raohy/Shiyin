import SwiftUI
import UniformTypeIdentifiers

// 侧栏的文件夹列和它的菜单、拖动（从 MainWindow.swift 分出来，2026-12-01）

/// 侧栏的文件夹列（R9.2）：所有会议、人物点了换下面的列表；文件夹点了在原地展开（R101）。有菜单时（文件夹，R100）滑过或选到时
/// 数量的位置换成「⋯」。整列用点击手势，不用 Button：List 里的按钮会把右键当成点击，右键菜单出不来
/// （2026-11-16 自己验收时发现）
struct FolderRow: View {
    @Environment(AppModel.self) private var model
    let name: String
    let count: Int
    let symbol: String
    let selected: Bool
    /// 文件夹（R101）：点了在原地展开、收起，图标换成打开或关着的文件夹（nil 是所有会议、人物这种一般的列）
    var folder: FolderState? = nil
    /// 拖动排序用的键（R103.2）；nil 不能拖
    var dragKey: String? = nil
    /// 收拖过来的会议、文件夹（排序）、文件（R103）
    var drop: SidebarRowDrop? = nil
    var menu: (() -> [MenuEntry])? = nil
    /// 辅助功能念的数量（默认「N 场」；词汇是「N 个词」）
    var countLabel: String? = nil
    /// 子文件夹缩进几格（R153.3，一格 16 pt）
    var indent = 0
    let action: () -> Void
    @State private var hovering = false
    @State private var dropState: SidebarDropState?
    @State private var height: CGFloat = 28

    /// 辅助功能的值：展开了没、几场（右边不显示场数）、共用文件夹
    private var accessibilityState: String {
        let meetings = countLabel ?? String(localized: "\(count) 场")
        guard let folder else { return meetings }
        let state = String(localized: "\(folder.expanded ? String(localized: "已展开") : String(localized: "已收起"))、\(meetings)")
        return folder.shared ? String(localized: "共用文件夹、\(state)") : state
    }

    struct FolderState {
        var expanded: Bool
        /// 右上角的标记：齿轮（有自动加入条件）
        var badge: String?
        /// 共用文件夹（R151.2）：名称旁边一个灰色的小 person.2
        var shared = false
    }

    var body: some View {
        let showMenu = menu != nil && (hovering || selected)
        let state = dropState
        let into = state == .into
        HStack {
            HStack {
                Label {
                    if folder?.shared == true {
                        HStack(spacing: 5) {
                            Text(name)
                            Image(systemName: "person.2").font(.system(size: 10)).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    } else {
                        Text(name)
                    }
                } icon: {
                    // 拖东西进来时也是打开的文件夹
                    if let folder { FolderGlyph(open: folder.expanded || into, badge: folder.badge) } else { Image(systemName: symbol) }
                }
                // 图标跟字同色（不用侧栏默认的主色）；选到时一块灰底，拖东西进来时青瓷绿
                .labelStyle(SidebarLabelStyle())
                .padding(.leading, CGFloat(indent) * SidebarPeekIndent.step)
                .foregroundStyle(into ? Color.celadon : .primary)
                // 辅助功能照旧是一颗按钮（「⋯」另外一颗）；文件夹的值是展开了没，可以往上、往下移（R103.2）
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                // 右边不显示场数，辅助功能照样念得到
                .accessibilityValue(Text(accessibilityState))
                .accessibilityAction(.default, action)
                .accessibilityActions {
                    if let dragKey {
                        Button("往上移") { model.moveSidebarItem(dragKey, by: -1) }
                        Button("往下移") { model.moveSidebarItem(dragKey, by: 1) }
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
            // 可以拖的列（文件夹）盖拖动把手：拖了排序，没拖就是点一下（R103.2、design §77）；其他列（所有会议、人物）
            // 盖只接点一下的 view，不用 onTapGesture（会让整个表格的点击卡住，见 sidebarClick）
            .modifier(FolderRowHandle(name: name, dragKey: dragKey, action: action))
            // 右边不放场数，滑过或选到时「⋯」
            if let menu {
                FloatingMenuButton(entries: menu)
                    .opacity(showMenu ? 1 : 0)
                    .allowsHitTesting(showMenu)
            }
        }
        .contentShape(Rectangle())
        .modifier(FolderRowContextMenu(menu: menu))
        .onHover { hovering = $0 }
        .sidebarHover(selected: selected)
        // 拖进来：整列一块青瓷绿的底；排序：上缘或下缘一条线（design §77）
        .background {
            RoundedRectangle(cornerRadius: SidebarHoverModifier.radius, style: .continuous)
                .fill(Color.celadon.opacity(into ? 0.18 : 0))
                .padding(.horizontal, -SidebarHoverModifier.inset.width)
                .padding(.vertical, -SidebarHoverModifier.inset.height)
        }
        .overlay(alignment: state == .after ? .bottom : .top) {
            if state == .before || state == .after {
                Capsule().fill(Color.celadon).frame(height: 2)
                    .padding(.horizontal, -SidebarHoverModifier.inset.width)
                    .offset(y: (state == .before ? -1 : 1) * (SidebarHoverModifier.inset.height + 1))
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .modifier(FolderRowDragModifier(drop: drop, height: height, state: $dropState))
    }
}

/// 有菜单的列：右键打开自己画的菜单（R105）
private struct FolderRowContextMenu: ViewModifier {
    let menu: (() -> [MenuEntry])?

    func body(content: Content) -> some View {
        if let menu { content.floatingContextMenu(menu) } else { content }
    }
}

/// 有键的列盖拖动把手
private struct FolderRowHandle: ViewModifier {
    let name: String
    let dragKey: String?
    let action: () -> Void

    func body(content: Content) -> some View {
        if let dragKey {
            content.sidebarDragHandle(type: .shiyinSidebarItem, label: name, data: { Data(dragKey.utf8) }, onClick: action)
        } else {
            content.sidebarClick(action)
        }
    }
}

/// 有 drop 的列收拖过来的会议、文件夹（排序）、文件
private struct FolderRowDragModifier: ViewModifier {
    let drop: SidebarRowDrop?
    let height: CGFloat
    @Binding var state: SidebarDropState?
    /// DEBUG 截屏（ImageRenderer）画不出收拖动的 view
    @Environment(\.snapshotMode) private var snapshotMode

    func body(content: Content) -> some View {
        if let drop, !snapshotMode {
            let types = [drop.meetings != nil ? UTType.shiyinMeetingIDs : nil, drop.item != nil || drop.into != nil ? .shiyinSidebarItem : nil,
                         drop.files != nil ? .fileURL : nil].compactMap { $0 }
            content.onDrop(of: types, delegate: SidebarRowDropDelegate(drop: drop, height: height, state: $state))
        } else {
            content
        }
    }
}

/// 「移到文件夹」菜单：既有的文件夹、新文件夹、移出文件夹（R9.2）
struct FolderMenu: View {
    @Environment(AppModel.self) private var model
    /// nil：目前选中的会议。工具列的菜单可能沿用之前建立的，按下时才决定是哪一场，不然会移到上一场会议
    var meetingIds: [Int64]? = nil
    /// 这几场现在在的文件夹；nil：工具列的菜单（按下时才决定是哪几场）
    var current: CommonFolder? = nil

    private var targets: [Int64] { meetingIds ?? [model.selection].compactMap { $0 } }

    var body: some View {
        Menu("移到文件夹", systemImage: "folder") {
            if meetingIds == nil || current == nil || current == .mixed {
                // 工具列的菜单内容不会更新，列出全部文件夹和固定的「移出文件夹」，选到原本的文件夹时 AppModel 会说明；
                // 多选而且在不同文件夹时也是这样
                ForEach(model.folders, id: \.id) { item in
                    folderButton(item.id, name: item.name)
                }
                if !model.folders.isEmpty { Divider() }
                Button("新文件夹…", systemImage: "folder.badge.plus") { if !targets.isEmpty { model.renameTarget = .newFolder(targets) } }
                Button("移出文件夹", systemImage: "minus.circle") { model.moveToFolder(targets, folderId: nil) }
            } else if case .same(let folder) = current {
                // 照路径顺序、子文件夹缩进（R153.6）；现在的那个打勾禁用
                ForEach(model.folders, id: \.id) { item in
                    folderButton(item.id, name: item.name, current: item.id == folder)
                }
                if !model.folders.isEmpty { Divider() }
                Button("新文件夹…", systemImage: "folder.badge.plus") { if !targets.isEmpty { model.renameTarget = .newFolder(targets) } }
                if let folder {
                    Button("移出「\(model.folderName(folder))」", systemImage: "minus.circle") { model.moveToFolder(targets, folderId: nil) }
                }
            }
        }
    }
}

extension FolderMenu {
    /// 一个文件夹：子文件夹缩进（标题前面加全角空白），辅助功能念完整路径
    fileprivate func folderButton(_ id: Int64, name: String, current: Bool = false) -> some View {
        Button { model.moveToFolder(targets, folderId: id) } label: {
            if current { Label(MenuEntry.indented(name, model.folderIndent(id)), systemImage: "checkmark") } else { Text(MenuEntry.indented(name, model.folderIndent(id))) }
        }
        .disabled(current)
        .accessibilityLabel(Text(model.folderPathText(id)))
    }
}

/// 正在编辑条件的文件夹（sheet(item:) 要 Identifiable）
struct EditingFolder: Identifiable {
    let id: Int64
}
