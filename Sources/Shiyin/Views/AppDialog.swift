import AppKit
import SwiftUI

/// 拾音样式的提示、确认（design §135.1、R160.1）：`ConfirmSheet` 放进 AppKit 的弹窗，接在窗口目前最上层的弹窗上。
/// SwiftUI 的 `.sheet` 同一层同时只能有一个：导出、分享、编辑会议开着时出错，要叠在它们上面才看得到
@MainActor
enum AppDialog {
    /// 开着的（依 `ConfirmRequest.id`）：同一件事再来一次时先关掉旧的
    private static var open: [String: NSWindow] = [:]
    /// 要开在主窗口、但主窗口看不到（缩在 Dock、关着、刚打开还没出现）的：主窗口出现时再打开（同原本挂在主窗口的警告框）
    private static var pending: [String: ConfirmRequest] = [:]
    private static var retry: Timer?

    /// 主窗口（有侧栏的那个）
    static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible }
    }

    /// 在主窗口最上层的弹窗上打开；主窗口看不到时等它出现（错误、麦克风权限、录音的提醒、有新版）。
    /// 不能丢掉：model 的值还在，onChange 不会再来一次（例如 permissionDenied 只有弹窗的按钮会清掉）
    static func presentOnMain(_ request: ConfirmRequest) {
        guard mainWindow != nil else {
            pending[request.id] = request
            watchMainWindow()
            return
        }
        pending[request.id] = nil
        present(request, in: mainWindow)
    }

    /// 有在等的时候每 0.5 秒看一次：在背景打开、从 Dock 还原的主窗口不一定变成 key，窗口的通知等不到（2026-12-12 实测）
    private static func watchMainWindow() {
        guard retry == nil else { return }
        retry = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard pending.isEmpty || mainWindow != nil else { return }
                timer.invalidate()
                retry = nil
                let waiting = pending.values.sorted { $0.id < $1.id }
                pending = [:]
                waiting.forEach(presentOnMain)
            }
        }
    }

    /// 在 window（没给就是按钮所在的窗口）最上层的弹窗上打开
    static func present(_ request: ConfirmRequest, in window: NSWindow? = NSApp.keyWindow) {
        guard var top = window ?? mainWindow else { return }
        dismiss(request.id)
        while let sheet = top.attachedSheet { top = sheet }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let id = request.id
        let view = NSHostingView(rootView: ConfirmSheet(request: request) { [weak sheet] in
            guard let sheet else { return }
            if open[id] === sheet { open[id] = nil }
            sheet.sheetParent?.endSheet(sheet)
        })
        // 大小只算一次：NSHostingController 的 preferredContentSize 会跟窗口的大小互相触发，AppKit 判定成更新循环丢例外（当掉）
        sheet.contentView = view
        sheet.setContentSize(view.fittingSize)
        sheet.identifier = NSUserInterfaceItemIdentifier("dialog-\(id)")
        open[id] = sheet
        top.beginSheet(sheet)
    }

    /// 程序自己关（那件事已经不成立了）
    static func dismiss(_ id: String) {
        pending[id] = nil
        guard let sheet = open.removeValue(forKey: id) else { return }
        sheet.sheetParent?.endSheet(sheet)
    }

    /// 开着的有哪些（DEBUG 的 state 用）
    static var openIds: [String] { open.keys.sorted() }
    static var pendingIds: [String] { pending.keys.sorted() }
}
