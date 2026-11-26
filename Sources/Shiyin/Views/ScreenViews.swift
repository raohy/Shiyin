import AppKit
import QuickLook
import SwiftUI

// MARK: - 会议中的画面（design §83.4、R109.4）

/// 缩略图：背景读档、缩小（长会议的逐字稿一次几十张，不在主线程解 2560 px 的 JPEG），读过的记在内存
struct ScreenThumbnail: View {
    let url: URL
    let width: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(Color.primary.opacity(0.06)).aspectRatio(16 / 10, contentMode: .fit)
            }
        }
        .frame(width: width)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .task(id: url) { image = await ScreenThumbnailCache.shared.image(for: url) }
    }
}

@MainActor
final class ScreenThumbnailCache {
    static let shared = ScreenThumbnailCache()
    private let cache = NSCache<NSURL, NSImage>()

    func image(for url: URL) async -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let box = await Task.detached(priority: .userInitiated) { () -> ImageBox? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 720]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(ImageBox.init)
        }.value
        guard let box else { return nil }
        let image = NSImage(cgImage: box.image, size: .zero)
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

/// 逐字稿里的一列（选了「夹在逐字稿里一列」）：时间、缩略图、识别出的字。
/// 三条路：缩略图点一下放大；滑过或选到时右边「⋯」、右键同一份菜单；选到时 Return 放大、Delete 删除、⌘C 复制图片
struct ScreenRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var scale
    let screen: MeetingDocument
    var highlighted = false
    /// 录音中的实时逐字稿：小一点，没有菜单（录完再整理）
    var compact = false
    @FocusState private var focused: Bool

    var body: some View {
        let at = screen.at ?? 0
        let reading = screen.id.map { model.readingScreens.contains($0) } ?? false
        let firstLine = screen.screenText.split(separator: "\n").first.map(String.init)
        HStack(alignment: .top, spacing: compact ? 12 : 14) {
            Group {
                if compact {
                    Text(TimeFormat.string(at)).contentFont(.callout, monospacedDigit: true).foregroundStyle(Color.celadon)
                } else {
                    TimeButton(time: TimeFormat.string(at), seek: at)
                }
            }
            .frame(width: (compact ? 52 : 58) * scale, alignment: .trailing)
            .padding(.top, 2)
            Button { if !compact { model.previewScreen(screen) } } label: {
                ScreenThumbnail(url: screen.fileURL, width: (compact ? 168 : 220) * scale)
            }
            .buttonStyle(.plain)
            .help(compact ? "" : String(localized: "放大"))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if compact {
                    // 截屏、粘贴、拖进来的都是「画面」（不一定是截的）
                    Label("画面", systemImage: "photo").contentFont(.callout, weight: .medium)
                }
                Group {
                    if reading {
                        Text("正在读取画面上的字…")
                    } else if let firstLine {
                        Text(firstLine)
                    } else {
                        Text("画面上没有识别出文字")
                    }
                }
                .foregroundStyle(.secondary)
                .lineLimit(compact ? 1 : 2)
                if !compact {
                    Text("画面 \(TimeFormat.string(at))").contentFont(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, compact ? 2 : 6)
        // 实时逐字稿的行没有左右内距，时间要对齐；会后的逐字稿跟段落一样留 10
        .padding(.horizontal, compact ? 0 : 10)
        .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .modifier(ScreenRowActions(screen: screen, enabled: !compact, focused: $focused))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("画面 \(TimeFormat.string(at))"))
        .accessibilityValue(Text(firstLine ?? ""))
    }

    private var background: Color {
        if focused { return Color.primary.opacity(0.09) }
        if highlighted { return Color.signal.opacity(0.18) }
        return .clear
    }
}

/// 逐字稿里那一列的动作：选中（点一下）、键盘、右键和「⋯」
private struct ScreenRowActions: ViewModifier {
    @Environment(AppModel.self) private var model
    let screen: MeetingDocument
    let enabled: Bool
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .focusable()
                .focused(focused)
                .focusEffectDisabled()
                .onTapGesture(count: 2) { model.previewScreen(screen) }
                .onTapGesture { focused.wrappedValue = true }
                .floatingRowMenu(selected: focused.wrappedValue) { model.screenMenu(screen) }
                .onKeyPress(.return) {
                    model.previewScreen(screen)
                    return .handled
                }
                .onDeleteCommand { model.confirmDeleteScreen = screen.id }
                .onCopyCommand {
                    guard let image = NSImage(contentsOf: screen.fileURL) else { return [] }
                    return [NSItemProvider(object: image)]
                }
                .accessibilityAction(named: Text("放大")) { model.previewScreen(screen) }
                .accessibilityAction(named: Text("删除")) { model.confirmDeleteScreen = screen.id }
        } else {
            content
        }
    }
}

/// 逐字稿和画面依时间排在一起：画面放在第一个「开始时间不早于它」的段落前面，比最后一段晚的放在最后
enum ScreenPlacement {
    /// 回传每一段前面要放哪些画面，和放在最后的
    static func place(_ screens: [MeetingDocument], starts: [Double]) -> (before: [Int: [MeetingDocument]], trailing: [MeetingDocument]) {
        var before: [Int: [MeetingDocument]] = [:]
        var trailing: [MeetingDocument] = []
        for screen in screens {
            let at = screen.at ?? 0
            if let index = starts.firstIndex(where: { $0 >= at }) { before[index, default: []].append(screen) }
            else { trailing.append(screen) }
        }
        return (before, trailing)
    }
}

// MARK: - 改时间（design §83.4，共用的弹窗 §80）

struct MovingScreen: Identifiable { let id: Int64 }

struct MoveScreenSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: Int64
    @State private var text = ""
    @State private var original = ""

    var body: some View {
        let seconds = TimeFormat.seconds(text.trimmingCharacters(in: .whitespaces))
        let duration = Double(model.detail?.meeting.durationSeconds ?? 0)
        let tooLate = seconds.map { duration > 0 && $0 > duration } ?? false
        let canSave = seconds != nil && !tooLate && text != original
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: String(localized: "改这张画面的时间"), subtitle: hint(seconds: seconds, tooLate: tooLate, duration: duration))
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "录音时间"))
                SheetTextField(placeholder: "12:34", text: $text, focusOnAppear: true) { if canSave { save(seconds!) } }
            }
            HStack(spacing: 10) {
                if model.player.isLoaded {
                    Button("用目前播放的位置") { text = TimeFormat.string(model.player.currentTime) }
                        .buttonStyle(SheetPillButtonStyle(.secondary))
                }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("保存") { if let seconds { save(seconds) } }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .sheetChrome()
        .onAppear {
            original = TimeFormat.string(model.detail?.screens.first { $0.id == id }?.at ?? 0)
            text = original
        }
    }

    /// 说明行：写会影响什么；时间打错、超过会议长度时改成说为什么不能存
    private func hint(seconds: Double?, tooLate: Bool, duration: Double) -> String {
        if seconds == nil && !text.trimmingCharacters(in: .whitespaces).isEmpty {
            return String(localized: "请输入像 12:34 或 1:02:03 的时间。")
        }
        if tooLate { return String(localized: "超过会议的长度（\(TimeFormat.string(duration))）。") }
        return String(localized: "画面会移到这个时间，整理会议记录时照新的时间对上逐字稿。")
    }

    private func save(_ seconds: Double) {
        model.moveScreen(id, to: seconds)
        dismiss()
    }
}

/// 主窗口上的改时间弹窗、放大（Quick Look，← → 看同一场的其他张）（design §83.4）
struct ScreenSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { model.movingScreen.map(MovingScreen.init) }, set: { model.movingScreen = $0?.id })) {
                MoveScreenSheet(id: $0.id)
            }
            .quickLookPreview(Binding(get: { model.screenPreview }, set: { model.screenPreview = $0 }), in: model.screenPreviewItems)
    }
}
