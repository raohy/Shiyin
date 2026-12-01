import AppKit
import SwiftUI

/// 在 Dock 显示拾音（design §113、R141、D229）：设置关掉时，没有开着的一般窗口就不在 Dock 显示（`.accessory`），只留菜单列的图标；
/// 打开主窗口、设置这些一般窗口时换回 `.regular`，⌘Tab 切得回来、屏幕上方有拾音的菜单，关掉后又藏起来。
/// 浮动的小窗口（菜单列的小窗口、录音岛、字幕、检测会议的提醒、自己画的菜单）都是 NSPanel，不算
@MainActor
enum DockIcon {
    private static var observers: [NSObjectProtocol] = []
    private static var setting: Bool?

    static func install() {
        guard observers.isEmpty else { return }
        // 先记下现在的值：不然启动后任何设置一改就提前算（主窗口还没出现，会先藏起来）
        setting = AppSettings.showDockIcon
        let center = NotificationCenter.default
        // 窗口出现、关掉、缩到 Dock、整个 app 藏起来都重算；关掉的通知来时窗口还看得到，等这一轮跑完再看
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { update() } }
            })
        }
        // 设置页改了开关：马上套用。任何设置改了都会通知，只比对这一个值
        observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if setting != AppSettings.showDockIcon { update() } }
        })
        // 启动时主窗口可能还没出现：马上算的话会先藏起来再出现，等一下再算
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { update() } }
    }

    static func update() {
        apply(AppSettings.showDockIcon || hasOpenWindow ? .regular : .accessory)
    }

    /// 一般窗口的内容出现了（`dockIconWindow()`）：窗口马上就会出现，直接换回 `.regular`。从背景打开窗口（被别的 app 的窗口盖着）时
    /// 上面那些通知一个都不会来
    static func windowAppeared() {
        apply(.regular)
    }

    private static func apply(_ policy: NSApplication.ActivationPolicy) {
        setting = AppSettings.showDockIcon
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        log.info("dock icon: \(policy == .regular ? "shown" : "hidden", privacy: .public)")
    }

    /// 开着的一般窗口：有标题列、不是 NSPanel，看得到或缩在 Dock 里（藏掉 Dock 就叫不回来了）。整个 app 被藏起来（⌘H）时也算
    static var hasOpenWindow: Bool {
        NSApp.isHidden || NSApp.windows.contains {
            !($0 is NSPanel) && $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized)
        }
    }
}

extension View {
    /// 一般窗口的内容（design §113）：出现时把拾音放回 Dock，消失（窗口关掉）后重算
    func dockIconWindow() -> some View {
        onAppear { DockIcon.windowAppeared() }
            .onDisappear { DispatchQueue.main.async { MainActor.assumeIsolated { DockIcon.update() } } }
    }
}
