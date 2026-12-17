import AppKit
import SwiftUI

/// 录音岛（design §57、R81、D165、D166）：录音中、检测到会议时，屏幕上方正中间（有浏海就接在浏海两侧）的小窗口。
/// 全屏幕的 app 上、每个桌面都看得到；分享画面、截屏拍不到；不抢焦点
@MainActor
final class RecordingIsland {
    static let shared = RecordingIsland()

    /// 设置「在屏幕上方显示录音岛」（R81.8），默认开
    static var isEnabled: Bool { AppSettings.recordingIsland }

    /// 展开、收起的动画（IslandRoot）：同一个形状长大缩小。窗口变大时马上放大、形状在里面长；变小时等动画跑完才缩（shrinkDelay）
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.82)
    static let shrinkDelay: TimeInterval = 0.5
    /// 展开前先放大到这么大（展开后的大小还不知道），动画跑完再缩成展开后真正的大小
    static let canvas = CGSize(width: 420, height: 300)
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    let state = IslandState()
    private var panel: IslandPanel?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var contentSize = CGSize(width: 200, height: 32)
    /// 窗口现在该多大：平常等于 contentSize；收起的动画还在跑时是新旧的联集（每 0.5 秒的 update 也照这个放）
    private var windowSize = CGSize(width: 200, height: 32)
    /// 收起时晚一点才缩窗口（形状还在缩）
    private var shrinkTask: Task<Void, Never>?
    private weak var model: AppModel?

    func install(_ model: AppModel) {
        guard timer == nil else { return }
        self.model = model
        // 录音的状态、提醒都在 Recorder 上，每 0.5 秒看一次要不要出现、展开（便宜：只比对几个值）
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated { RecordingIsland.shared.update() }
        }
        // 换 app、换桌面、屏幕设置变了：重新放到目前在用的屏幕
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { RecordingIsland.shared.place(animated: false) }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RecordingIsland.shared.place(animated: false) }
        })
    }

    // MARK: 检测会议的提醒（R81.3）

    /// deadline、countdown：会议结束的倒数（R95）：消息每秒换成剩下的秒数，倒数完才收起来（不是 30 秒）。
    /// prompt 是 nil：定时停止的倒数（R110.3）
    func showPrompt(_ prompt: MeetingDetector.Prompt?, actions: [(id: String, title: String, action: () -> Void)], message: String,
                    deadline: Date? = nil, countdown: ((Int) -> String)? = nil) {
        let value = IslandState.Prompt(prompt: prompt, message: message, actions: actions.map { item in
            IslandState.Action(id: item.id, title: item.title, run: { [weak self] in
                self?.closePrompt()
                item.action()
            })
        }, expires: deadline?.addingTimeInterval(2) ?? Date().addingTimeInterval(30), deadline: deadline, countdown: countdown)
        expand { [weak self] in
            self?.state.prompt = value
            self?.update()
        }
    }

    func perform(_ id: String) { state.prompt?.actions.first { $0.id == id }?.run() }

    // MARK: 截屏（design §83.2）

    /// 截好了：展开 1.5 秒显示缩略图和「已截屏 12:34」
    func flashScreen(_ image: NSImage, at: Double) {
        let flash = IslandState.Flash(image: image, at: at, until: Date().addingTimeInterval(1.5))
        expand { [weak self] in
            self?.state.flash = flash
            self?.update()
        }
    }

    /// 要展开时（滑过、提醒、检测会议、截屏）：窗口先放大，收起的岛在大窗口里置中、在屏幕上的位置不变，下一轮才换成展开，
    /// 形状从原本的位置往外长（窗口跟着内容放大的话，SwiftUI 的动画起点是旧窗口的左上角，看起来先跳到左边再长；2026-12-12 用户：「应该从原本位置扩散」）
    func expand(_ change: @escaping @MainActor () -> Void) {
        guard prepareCanvas() else { return change() }
        DispatchQueue.main.async { MainActor.assumeIsolated { change() } }
    }

    /// 窗口放大到 canvas（看得到、没有减少动态效果、还没那么大时）；有放大回传 true
    private func prepareCanvas() -> Bool {
        guard let panel, panel.isVisible, !Self.reduceMotion,
              windowSize.width < Self.canvas.width || windowSize.height < Self.canvas.height else { return false }
        shrinkTask?.cancel()
        // 万一没有展开（滑过又马上出去）也要缩回来；先排好再放大：放大时 SwiftUI 可能马上回报大小（contentSizeChanged），
        // 它会取消这个、排自己的，不能被这里后写的盖掉
        shrinkTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            windowSize = contentSize
            place(animated: false)
        }
        windowSize = CGSize(width: max(windowSize.width, Self.canvas.width), height: max(windowSize.height, Self.canvas.height))
        place(animated: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        return true
    }

    /// 截不到（没有权限、要重新打开拾音）：当成提醒展开 10 秒
    func showScreenshotProblem() { update() }

    func closePrompt() {
        state.prompt = nil
        update()
    }

    // MARK: 出现、位置

    func update() {
        guard let model else { return }
        // 新的提醒要展开：先放大窗口，下一轮才换（同 expand）
        let key = IslandState.hintKey(model.recorder, screenshotProblem: model.screenshotProblem)
        if key != nil, key != state.hintKey, !state.hintExpanded, prepareCanvas() {
            DispatchQueue.main.async { MainActor.assumeIsolated { RecordingIsland.shared.update() } }
            return
        }
        state.tick(model.recorder, screenshotProblem: model.screenshotProblem)
        let show = Self.isEnabled && (model.recorder.isRecording || state.prompt != nil)
        if show {
            let panel = ensurePanel(model)
            place(animated: false)
            if !panel.isVisible { panel.orderFrontRegardless() }
        } else if let panel, panel.isVisible {
            panel.orderOut(nil)
            state.hover = false
        }
    }

    /// SwiftUI 的内容量好大小时调用：窗口跟着内容（收起时只有一小块，不挡下面的窗口，R81.6）
    func contentSizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != contentSize else { return }
        contentSize = size
        shrinkTask?.cancel()
        // 形状由 SwiftUI 动画：窗口先取新旧的联集（变大马上放大），等动画跑完再缩成新的大小，形状才不会被切到
        let union = CGSize(width: max(windowSize.width, size.width), height: max(windowSize.height, size.height))
        guard union != size, !Self.reduceMotion, panel?.isVisible == true else {
            windowSize = size
            return place(animated: false)
        }
        windowSize = union
        place(animated: false)
        shrinkTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.shrinkDelay))
            guard let self, !Task.isCancelled else { return }
            windowSize = contentSize
            place(animated: false)
        }
    }

    private func ensurePanel(_ model: AppModel) -> IslandPanel {
        if let panel { return panel }
        let panel = IslandPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.acceptsMouseMovedEvents = true
        // 一律拍不到（R81.7，不看「分享画面时藏起拾音的窗口」的设置）
        panel.sharingType = .none
        #if DEBUG
        // 验证：-debugIslandCapture YES 才拍得到；-debugIslandBehind YES 放在桌面层，不会出现在用户的画面上（design §57.3）
        if UserDefaults.standard.bool(forKey: "debugIslandCapture") { panel.sharingType = .readOnly }
        if UserDefaults.standard.bool(forKey: "debugIslandBehind") { panel.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)) + 1) }
        #endif
        let hosting = IslandHostingView(rootView: IslandRoot(state: state).environment(model))
        hosting.safeAreaRegions = []
        panel.contentView = hosting
        self.panel = panel
        return panel
    }

    func place(animated: Bool) {
        guard let panel, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let notch = IslandNotch(screen: screen)
        if state.notch != notch { state.notch = notch }
        let width = max(windowSize.width, 1), height = max(windowSize.height, 1)
        let midX = notch.midX ?? screen.frame.midX
        // 有浏海：上缘贴着屏幕的上缘；系统的动态岛：跟它播放中的大小同一个上缘（D254）；没有：菜单列下方 6 pt
        let top = notch.systemIsland ? screen.frame.maxY - notch.top
            : notch.hasNotch ? screen.frame.maxY : screen.frame.maxY - notch.menuBarHeight - 6
        let frame = NSRect(x: (midX - width / 2).rounded(), y: top - height, width: width, height: height)
        guard panel.frame != frame else { return }
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    #if DEBUG
    /// shiyinctl state 的 island（design §57.3）
    var debugInfo: [String: Any] {
        ["visible": panel?.isVisible ?? false, "mode": state.debugMode(model?.recorder),
         "frame": panel.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] } ?? [],
         "notch": state.notch.hasNotch, "systemIsland": state.notch.systemIsland, "windowNumber": panel?.windowNumber ?? 0,
         "prompt": state.prompt?.message ?? "", "hintKey": state.hintKey ?? ""]
    }
    #endif
}

/// 录音岛的状态：滑过去、检测会议的提醒、提醒展开到什么时候（design §57.2）
@MainActor
@Observable
final class IslandState {
    struct Action {
        var id: String
        var title: String
        var run: () -> Void
    }

    struct Prompt {
        /// 会议 app 的提醒；nil 是定时停止的倒数（R110.3）
        var prompt: MeetingDetector.Prompt?
        var message: String
        var actions: [Action]
        var expires: Date
        /// 倒数到什么时候、消息怎么写（R95）；nil 是一般的提醒
        var deadline: Date? = nil
        var countdown: ((Int) -> String)? = nil
    }

    struct Flash {
        var image: NSImage
        var at: Double
        var until: Date
    }

    var hover = false { didSet { if hover && !oldValue { hoverSince = Date() } } }

    /// 什么时候展开的（滑过、DEBUG 的 island hover on 都算）：触摸屏幕点一下时光标先移过来（展开），同一下点击不能又把它收起来

    @ObservationIgnored var hoverSince = Date.distantPast
    var prompt: Prompt?
    /// 刚截好的画面（design §83.2）
    var flash: Flash?
    /// 新的提醒出现后展开 10 秒（R81.2），之后收回成琥珀色的点
    private(set) var hintExpanded = false
    private(set) var hintKey: String?
    @ObservationIgnored private var expandedUntil = Date.distantPast
    var notch = IslandNotch.none

    /// 每 0.5 秒：提醒换了就展开 10 秒；检测会议的提醒 30 秒没按就收起来；截屏的缩略图 1.5 秒后收起来
    func tick(_ recorder: Recorder, screenshotProblem: ScreenShot.Failure? = nil) {
        let now = Date()
        if let prompt, prompt.expires < now { self.prompt = nil }
        if let flash, flash.until < now { self.flash = nil }
        let key = Self.hintKey(recorder, screenshotProblem: screenshotProblem)
        if key != hintKey {
            hintKey = key
            if key != nil { expandedUntil = now.addingTimeInterval(10) }
        }
        let expanded = key != nil && now < expandedUntil
        if expanded != hintExpanded { hintExpanded = expanded }
    }

    /// 目前的提醒是哪一个（顺序同录音画面的提示列）：没人说话 → 截不到图 → 蓝牙 → 收音 → 重新连接
    static func hintKey(_ recorder: Recorder, screenshotProblem: ScreenShot.Failure? = nil) -> String? {
        guard recorder.isRecording else { return nil }
        if recorder.idlePrompt { return "idle" }
        if let screenshotProblem { return "screenshot:\(screenshotProblem)" }
        if let mic = recorder.micHint { return "mic:\(mic.name)" }
        if let hint = recorder.levelHint { return "level:\(hint.rawValue)" }
        if let warning = recorder.deviceWarning { return "device:\(warning)" }
        return nil
    }

    #if DEBUG
    func debugMode(_ recorder: Recorder?) -> String {
        if prompt != nil { return "prompt" }
        guard recorder?.isRecording == true else { return "hidden" }
        if hover { return "hover" }
        if flash != nil { return "flash" }
        if hintExpanded { return "hint" }
        return "collapsed"
    }
    #endif
}

/// 浏海的位置和大小；没有浏海时是菜单列的高度
struct IslandNotch: Equatable {
    var width: CGFloat
    var height: CGFloat
    var midX: CGFloat?
    var menuBarHeight: CGFloat

    var hasNotch: Bool { midX != nil }
    /// 镜头是小小的挖孔、系统在它周围画动态岛（2026 年的触摸 MacBook Pro，D254）：width 是中间（系统闲着的胶囊在里面），height 是岛的高度
    var systemIsland = false
    /// 两翼各多宽（红点、时间）；systemIsland 时岛的上缘离屏幕多远
    var wing: CGFloat = 64
    var top: CGFloat = 0

    /// 「浏海」比这个窄的是挖孔加系统的动态岛。默认缩放时触摸 MacBook Pro 59 pt（14、16 吋像素密度一样）、浏海的 MacBook 约 180～200 pt；
    /// 换「显示器缩放」时两种都等比例变（挖孔最宽约 80 pt、浏海最窄约 150 pt），100 分得开。系统的动态岛没有 API 可以问（macOS 27.2），用宽度分
    static let systemIslandMaxCutout: CGFloat = 100
    /// 2026-12-12 在 Mac17,13（macOS 27.2、默认缩放）上量的：挖孔 59 pt；系统的岛闲着 58×31、离上缘 8.5 pt，播放中（正在播放、实时动态）138×36、离上缘 4.5 pt。
    /// 拾音的岛跟它播放中同高、同上缘，看起来是同一颗岛：中间 84 pt（闲着的胶囊包在里面）。换缩放时这些都照挖孔的宽度等比例变（实体大小不变）
    static let referenceCutout: CGFloat = 59
    static let systemPlayingWidth: CGFloat = 138
    static let systemIslandMiddle: CGFloat = 84
    static let systemIslandHeight: CGFloat = 36
    static let systemIslandTop: CGFloat = 4.5
    /// 系统的岛播放中盖在中间时，两端要露出来的宽度：时间（约 35 pt）加边距。不跟缩放变（字的大小不变）。
    /// 默认缩放时全长 138＋2×47＝232 pt（196 pt 时时间被盖掉一半；266 pt 用户说「有点长」）
    static let systemIslandClearance: CGFloat = 47

    static let none = IslandNotch(width: 0, height: 26, midX: nil, menuBarHeight: 24)

    init(width: CGFloat, height: CGFloat, midX: CGFloat?, menuBarHeight: CGFloat) {
        self.width = width
        self.height = height
        self.midX = midX
        self.menuBarHeight = menuBarHeight
    }

    init(screen: NSScreen) {
        let menuBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        var noNotch = false
        var cutout: (width: CGFloat, midX: CGFloat)?
        var notchHeight = screen.safeAreaInsets.top
        #if DEBUG
        noNotch = UserDefaults.standard.bool(forKey: "debugIslandNoNotch")
        // -debugSystemIsland YES：当成有系统动态岛的屏幕（在没有那种屏幕的 Mac 上验 R81.11）
        if UserDefaults.standard.bool(forKey: "debugSystemIsland") { cutout = (Self.referenceCutout, screen.frame.midX) }
        // -debugCutoutWidth <pt> [-debugCutoutHeight <pt>]：当成这么宽（、高）的浏海或挖孔，在这台验别种屏幕、别的缩放（D254）
        let debugWidth = UserDefaults.standard.double(forKey: "debugCutoutWidth")
        if debugWidth > 0 {
            cutout = (CGFloat(debugWidth), screen.frame.midX)
            let debugHeight = UserDefaults.standard.double(forKey: "debugCutoutHeight")
            if debugHeight > 0 { notchHeight = CGFloat(debugHeight) }
        }
        #endif
        // 浏海＝屏幕的宽度扣掉左右两块菜单列
        if cutout == nil, !noNotch, screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let width = screen.frame.width - left.width - right.width
            cutout = (width, screen.frame.minX + left.width + width / 2)
        }
        if let cutout, cutout.width < Self.systemIslandMaxCutout {
            // 系统的动态岛（R81.11、D254）：把系统闲着的胶囊包在中间，跟它播放中同高；尺寸照挖孔的宽度等比例（显示器缩放）
            let scale = cutout.width / Self.referenceCutout
            let middle = Self.systemIslandMiddle * scale
            self.init(width: middle, height: (Self.systemIslandHeight * scale).rounded(), midX: cutout.midX, menuBarHeight: menuBar)
            systemIsland = true
            top = Self.systemIslandTop * scale
            wing = ((Self.systemPlayingWidth * scale + 2 * Self.systemIslandClearance - middle) / 2).rounded()
        } else if let cutout {
            self.init(width: cutout.width, height: notchHeight, midX: cutout.midX, menuBarHeight: menuBar)
        } else {
            self.init(width: 0, height: 26, midX: nil, menuBarHeight: menuBar)
        }
    }
}

/// 不会变成 key、可以放在菜单列上的窗口
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 拾音不在前面时，第一下就按得到岛上的按钮
final class IslandHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
