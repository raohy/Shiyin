import AppKit
import ScreenCaptureKit

/// 录音中截屏（design §83.2、R109.1、D187）：光标所在的整个屏幕，拾音自己的窗口（主窗口、录音岛、浮动窗口）不会被截进去
enum ScreenShot {
    enum Failure: Error {
        /// 没有「录制屏幕」的权限（问过、被拒绝）
        case denied
        /// 权限是允许的，ScreenCaptureKit 却拿不到画面：刚允许时要重新打开拾音
        case needsRelaunch
    }

    /// 有没有权限；没有时第一次会跳出系统的询问（之后再调用不会再问）
    static func ensureAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    static func capture() async throws -> CGImage {
        #if DEBUG
        // 验证：-debugFakeScreenshot <png> 不调用 ScreenCaptureKit（DEBUG 版是 ad-hoc 签名，不要让它跳权限询问，design §83.8）
        if let path = UserDefaults.standard.string(forKey: "debugFakeScreenshot"), !path.isEmpty {
            guard let image = ScreenImages.load(URL(fileURLWithPath: path)) else { throw Failure.needsRelaunch }
            return image
        }
        #endif
        guard ensureAccess() else { throw Failure.denied }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            log.error("screenshot: shareable content failed: \(error.localizedDescription)")
            throw Failure.needsRelaunch
        }
        // 光标所在的屏幕（NSScreen 和 SCDisplay 用 CGDirectDisplayID 对起来）
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw Failure.needsRelaunch
        }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = screen?.backingScaleFactor ?? 2
        configuration.width = Int(CGFloat(display.width) * scale)
        configuration.height = Int(CGFloat(display.height) * scale)
        configuration.showsCursor = false
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch {
            log.error("screenshot: capture failed: \(error.localizedDescription)")
            throw Failure.needsRelaunch
        }
    }
}

/// 画面的图片：读档（照 EXIF 转正）、剪贴板、缩小存成 JPEG（design §83.1）
enum ScreenImages {
    /// 存档的长边上限、送给整理工具的长边上限（design §83.5）
    static let storedMaxPixels = 2560
    static let quality = 0.85

    /// 读图片档，照 EXIF 的方向转正（文字识别、缩略图都用转正后的）
    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 剪贴板、拖进来的图片：图片档的网址优先（保留原本的分辨率），再来是图片本身（截屏到剪贴板是 png／tiff）
    static func read(_ pasteboard: NSPasteboard) -> [CGImage] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true,
                                                    .urlReadingContentsConformToTypes: ["public.image"]]) as? [URL] ?? []
        let fromFiles = urls.compactMap(load)
        if !fromFiles.isEmpty { return fromFiles }
        let images = pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage] ?? []
        return images.compactMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) }
    }

    static func hasImage(_ pasteboard: NSPasteboard) -> Bool { !read(pasteboard).isEmpty }

    /// 长边缩到 maxPixels 以内的 JPEG
    static func jpeg(_ image: CGImage, maxPixels: Int = storedMaxPixels, quality: Double = quality) -> Data? {
        let scaled = opaque(resized(image, maxPixels: maxPixels))
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// 有透明的图片（粘贴的 png）先铺白底：JPEG 没有透明，不铺的话透明的地方会变黑
    private static func opaque(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: break
        }
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(.white)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage() ?? image
    }

    static func resized(_ image: CGImage, maxPixels: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxPixels else { return image }
        let ratio = Double(maxPixels) / Double(longest)
        let width = max(1, Int((Double(image.width) * ratio).rounded()))
        let height = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
