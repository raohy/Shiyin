import AppKit
import SwiftUI

// MARK: - 自己画的菜单（R105、design §79）

/// 「⋯」和右键菜单的一项（自己画的菜单：圆角深色面板、细线图标、右边灰色的快捷键、子菜单「›」）
struct MenuEntry: Identifiable {
    enum Kind {
        case action(() -> Void)
        case submenu([MenuEntry])
        case divider
        /// 段落的小灰字（「模板」「会议语言」），不能选
        case header
    }

    let id = UUID()
    var title = ""
    var icon: String?
    /// 只是提示（例如 ↩、⌘⌫），不注册快捷键
    var shortcut: String?
    /// 标题下面一行小灰字（「从网址导入…」的「视频、音档、分享链接」，design §131.8）；有的话这一项比较高
    var detail: String?
    /// 标题后面的小标签（声纹自动带入的与会者「自动」，GitHub #61），同会议页名字后面的那个
    var badge: String?
    var destructive = false
    var enabled = true
    var kind: Kind
    /// 缩进几格（子文件夹，R153.6）：一格 16 pt
    var indent = 0
    /// 滑过的说明（禁用的原因，例如「子文件夹、有子文件夹的文件夹不能共用」）
    var help: String?
    /// 辅助功能念的名字（子文件夹念完整路径）；nil 照标题
    var accessibilityName: String?

    static func action(_ title: String, icon: String? = nil, shortcut: String? = nil, detail: String? = nil, destructive: Bool = false,
                       enabled: Bool = true, indent: Int = 0, help: String? = nil, accessibilityName: String? = nil,
                       _ action: @escaping () -> Void) -> MenuEntry {
        MenuEntry(title: title, icon: icon, shortcut: shortcut, detail: detail, destructive: destructive, enabled: enabled, kind: .action(action),
                  indent: indent, help: help, accessibilityName: accessibilityName)
    }

    /// 系统菜单（菜单列、SwiftUI 的 Menu）的缩进：标题前面加全角空白（NSMenuItem 的 indentationLevel SwiftUI 拿不到）
    var indentedTitle: String { Self.indented(title, indent) }

    static func indented(_ title: String, _ indent: Int) -> String { String(repeating: "\u{3000}", count: max(0, indent)) + title }

    static func submenu(_ title: String, icon: String? = nil, badge: String? = nil, _ items: [MenuEntry]) -> MenuEntry {
        MenuEntry(title: title, icon: icon, badge: badge, enabled: !items.isEmpty, kind: .submenu(items))
    }

    static var divider: MenuEntry { MenuEntry(kind: .divider) }

    static func header(_ title: String) -> MenuEntry { MenuEntry(title: title, enabled: false, kind: .header) }

    /// 开关（取代菜单里的 Toggle）：开着时打勾
    static func toggle(_ title: String, isOn: Bool, enabled: Bool = true, _ set: @escaping (Bool) -> Void) -> MenuEntry {
        .action(title, icon: isOn ? "checkmark" : nil, enabled: enabled) { set(!isOn) }
    }

    /// 单选（取代 Picker）：选到的那一项打勾
    static func choices<Value: Equatable>(_ options: [(value: Value, title: String)], selected: Value,
                                          _ pick: @escaping (Value) -> Void) -> [MenuEntry] {
        options.map { option in .action(option.title, icon: option.value == selected ? "checkmark" : nil) { pick(option.value) } }
    }

    #if DEBUG
    /// DEBUG：菜单的项目一行一个（子菜单写「移到文件夹 ▸ 客户」，缩进是全角空白，禁用的加「（禁用）」、打勾的图标加「（✓）」）
    static func debugTitles(_ entries: [MenuEntry], _ prefix: String = "") -> [String] {
        entries.flatMap { e -> [String] in
            if e.isDivider { return [prefix + "——"] }
            if e.isHeader { return [prefix + "【\(e.title)】"] }   // l10n-skip
            let line = prefix + e.indentedTitle + (e.badge.map { "［\($0)］" } ?? "")   // l10n-skip
                + (e.shortcut.map { "（\($0)）" } ?? "") + (e.destructive ? "（红）" : "")   // l10n-skip
                + (e.icon == "checkmark" ? "（✓）" : "") + (e.enabled ? "" : "（禁用）")   // l10n-skip
            if case .submenu(let items) = e.kind { return [line] + debugTitles(items, prefix + e.title + " ▸ ") }
            return [line]
        }
    }
    #endif

    var isDivider: Bool { if case .divider = kind { true } else { false } }
    var isHeader: Bool { if case .header = kind { true } else { false } }
}

/// 开着的菜单：一个透明的面板（不抢焦点，跟系统菜单一样主窗口照样是作用中的），子菜单画在旁边、面板跟着变大。
/// 点击单外面、按 Esc、选了一项、切到别的 app 就关
@MainActor
final class FloatingMenuController {
    static let shared = FloatingMenuController()

    private var panel: NSPanel?
    private var monitors: [Any] = []
    /// 菜单开着时让作用中的窗口送鼠标移动事件（滑过靠它，见 installMonitors），关掉时改回原本的
    private var movedWindow: (window: NSWindow, accepted: Bool)?
    private var state: FloatingMenuState?
    /// 看得到的第一层、子菜单（不含阴影的边）在屏幕上的位置，菜单所在屏幕可以用的范围（扣掉菜单列、Dock）
    private var menuRect: NSRect = .zero
    private var submenuRect: NSRect?
    private var screenFrame: NSRect = .zero
    /// 量过的子菜单大小（第一层的位置当键）
    private var submenuSizes: [Int: CGSize] = [:]

    var isOpen: Bool { panel != nil }

    #if DEBUG
    /// DEBUG 验收时用户在用别的 app，点别的 app 不关菜单（floatothers off）
    var ignoreOtherApps = false

    /// DEBUG：开着的菜单的项目（子菜单写「移到文件夹 ▸ 客户」）、选某一项
    var debugTitles: [String] { state.map { MenuEntry.debugTitles($0.entries) } ?? [] }

    func debugPick(_ path: String) {
        guard let state else { return }
        var entries = state.entries
        let parts = path.components(separatedBy: " ▸ ")
        for (i, part) in parts.enumerated() {
            // 同名的子文件夹用完整路径（辅助功能的名字）指定
            guard let entry = entries.first(where: { $0.title == part }) ?? entries.first(where: { $0.accessibilityName == part }) else { return }
            if i == parts.count - 1 { state.activate(entry) } else if case .submenu(let items) = entry.kind { entries = items }
        }
    }

    var debugWindowNumber: Int { panel?.windowNumber ?? -1 }

    /// DEBUG：面板、第一层、子菜单、屏幕可以用的范围（屏幕座标，左下原点）；比屏幕高的那一块在卷
    var debugLayout: [String: Any] {
        func rect(_ r: NSRect?) -> [Double] { r.map { [$0.minX, $0.minY, $0.width, $0.height].map { Double($0) } } ?? [] }
        guard let panel, let state else { return [:] }
        return ["panel": rect(panel.frame), "menu": rect(menuRect), "submenu": rect(submenuRect), "screen": rect(screenFrame),
                "menuScrolls": state.scrolls(sub: false), "submenuScrolls": state.scrolls(sub: true)]
    }

    var debugState: String {
        guard let state else { return "" }
        let mouse = state.lastPoint.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-"
        return "open=\(state.openSubmenu ?? -1) hl=\(state.highlighted ?? -1) sub=\(state.subHighlighted ?? -1) frame=\(state.submenuFrame) mouse=\(mouse)"
    }
    #endif

    /// 在屏幕上的一点打开（右键）：左上角对齐这一点
    func show(_ entries: [MenuEntry], at point: NSPoint, from parent: NSWindow? = nil) {
        show(entries, anchor: NSRect(origin: point, size: .zero), gap: 0, from: parent)
    }

    /// 在一个 view 下面打开（「⋯」按钮）
    func show(_ entries: [MenuEntry], below view: NSView) {
        guard let window = view.window else { return }
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        show(entries, anchor: rect, gap: 4, from: window)
    }

    /// 菜单的左上角对齐 anchor 的左下（往下 gap）。同系统菜单（GitHub #44）：下面放不下、上面比较宽时开在 anchor 上面，
    /// 右边放不下时右缘对齐 anchor 的右边（右键就是开在光标左边），还超出就挪进屏幕；比屏幕高的菜单滚动
    private func show(_ entries: [MenuEntry], anchor: NSRect, gap: CGFloat, from parent: NSWindow?) {
        close()
        guard !entries.isEmpty else { return }
        screenFrame = (NSScreen.screens.first { $0.frame.contains(anchor.origin) } ?? parent?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let state = FloatingMenuState(entries: entries) { [weak self] in self?.close() }
        state.placeSubmenu = { [weak self] index in self?.placeSubmenu(index) }
        self.state = state
        let host = NSHostingView(rootView: FloatingMenuView(state: state))
        let size = Self.size(host, limit: screenFrame.height)
        // 先量再清掉：sizingOptions 是空的时候 fittingSize 一律是 0×0（5.5.3 以前因此往上、往左挪从没作用过，菜单一律往下长）。
        // 清掉是为了面板的大小由这里决定，不被内容的限制条件拉着跑
        host.sizingOptions = []
        state.mainSize = size
        state.heightLimit = screenFrame.height

        let below = anchor.minY - gap - screenFrame.minY, above = screenFrame.maxY - anchor.maxY - gap
        var top = size.height <= below || below >= above ? anchor.minY - gap : anchor.maxY + gap + size.height
        top = min(max(top, screenFrame.minY + size.height), screenFrame.maxY)
        var left = anchor.minX
        if left + size.width > screenFrame.maxX { left = anchor.maxX - size.width }
        left = min(max(left, screenFrame.minX), screenFrame.maxX - size.width)
        menuRect = NSRect(x: left, y: top - size.height, width: size.width, height: size.height)

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        // 主窗口在桌面层（DEBUG 验收时放在所有窗口后面）时菜单也跟着放低，不出现在用户的画面上
        if let parent, parent.level < .normal {
            panel.level = NSWindow.Level(rawValue: parent.level.rawValue + 1)
        } else {
            panel.level = .popUpMenu
        }
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false   // 阴影画在内容里（圆角）
        panel.hidesOnDeactivate = true
        panel.contentView = host
        self.panel = panel
        layout()
        panel.orderFront(nil)
        installMonitors()
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if let movedWindow { movedWindow.window.acceptsMouseMovedEvents = movedWindow.accepted }
        movedWindow = nil
        panel?.orderOut(nil)
        panel = nil
        state = nil
        submenuRect = nil
        submenuSizes = [:]
    }

    /// 菜单画出来的大小（不含阴影的边），高度最多 limit（再高就卷）
    private static func size(_ host: NSView, limit: CGFloat) -> CGSize {
        let inset = FloatingMenuView.shadowInset, fitting = host.fittingSize
        return CGSize(width: fitting.width - 2 * inset, height: min(fitting.height - 2 * inset, limit))
    }

    /// 子菜单打开、换、关上时排位置（state 换 openSubmenu 时叫）：跟它那一列同高，下面放不下就往上挪；
    /// 右边放不下、左边比较宽时开在第一层的左边（同系统菜单）。第一层不动
    private func placeSubmenu(_ index: Int?) {
        guard let state, let panel, let index, state.entries.indices.contains(index),
              case .submenu(let items) = state.entries[index].kind else {
            submenuRect = nil
            layout()
            return
        }
        let size = submenuSizes[index] ?? Self.size(NSHostingView(rootView: FloatingMenuView(state: FloatingMenuState(entries: items) {})),
                                                    limit: screenFrame.height)
        submenuSizes[index] = size
        state.subSize = size
        // 那一列的上缘：照画面回报的框（第一层卷过也对），还没有的话照列数算。子菜单的面板比它的第一列高 5（内距）
        let rowTop = state.rowFrames[index].map { panel.frame.maxY - $0.minY }
            ?? menuRect.maxY - FloatingMenuView.padding - FloatingMenuView.height(of: Array(state.entries.prefix(index)), padded: false)
        let top = min(max(rowTop + FloatingMenuView.padding, screenFrame.minY + size.height), screenFrame.maxY)
        let spacing = FloatingMenuView.submenuSpacing
        let right = screenFrame.maxX - menuRect.maxX - spacing, left = menuRect.minX - spacing - screenFrame.minX
        let x = size.width <= right || right >= left ? menuRect.maxX + spacing : menuRect.minX - spacing - size.width
        submenuRect = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        layout()
    }

    /// 面板＝第一层和子菜单合起来、往外留阴影的边；两块在面板里的位置交给画面（左上原点）
    private func layout() {
        guard let panel, let state else { return }
        let union = submenuRect.map { menuRect.union($0) } ?? menuRect
        func origin(_ r: NSRect) -> CGPoint { CGPoint(x: r.minX - union.minX, y: union.maxY - r.maxY) }
        state.mainOrigin = origin(menuRect)
        state.subOrigin = submenuRect.map(origin) ?? .zero
        let inset = FloatingMenuView.shadowInset
        panel.setFrame(union.insetBy(dx: -inset, dy: -inset), display: true)
    }

    private func installMonitors() {
        // 点在菜单外面：关掉，这一下不往下传（同系统菜单）
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.window === panel { return event }
            self.close()
            return nil
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            Task { @MainActor in
                #if DEBUG
                if self?.ignoreOtherApps == true { return }
                #endif
                self?.close()
            }
        }) { monitors.append(m) }
        // 滑过：面板不是作用中的窗口，SwiftUI 的 onHover 有时慢半拍（快速斜着移到子菜单时经过的列来不及算），
        // app 收到鼠标移动就自己算光标在哪一列
        if let key = NSApp.keyWindow {
            movedWindow = (key, key.acceptsMouseMovedEvents)
            key.acceptsMouseMovedEvents = true
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { [weak self] event in
            guard let self, let panel = self.panel, let content = panel.contentView else { return event }
            // 事件的位置换成面板里的位置（左上原点）
            let screen = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? event.locationInWindow
            let point = panel.convertPoint(fromScreen: screen)
            self.state?.trackMouse(CGPoint(x: point.x, y: content.bounds.height - point.y))
            return event
        }) { monitors.append(m) }
        // 键盘：上下移、Return 选、→ 打开子菜单、← 回上一层、Esc 关
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, let state = self.state else { return event }
            return state.handleKey(event) ? nil : event
        }) { monitors.append(m) }
    }
}

/// 菜单的状态：鼠标或键盘移到哪一项、哪个子菜单开着
@Observable
@MainActor
final class FloatingMenuState {
    let entries: [MenuEntry]
    let dismiss: () -> Void
    /// 第一层亮着的那一项、开着的子菜单（第一层的位置）、子菜单里亮着的那一项
    var highlighted: Int?
    private(set) var openSubmenu: Int?
    var subHighlighted: Int?

    /// 排版（FloatingMenuController 照屏幕算好）：第一层、子菜单在面板里的位置（阴影的边以内，左上原点）和大小，
    /// 比 heightLimit（屏幕可以用的高度）高的那一块滚动。nil 是照内容的大小（量大小的时候）
    var mainOrigin: CGPoint = .zero
    var subOrigin: CGPoint = .zero
    var mainSize: CGSize?
    var subSize: CGSize?
    var heightLimit: CGFloat = .infinity
    /// 换子菜单时请 controller 排位置
    @ObservationIgnored var placeSubmenu: ((Int?) -> Void)?

    init(entries: [MenuEntry], dismiss: @escaping () -> Void) {
        self.entries = entries
        self.dismiss = dismiss
    }

    var submenuEntries: [MenuEntry] {
        guard let i = openSubmenu, case .submenu(let items) = entries[i].kind else { return [] }
        return items
    }

    func setOpenSubmenu(_ index: Int?) {
        guard openSubmenu != index else { return }
        openSubmenu = index
        placeSubmenu?(index)
    }

    /// 这一块比屏幕高、在卷
    func scrolls(sub: Bool) -> Bool {
        FloatingMenuView.height(of: sub ? submenuEntries : entries) > heightLimit + 0.5
    }

    func activate(_ entry: MenuEntry) {
        guard entry.enabled, case .action(let action) = entry.kind else { return }
        dismiss()
        action()
    }

    /// 子菜单开着时滑到别的列：光标正往子菜单移（斜着经过别的列）才等一下再换，这段时间滑进子菜单就不换；
    /// 一经过就换掉的话子菜单点不到（2026-11-17 自己验收时发现）。其他时候马上换（同系统菜单）：原本一律等 0.45 秒，
    /// 「+N」里一个人换到下一个人都要等（GitHub #66）
    @ObservationIgnored private var pendingSwitch: Task<Void, Never>?
    /// 子菜单在面板里的框、最后一次鼠标移动的位置（都是左上原点）：换子菜单之前看光标是不是已经在子菜单里
    @ObservationIgnored var submenuFrame: CGRect = .zero
    @ObservationIgnored var lastPoint: CGPoint?
    /// 最近几次鼠标移动的位置（旧的在前）：看方向用几次之前的位置当起点，一次移动的位移太小、方向不准
    /// （斜着移的时候也常有一下只往下动），只看一下的话斜着移向子菜单会被当成换人、子菜单被换掉
    @ObservationIgnored private var recentPoints: [CGPoint] = []

    func hover(_ index: Int, from previous: CGPoint? = nil) {
        highlighted = index
        pendingSwitch?.cancel()
        let apply = { [weak self] in
            guard let self else { return }
            if case .submenu = self.entries[index].kind, self.entries[index].enabled {
                if self.openSubmenu != index { self.subHighlighted = nil; self.subRowFrames = [:]; self.setOpenSubmenu(index) }
            } else {
                self.subRowFrames = [:]
                self.setOpenSubmenu(nil)
            }
        }
        guard openSubmenu != nil, openSubmenu != index, let point = lastPoint,
              Self.heading(from: previous, to: point, toward: submenuFrame) else { apply(); return }
        pendingSwitch = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            if let point = self.lastPoint, self.submenuFrame.insetBy(dx: -4, dy: -4).contains(point) {
                self.highlighted = self.openSubmenu
                return
            }
            apply()
        }
    }

    /// 每一列在面板里的框（左上原点）：第一层、子菜单分开放
    @ObservationIgnored var rowFrames: [Int: CGRect] = [:]
    @ObservationIgnored var subRowFrames: [Int: CGRect] = [:]

    /// 光标移动：照现在的位置亮那一列（第一层换列会开、换子菜单；离开菜单时只留子菜单那一列亮着）

    func trackMouse(_ point: CGPoint) {
        let previous = recentPoints.first
        recentPoints.append(point)
        if recentPoints.count > 4 { recentPoints.removeFirst() }
        lastPoint = point
        if openSubmenu != nil, let j = subRowFrames.first(where: { $0.value.contains(point) })?.key {
            if subHighlighted != j { hoverSubmenu(j) }
        } else if let i = rowFrames.first(where: { $0.value.contains(point) })?.key {
            if highlighted != i || (openSubmenu == nil && isSubmenu(i)) { hover(i, from: previous) }
        } else if openSubmenu == nil || !submenuFrame.contains(point) {
            if highlighted != openSubmenu { highlighted = openSubmenu }
            if subHighlighted != nil { subHighlighted = nil }
        }
    }

    private func isSubmenu(_ i: Int) -> Bool { if case .submenu = entries[i].kind { true } else { false } }

    /// 光标是不是正往子菜单移：往子菜单那一边移动，而且落在「起点（几次移动之前的位置）、子菜单靠近这边的上下两角」围成的三角形里（上下多留 4 点）
    nonisolated static func heading(from previous: CGPoint?, to point: CGPoint, toward submenu: CGRect) -> Bool {
        guard let previous, submenu.width > 0, submenu.height > 0 else { return false }
        let right = submenu.midX > previous.x
        guard right ? point.x > previous.x : point.x < previous.x else { return false }
        let edge = right ? submenu.minX : submenu.maxX
        let a = CGPoint(x: edge, y: submenu.minY - 4), b = CGPoint(x: edge, y: submenu.maxY + 4)
        func cross(_ p: CGPoint, _ q: CGPoint) -> CGFloat { (q.x - p.x) * (point.y - p.y) - (q.y - p.y) * (point.x - p.x) }
        let sides = [cross(previous, a), cross(a, b), cross(b, previous)]
        return !(sides.contains { $0 < 0 } && sides.contains { $0 > 0 })
    }

    /// 滑进子菜单：取消还没换的，亮回子菜单那一列
    func hoverSubmenu(_ index: Int) {
        pendingSwitch?.cancel()
        subHighlighted = index
        highlighted = openSubmenu
    }

    /// 回传有没有处理
    func handleKey(_ event: NSEvent) -> Bool {
        let inSub = openSubmenu != nil && subHighlighted != nil
        func step(_ from: Int?, _ delta: Int, in list: [MenuEntry]? = nil) -> Int? {
            let list = list ?? (inSub ? submenuEntries : entries)
            let usable = list.indices.filter { !list[$0].isDivider && !list[$0].isHeader && list[$0].enabled }
            guard !usable.isEmpty else { return nil }
            guard let from, let i = usable.firstIndex(of: from) else { return delta > 0 ? usable.first : usable.last }
            return usable[(i + delta + usable.count) % usable.count]
        }
        switch event.keyCode {
        case 53:   // Esc
            if inSub { subHighlighted = nil; setOpenSubmenu(nil) } else { dismiss() }
        case 125, 126:   // ↓ ↑
            let delta = event.keyCode == 125 ? 1 : -1
            if inSub { subHighlighted = step(subHighlighted, delta) } else { highlighted = step(highlighted, delta); setOpenSubmenu(nil) }
        case 124:   // →
            if !inSub, let i = highlighted, case .submenu(let items) = entries[i].kind, entries[i].enabled {
                setOpenSubmenu(i)
                subHighlighted = step(nil, 1, in: items)
            }
        case 123:   // ←
            if inSub { subHighlighted = nil; setOpenSubmenu(nil) }
        case 36, 76:   // Return、Enter
            if inSub, let j = subHighlighted { activate(submenuEntries[j]) }
            else if let i = highlighted {
                if case .submenu(let items) = entries[i].kind { setOpenSubmenu(i); subHighlighted = step(nil, 1, in: items) } else { activate(entries[i]) }
            }
        default:
            return false
        }
        return true
    }
}

/// 菜单的样子：圆角 14 的面板（深色模式深灰、浅色白），每一项高 30：细线图标、字、右边灰色的快捷键或「›」
struct FloatingMenuView: View {
    let state: FloatingMenuState

    var body: some View {
        // 两块的位置由 FloatingMenuController 照屏幕算（子菜单可能在左边、比第一层高）。
        // 用 padding 不用 offset：面板的大小要算到挪过的部分，不然被切掉
        ZStack(alignment: .topLeading) {
            panel(state.entries, sub: false, size: state.mainSize)
                .padding(.leading, state.mainOrigin.x).padding(.top, state.mainOrigin.y)
            if state.openSubmenu != nil {
                panel(state.submenuEntries, sub: true, size: state.subSize)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { state.submenuFrame = $0 }
                    .padding(.leading, state.subOrigin.x).padding(.top, state.subOrigin.y)
            }
        }
        .padding(FloatingMenuView.shadowInset)   // 阴影的空间
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static let rowHeight: CGFloat = 30
    /// 有第二行小灰字的项目
    static let detailRowHeight: CGFloat = 44
    static let shadowInset: CGFloat = 12
    static let dividerHeight: CGFloat = 9
    /// 面板的内距、子菜单和第一层的间隔
    static let padding: CGFloat = 5
    static let submenuSpacing: CGFloat = 4

    /// 这些项目画出来的高度（段落标题跟列一样高）；padded 加上面板上下的内距
    static func height(of entries: [MenuEntry], padded: Bool = true) -> CGFloat {
        entries.reduce(0) { $0 + height(of: $1) } + (padded ? 2 * padding : 0)
    }

    static func height(of entry: MenuEntry) -> CGFloat {
        entry.isDivider ? dividerHeight : entry.detail == nil ? rowHeight : detailRowHeight
    }

    /// 一块菜单；比屏幕高（大小是量好再限高的）时滚动，键盘移到的那一项卷进来
    @ViewBuilder
    private func panel(_ entries: [MenuEntry], sub: Bool, size: CGSize?) -> some View {
        if let size, state.scrolls(sub: sub) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) { rows(entries, sub: sub) }
                    .onChange(of: sub ? state.subHighlighted : state.highlighted) { _, index in
                        if let index, entries.indices.contains(index) { proxy.scrollTo(entries[index].id) }
                    }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .floatingPanelChrome()
        } else {
            rows(entries, sub: sub)
                .fixedSize()
                .floatingPanelChrome()
        }
    }

    private func rows(_ entries: [MenuEntry], sub: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if entry.isDivider {
                    Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                } else if entry.isHeader {
                    // 段落的小灰字：跟列一样高（子菜单的位置照列数算），字对齐项目的文字
                    Text(entry.title)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 9 + 18 + 10)
                        .padding(.top, 4)
                        .frame(height: FloatingMenuView.rowHeight, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    row(entry, highlighted: sub ? state.subHighlighted == index : (state.highlighted == index || state.openSubmenu == index))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            if sub { state.subRowFrames[index] = frame } else { state.rowFrames[index] = frame }
                        }
                        .onTapGesture {
                            if case .submenu = entry.kind { if !sub { state.hover(index) } } else { state.activate(entry) }
                        }
                }
            }
        }
        .padding(FloatingMenuView.padding)
        .frame(minWidth: 200, alignment: .leading)
    }

    private func row(_ entry: MenuEntry, highlighted: Bool) -> some View {
        let color: Color = entry.destructive ? .red : .primary
        return HStack(spacing: 10) {
            // 子文件夹一层一格（R153.6）
            if entry.indent > 0 { Color.clear.frame(width: CGFloat(entry.indent) * 16 - 10, height: 1) }
            Group {
                if let icon = entry.icon { Image(systemName: icon) } else { Color.clear }
            }
            .font(.system(size: 14, weight: .light))
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.title).font(.system(size: 14)).lineLimit(1)
                    if let badge = entry.badge {
                        Text(badge)
                            .font(.system(size: 10))
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                if let detail = entry.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(Color(nsColor: .secondaryLabelColor)).lineLimit(1)
                }
            }
            Spacer(minLength: 16)
            // 快捷键、「›」一律灰色（删除那一项也是；.secondary 会跟着红色变淡红）
            if let shortcut = entry.shortcut {
                Text(shortcut).font(.system(size: 13)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            } else if case .submenu = entry.kind {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .frame(height: FloatingMenuView.height(of: entry))
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(highlighted && entry.enabled ? 0.09 : 0)))
        .contentShape(Rectangle())
        .opacity(entry.enabled ? 1 : 0.35)
        .help(entry.help ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .modifier(MenuEntryAccessibilityName(name: entry.accessibilityName))
    }
}

// MARK: - 「⋯」和右键

/// 抓一个 NSView 当菜单的位置（导出的「分享…」也用它放分享菜单）
final class MenuAnchorBox {
    weak var view: NSView?
}

struct MenuAnchor: NSViewRepresentable {
    let box: MenuAnchorBox
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

/// 下拉按钮（取代内容区的 Menu、Picker，R105.5、design §79.5）：内容、小的 chevron，按了在下面打开自己画的菜单。
/// 一般是滑过才有淡底；bordered 一直有淡底（取代原本有底的下拉选择器，例如「所有说话者」）。不用强调色
struct FloatingMenuDropdown<Content: View>: View {
    /// 辅助功能念的名字；DEBUG 的 `dropdown <名字>` 也用它找
    let name: String
    var bordered = false
    var chevron = true
    var help: String?
    let entries: () -> [MenuEntry]
    @ViewBuilder let content: () -> Content
    @State private var box = MenuAnchorBox()
    @State private var hovering = false

    var body: some View {
        Button { open() } label: {
            HStack(spacing: 4) {
                content()
                if chevron {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, bordered ? 10 : 6)
            .padding(.vertical, bordered ? 5 : 3)
            .background(Color.primary.opacity(bordered ? (hovering ? 0.1 : 0.06) : (hovering ? 0.06 : 0)), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .background(MenuAnchor(box: box))
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(help ?? "")
        .accessibilityLabel(Text(name))
        #if DEBUG
        .onAppear { FloatingMenuDropdownRegistry.shared.add(name, box: box, entries: entries) }
        #endif
    }

    private func open() {
        if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
    }
}

extension FloatingMenuDropdown where Content == Label<Text, Image> {
    /// 字加图标的下拉按钮
    init(_ title: String, systemImage: String, bordered: Bool = false, help: String? = nil, entries: @escaping () -> [MenuEntry]) {
        self.init(name: title, bordered: bordered, help: help, entries: entries) { Label(title, systemImage: systemImage) }
    }
}

extension FloatingMenuDropdown where Content == Text {
    /// 只有字的下拉按钮（字写目前的值，例如「所有说话者」）
    init(_ title: String, name: String? = nil, bordered: Bool = false, help: String? = nil, entries: @escaping () -> [MenuEntry]) {
        self.init(name: name ?? title, bordered: bordered, help: help, entries: entries) { Text(title) }
    }
}

#if DEBUG
/// DEBUG：`dropdown <名字>` 打开画面上的下拉按钮（背景的测试版点不到按钮，design §79.5）
@MainActor
final class FloatingMenuDropdownRegistry {
    static let shared = FloatingMenuDropdownRegistry()
    private var items: [String: (box: MenuAnchorBox, entries: () -> [MenuEntry])] = [:]

    func add(_ name: String, box: MenuAnchorBox, entries: @escaping () -> [MenuEntry]) { items[name] = (box, entries) }

    var names: [String] { items.filter { $0.value.box.view?.window != nil }.keys.sorted() }

    /// 名字完全相同的优先，不然是包含这个字的第一个（还在窗口里的）
    func open(_ name: String) -> Bool {
        let alive = items.filter { $0.value.box.view?.window != nil }
        guard let item = alive[name] ?? alive.first(where: { $0.key.contains(name) })?.value, let view = item.box.view else { return false }
        FloatingMenuController.shared.show(item.entries(), below: view)
        return true
    }
}
#endif

/// 有字的按钮打开自己画的菜单，挂在按钮下面（记录标签页的「版本记录」，design §89）；样子同旁边的「复原上一版」「编辑」
struct FloatingMenuLabelButton: View {
    let title: String
    let systemImage: String
    var help: String?
    /// 只放图标（编辑列，design §102.4）；title 给辅助功能
    var iconOnly = false
    let entries: () -> [MenuEntry]
    @State private var box = MenuAnchorBox()
    @State private var hovering = false

    var body: some View {
        Button {
            if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
        } label: {
            if iconOnly {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .light))
                    .frame(width: 26, height: 26)
                    .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .background(MenuAnchor(box: box))
            } else {
                Label(title, systemImage: systemImage).background(MenuAnchor(box: box))
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)   // 不用强调色（R128.6）
        .onHover { hovering = $0 }
        .help(help ?? "")
        .accessibilityLabel(Text(title))
    }
}

/// 列右边的「⋯」：打开自己画的菜单，挂在按钮下面
struct FloatingMenuButton: View {
    let entries: () -> [MenuEntry]
    @State private var box = MenuAnchorBox()

    var body: some View {
        Button {
            if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
                .background(NotInSnapshot { MenuAnchor(box: box) })
        }
        .buttonStyle(.borderless)
        .tint(.secondary)
        .help("更多动作")
        .accessibilityLabel(Text("更多动作"))
    }
}

/// 右键（或 Control-点一下）：在光标的地方打开自己画的菜单。列上盖一个不接任何事件的透明 view 只是记下位置，
/// app 层级的事件监看收到右键时找光标下面最小的那一个（展开的会议在文件夹列里面这种情况取里面的）
private struct RightClickCatcher: NSViewRepresentable {
    let entries: () -> [MenuEntry]

    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.entries = entries }

    final class CatcherView: NSView {
        var entries: (() -> [MenuEntry])?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { RightClickRegistry.shared.add(self) }
        }
    }
}

@MainActor
private final class RightClickRegistry {
    static let shared = RightClickRegistry()
    private let views = NSHashTable<RightClickCatcher.CatcherView>.weakObjects()
    private var monitor: Any?

    func add(_ view: RightClickCatcher.CatcherView) {
        views.add(view)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control), let self, let window = event.window else { return event }
            let hits = self.views.allObjects.filter { view in
                view.window === window && !view.isHiddenOrHasHiddenAncestor
                    && view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
            guard let view = hits.min(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }),
                  let entries = view.entries else { return event }
            FloatingMenuController.shared.show(entries(), at: window.convertPoint(toScreen: event.locationInWindow), from: window)
            return nil
        }
    }
}

extension View {
    /// 右键打开自己画的菜单（取代系统的 contextMenu）
    func floatingContextMenu(_ entries: @escaping () -> [MenuEntry]) -> some View {
        overlay(NotInSnapshot { RightClickCatcher(entries: entries) })
    }

    /// 列右边的「⋯」（滑过或选到时显示）＋右键，同一份菜单
    func floatingRowMenu(selected: Bool = false, _ entries: @escaping () -> [MenuEntry]) -> some View {
        modifier(FloatingRowMenuModifier(selected: selected, entries: entries))
    }
}

private struct FloatingRowMenuModifier: ViewModifier {
    var selected: Bool
    let entries: () -> [MenuEntry]
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 22)
            .floatingContextMenu(entries)
            // 「⋯」滑过或选到时才建：每一列都放一颗（含定位用的 NSView）时，长会议的记录一次几百颗，
            // 换会议时多花约 0.08 秒（2026-11-17 用用户资料的复本量到；用户觉得「卡卡的」）
            .overlay(alignment: .trailing) {
                if hovering || selected { FloatingMenuButton(entries: entries) }
            }
            .onHover { hovering = $0 }
            // VoiceOver 的「显示菜单」（VO-Shift-M）：同右键，在光标的位置打开
            .accessibilityAction(.showMenu) {
                guard let window = NSApp.keyWindow else { return }
                FloatingMenuController.shared.show(entries(), at: NSEvent.mouseLocation, from: window)
            }
    }
}

extension View {
    /// 浮出的面板的外框（自己画的菜单、议题带的卡片，design §79、§87）：圆角 14、深色 white 0.17／浅色白色、细框、阴影
    func floatingPanelChrome() -> some View {
        background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 1, alpha: 1)
                }))
                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
    }
}

/// 有另外的辅助功能名字（子文件夹的完整路径）时换掉标题
struct MenuEntryAccessibilityName: ViewModifier {
    let name: String?

    func body(content: Content) -> some View {
        if let name { content.accessibilityLabel(Text(name)) } else { content }
    }
}
