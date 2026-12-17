import AppKit
import SwiftUI

/// 心智图（design §42.4、R67）：用 MindMap.layout 的座标画；连接画在 Canvas，节点是一般的文字。
/// 导出（exporting）时白底、浅色的调色盘、时间是一般的字；画面上跟着深色模式，时间点了播放
struct MindMapView: View {
    @Environment(\.snapshotMode) private var snapshotMode
    @Environment(\.textScale) private var textScale
    @Environment(\.colorScheme) private var colorScheme
    let layout: MindMap.Layout
    let language: MeetingLanguage
    /// 画面上可以用的宽度（外面那层量的；放在上下卷的页面里，不能自己用 GeometryReader 量高度）
    var availableWidth: Double = 0
    var exporting = false
    /// 点时间点（画面上、有录音时才有）
    var onSeek: ((Double) -> Void)? = nil
    /// 用户选的倍数（design §65、R91）；nil 是默认（符合宽度）。没给就没有缩放的按钮
    var zoom: Binding<Double?>? = nil
    /// 两指开合开始时的倍数
    @State private var pinchBase: Double?

    static let zoomRange = 0.25...3.0
    #if DEBUG
    /// shiyinctl mindmapzoom：官网截屏时把心智图缩小到整张放得下（等于用户按了缩放）
    nonisolated(unsafe) static var debugZoom: Double?
    #endif

    var body: some View {
        if exporting || snapshotMode {
            canvas
        } else {
            // 默认：比画面宽时缩小到放得下（最小 0.6 倍）；用户缩放过就用他选的。再乘上文字大小（⌘＋／⌘－）；
            // 比画面宽时左右卷，上下跟着整页卷
            let fit = max(0.6, min(1, (availableWidth - 16) / layout.width))
            #if DEBUG
            let scale = zoom?.wrappedValue ?? Self.debugZoom ?? fit
            #else
            let scale = zoom?.wrappedValue ?? fit
            #endif
            let total = scale * textScale
            VStack(alignment: .trailing, spacing: 4) {
                if let zoom {
                    MindMapZoomControl(zoom: zoom, current: scale)
                        .padding(.horizontal, 24)
                }
                ScrollView(.horizontal) {
                    canvas
                        .scaleEffect(total, anchor: .topLeading)
                        .frame(width: layout.width * total, height: layout.height * total, alignment: .topLeading)
                }
                .frame(height: layout.height * total)
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { value in
                        guard let zoom else { return }
                        let base = pinchBase ?? scale
                        pinchBase = base
                        zoom.wrappedValue = min(max(base * value.magnification, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
                    }
                    .onEnded { _ in pinchBase = nil })
            }
        }
    }

    private var dark: Bool { !exporting && colorScheme == .dark }

    private var canvas: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for e in layout.edges {
                    var path = Path()
                    let mid = (e.x0 + e.x1) / 2
                    path.move(to: CGPoint(x: e.x0, y: e.y0))
                    path.addCurve(to: CGPoint(x: e.x1, y: e.y1), control1: CGPoint(x: mid, y: e.y0), control2: CGPoint(x: mid, y: e.y1))
                    context.stroke(path, with: .color(Color(hex: MindMap.color(e.branch, dark: dark))), lineWidth: e.from == 0 ? 2 : 1.5)
                }
            }
            .frame(width: layout.width, height: layout.height)
            ForEach(layout.boxes, id: \.id) { box in
                MindMapNode(box: box, language: language, dark: dark, exporting: exporting, onSeek: onSeek)
                    .frame(width: box.w, height: box.h)
                    .offset(x: box.x, y: box.y)
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .topLeading)
        .background(exporting ? Color.white : Color.clear)
        .environment(\.colorScheme, exporting ? .light : colorScheme)
    }
}

/// 心智图的缩放（design §65、R91）：缩小、目前的百分比（按了回到符合宽度）、放大，一次 25%
private struct MindMapZoomControl: View {
    @Binding var zoom: Double?
    let current: Double

    var body: some View {
        HStack(spacing: 4) {
            Button { set(current - 0.25) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("缩小")
                .accessibilityLabel(Text("缩小"))
                .disabled(current <= MindMapView.zoomRange.lowerBound + 0.001)
            Button { zoom = nil } label: {
                Text(verbatim: "\(Int((current * 100).rounded()))%").monospacedDigit().frame(minWidth: 40)
            }
            .help("回到符合宽度")
            .accessibilityLabel(Text("符合宽度"))
            Button { set(current + 0.25) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("放大")
                .accessibilityLabel(Text("放大"))
                .disabled(current >= MindMapView.zoomRange.upperBound - 0.001)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .font(.callout)
    }

    /// 对齐到 25% 的格子（默认的倍数不是整数格时，第一下就对齐）
    private func set(_ value: Double) {
        zoom = min(max((value * 4).rounded() / 4, MindMapView.zoomRange.lowerBound), MindMapView.zoomRange.upperBound)
    }
}

private struct MindMapNode: View {
    let box: MindMap.Box
    let language: MeetingLanguage
    let dark: Bool
    let exporting: Bool
    let onSeek: ((Double) -> Void)?

    var body: some View {
        let s = box.style
        let color = Color(hex: MindMap.color(box.branch, dark: dark))
        HStack(alignment: .top, spacing: 0) {
            if box.side < 0 { text; time } else { time; text }
        }
        .padding(.horizontal, s.padH)
        .padding(.vertical, s.padV)
        .frame(width: box.w, height: box.h, alignment: box.side == 0 ? .center : box.side > 0 ? .topLeading : .topTrailing)
        .background {
            switch box.level {
            case 0: RoundedRectangle(cornerRadius: 12).fill(Color(hex: MindMap.rootColor))
            case 1:
                RoundedRectangle(cornerRadius: 8).fill(exporting ? Color.white : Color(nsColor: .textBackgroundColor))
                RoundedRectangle(cornerRadius: 8).strokeBorder(color, lineWidth: 1.5)
            default: EmptyView()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if let seconds = seconds { onSeek?(seconds) } }
    }

    private var seconds: Double? { box.time.isEmpty ? nil : TimeFormat.seconds(box.time) }

    @ViewBuilder private var time: some View {
        if !box.time.isEmpty {
            // 估的宽度比真的字窄一点时宁可超出到间距里，不要变成「00:…」
            let label = Text(box.time).font(.system(size: MindMap.timeSize).monospacedDigit()).lineLimit(1).fixedSize()
            Group {
                if let onSeek, let seconds {
                    Button { onSeek(seconds) } label: { label.foregroundStyle(Color.secondary) }   // 时间点平常灰色（R160.6，同 TimeButton；心智图没有正在播放的状态）
                        .buttonStyle(.plain)
                        .help("从这里播放")
                } else {
                    label.foregroundStyle(exporting ? Color(hex: MindMap.secondaryColor) : Color.secondary)
                }
            }
            .frame(width: box.timeWidth - MindMap.timeGap, height: box.style.lineHeight, alignment: box.side < 0 ? .trailing : .leading)
            .padding(box.side < 0 ? .leading : .trailing, MindMap.timeGap)
        }
    }

    private var text: some View {
        let s = box.style
        let alignment: HorizontalAlignment = box.side == 0 ? .center : box.side > 0 ? .leading : .trailing
        return VStack(alignment: alignment, spacing: 0) {
            ForEach(Array(box.lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(font)
                    .foregroundStyle(foreground)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: s.lineHeight)
            }
        }
        .typesettingLanguage(Locale.Language(identifier: language.contentTypesetting))
    }

    private var font: Font {
        let s = box.style
        return box.level == 2 ? .system(size: s.size) : .custom(language.contentTitleFont, size: s.size).weight(.semibold)
    }

    private var foreground: Color {
        if box.level == 0 { return .white }
        return exporting ? Color(hex: MindMap.textColor) : .primary
    }
}

extension Color {
    /// "#RRGGBB"
    init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

/// 导出、复制心智图（design §42.4）：跟画面同一个 MindMapView，导出模式
@MainActor
enum MindMapExport {
    static func layout(_ b: ExportBundle) -> MindMap.Layout? {
        guard let notes = b.notes, !notes.isEmpty else { return nil }
        let language = b.meeting.meetingLanguage
        return MindMap.layout(MindMap.tree(notes: notes, title: b.meeting.displayTitle,
                                           labels: .init(language, script: { AppSettings.script($0, for: language) })))
    }

    private static func renderer(_ layout: MindMap.Layout, language: MeetingLanguage) -> ImageRenderer<some View> {
        let renderer = ImageRenderer(content: MindMapView(layout: layout, language: language, exporting: true))
        renderer.scale = 2
        return renderer
    }

    static func png(_ layout: MindMap.Layout, language: MeetingLanguage) -> Data? {
        guard let image = renderer(layout, language: language).cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static func pdf(_ layout: MindMap.Layout, language: MeetingLanguage, to url: URL) throws {
        var failed = true
        renderer(layout, language: language).render { size, render in
            var box = CGRect(origin: .zero, size: size)
            guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
            context.beginPDFPage(nil)
            render(context)
            context.endPDFPage()
            context.closePDF()
            failed = false
        }
        if failed { throw ExportError.failed(String(localized: "没办法创建 PDF")) }
    }
}
