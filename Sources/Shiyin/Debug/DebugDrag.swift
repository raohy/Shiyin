#if DEBUG
import AppKit

/// DEBUG：`dragurl <网址>`、`dragfile <路径>`：假的拖放交给主窗口收拖放的那个 view（design §131.8）。
/// 剪贴板照浏览器拖链接时放的格式（public.url、public.url-name、文字），走 SwiftUI 的 dropDestination 到 handleDrop；
/// 真的拖动要真的鼠标（会动到用户的光标），这里只缺系统的拖动过程，收的那一段跟真的一样
@MainActor
enum DebugDrag {
    /// 回传每一步的结果（给 shiyinctl 的输出档）
    static func drop(_ items: [NSPasteboardItem], into window: NSWindow) -> [String: Any] {
        guard let content = window.contentView else { return ["error": "no content view"] }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("shiyin-debug-drag-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        // 主窗口正中间（窗口座标）
        let point = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        guard let target = destination(in: content, at: content.convert(point, to: nil), window: window) else {
            return ["error": "no view registered for drags", "types": pasteboard.types?.map(\.rawValue) ?? []]
        }
        let info = DebugDraggingInfo(pasteboard: pasteboard, location: content.convert(point, to: nil), window: window)
        let destination = target as NSDraggingDestination
        let entered = destination.draggingEntered?(info) ?? []
        let updated = destination.draggingUpdated?(info) ?? []
        let prepared = destination.prepareForDragOperation?(info) ?? false
        let performed = destination.performDragOperation?(info) ?? false
        destination.concludeDragOperation?(info)
        destination.draggingEnded?(info)
        let types = pasteboard.types?.map(\.rawValue) ?? []
        pasteboard.releaseGlobally()
        return ["view": String(describing: type(of: target)), "types": types,
                "entered": entered.rawValue, "updated": updated.rawValue, "prepared": prepared, "performed": performed]
    }

    /// 浏览器拖一个链接（Safari、Chrome 都有这三种）
    static func urlItem(_ url: String, title: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url, forType: .URL)
        item.setString(title, forType: NSPasteboard.PasteboardType("public.url-name"))
        item.setString(url, forType: .string)
        return item
    }

    /// Finder 拖一个文件
    static func fileItem(_ path: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
        return item
    }

    /// 那个点上、有登记收拖放的最深的 view（SwiftUI 的 dropDestination 登记在 hosting view 或它里面的 view）
    private static func destination(in root: NSView, at windowPoint: NSPoint, window: NSWindow) -> NSView? {
        var found: NSView?
        func visit(_ view: NSView) {
            guard !view.isHidden, view.convert(view.bounds, to: nil).contains(windowPoint) else { return }
            if !view.registeredDraggedTypes.isEmpty { found = view }
            view.subviews.forEach(visit)
        }
        visit(root)
        return found
    }
}

/// 假的拖放信息：只有收的那一端用得到的部分
@MainActor
private final class DebugDraggingInfo: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingLocation: NSPoint
    weak var draggingDestinationWindow: NSWindow?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow) {
        draggingPasteboard = pasteboard
        draggingLocation = location
        draggingDestinationWindow = window
    }

    var draggingSourceOperationMask: NSDragOperation { [.copy, .link, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 4242 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop: ObjCBool = false
        for (index, item) in (draggingPasteboard.pasteboardItems ?? []).enumerated() {
            block(NSDraggingItem(pasteboardWriter: item), index, &stop)
            if stop.boolValue { break }
        }
    }
}
#endif
