import AppKit
import SwiftUI

extension EnvironmentValues {
    /// DEBUG 截屏（ImageRenderer）时为 true：不包 ScrollView，内容才画得出来（design §13）
    @Entry var snapshotMode = false
    /// 正在看的会议的语言：决定会议内容的字形和标题字体（design §18.6）
    @Entry var meetingLanguage: MeetingLanguage = .zh
    /// 会议内容的文字大小倍率（design §38.5、R59）：`contentFont`、`contentTitleFont` 和内容的栏宽乘上它
    @Entry var textScale: CGFloat = 1
}

/// DEBUG 截屏（ImageRenderer）画不出 AppKit 的 view（画成黄底的禁止符号）：拖动把手、右键、菜单的位置这些看不见的 view 截屏时不放
struct NotInSnapshot<Content: View>: View {
    @Environment(\.snapshotMode) private var snapshotMode
    @ViewBuilder var content: Content

    var body: some View {
        if !snapshotMode { content }
    }
}

/// 会议内容的文字大小（design §38.5、R59、D131）：设置存 −1～5，0 是 100%
enum TextSize {
    static let levels = -1...5
    static let scales: [CGFloat] = [0.85, 1, 1.15, 1.3, 1.5, 1.75, 2]

    static var level: Int { min(max(UserDefaults.standard.integer(forKey: AppSettings.textSizeKey), levels.lowerBound), levels.upperBound) }

    static func scale(_ level: Int) -> CGFloat {
        scales[min(max(level, levels.lowerBound), levels.upperBound) - levels.lowerBound]
    }

    static func label(_ level: Int) -> String {
        level == 0 ? String(localized: "100%（标准）") : "\(Int((scale(level) * 100).rounded()))%"
    }

    /// 放大（+1）、缩小（−1）、实际大小（nil）；到头就不动
    static func change(_ step: Int?) {
        let next = step.map { min(max(level + $0, levels.lowerBound), levels.upperBound) } ?? 0
        UserDefaults.standard.set(next, forKey: AppSettings.textSizeKey)
    }
}

/// 视觉 token（design §9.3）
extension Color {
    /// 记录的卡片（design §101.1）：底和框
    static let cardFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.05) : NSColor.white
    })
    static let cardStroke = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.07)
    })
    /// 青瓷绿：主要动作、目前播放的段落
    static let celadon = Color(nsColor: .dynamic(light: 0x2D6A5D, dark: 0x6DB2A1))
    /// VU 琥珀：低信心、待确认、进行中
    static let signal = Color(nsColor: .dynamic(light: 0xB97F06, dark: 0xE2AD3B))
}

extension View {
    /// 填色的主要按钮：一律青瓷绿，不看外面的 tint（design §102.5）。会议页整个是 `.tint(.primary)`，直接用
    /// `.borderedProminent` 的话窗口在最前面时是黑底、字看不见（GitHub #39）；要别的颜色（停止录音的红）不要用这个
    func primaryActionStyle() -> some View { buttonStyle(.borderedProminent).tint(.celadon) }
}

extension Color {
    /// 说话者的颜色（8 色循环，深浅色模式都看得清楚），也是头像的「釉色」（design §58.1）：
    /// 天青、茄皮紫、茶叶末、钧紫、霁红、松石、酱釉、青瓷。
    /// 青瓷绿是时间点按钮的颜色、琥珀色代表低信心，所以这两种排在最后，人少的会议不会用到
    static func speaker(_ idx: Int) -> Color {
        let palette: [(UInt32, UInt32)] = [
            (0x3F5BA9, 0x8FA8EE), (0x8E3B6B, 0xE08BBE), (0x4F7A28, 0x9BCB6E), (0x7A4FB5, 0xBFA0EE),
            (0xA23B3B, 0xEE8E8E), (0x2F7486, 0x7CC4D6), (0x9A5B13, 0xE2A65E), (0x2D6A5D, 0x6DB2A1),
        ]
        let pair = palette[(max(idx, 1) - 1) % palette.count]
        return Color(nsColor: .dynamic(light: pair.0, dark: pair.1))
    }
}

extension NSColor {
    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

extension Font {
    /// 界面通用标题使用简体宋体（design §45.4）。
    static func songti(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .custom("Songti SC", size: size).weight(weight)
    }
}

/// 会议内容的文字（逐字稿、会议记录的条目、笔记）：字形跟着会议语言，日文会议用日文字形（design §18.6）。
/// 只套在内容上，界面的说明文字、按钮使用简体字形
private struct MeetingText: ViewModifier {
    @Environment(\.meetingLanguage) private var language

    func body(content: Content) -> some View {
        content.typesettingLanguage(Locale.Language(identifier: language.contentTypesetting))
    }
}

/// 會議內容的標題（會議標題、段落、議題）：宋體-繁；日文會議改用ヒラギノ明朝，宋體的漢字是中文寫法（design §18.6）。
/// 字级跟着文字大小（design §38.5）
private struct ContentTitleFont: ViewModifier {
    @Environment(\.meetingLanguage) private var language
    @Environment(\.textScale) private var scale
    let size: CGFloat

    func body(content: Content) -> some View {
        let size = size * scale
        return content.font(.custom(language.contentTitleFont, size: size).weight(.semibold))   // 语言档（design §41.5），简体跟着「中文的字」（§48.2）
            .meetingText()
    }
}

/// 会议内容的字级（design §38.5）：macOS 的字级乘上文字大小的倍率。
/// macOS 的 SwiftUI 不理 `dynamicTypeSize`，所以自己算（D131）
private struct ContentFont: ViewModifier {
    @Environment(\.textScale) private var scale
    let style: Font.TextStyle
    let weight: Font.Weight?
    let monospacedDigit: Bool

    func body(content: Content) -> some View {
        var font = Font.system(size: Self.size(style) * scale, weight: weight ?? (style == .headline ? .bold : .regular))
        if monospacedDigit { font = font.monospacedDigit() }
        return content.font(font)
    }

    /// macOS 的字级（NSFont.preferredFont(forTextStyle:)，2026-10-30 在 macOS 26 量的）
    static func size(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: return 26
        case .title: return 22
        case .title2: return 17
        case .title3: return 15
        case .headline, .body: return 13
        case .callout: return 12
        case .subheadline: return 11
        default: return 10   // footnote、caption、caption2
        }
    }
}

/// 依设置把文字大小的倍率放进 environment（会议页、问所有会议）
private struct TextScaleFromSettings: ViewModifier {
    @AppStorage(AppSettings.textSizeKey) private var level = 0

    func body(content: Content) -> some View {
        content.environment(\.textScale, TextSize.scale(level))
    }
}

extension View {
    func meetingText() -> some View { modifier(MeetingText()) }
    func contentTitleFont(_ size: CGFloat) -> some View { modifier(ContentTitleFont(size: size)) }
    func contentFont(_ style: Font.TextStyle = .body, weight: Font.Weight? = nil, monospacedDigit: Bool = false) -> some View {
        modifier(ContentFont(style: style, weight: weight, monospacedDigit: monospacedDigit))
    }
    func contentTextScale() -> some View { modifier(TextScaleFromSettings()) }
}

/// 灰色的细线图标按钮（design §102.2、§102.4）：标题旁的铅笔、编辑列的动作。滑过有淡底，禁用时 35% 透明度
struct QuietIconButton: View {
    @Environment(\.isEnabled) private var isEnabled
    let systemImage: String
    /// 辅助功能的名字（原本按钮上的字）
    let label: String
    var help: String? = nil
    var size: CGFloat = 15
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: size + 11, height: size + 11)
                .background(hovering && isEnabled ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.35)
        .onHover { hovering = $0 }
        .help(help ?? label)
        .accessibilityLabel(Text(label))
    }
}

/// 可以点的时间点：跳到录音的那个位置播放（R4.2、R5.2）
struct TimeButton: View {
    @Environment(AppModel.self) private var model
    let time: String
    /// 要跳到的秒数；没给就照显示的时间。逐字稿的段落给真正的开始时间（24.4 秒的段落显示 00:24，跳到 24.0 高亮会落在上一段）
    var seek: Double? = nil
    /// 记录的条目（design §101.2）：按了记住是从这一条播的，这一条的时间点用强调色
    var anchor: String? = nil
    /// 逐字稿正在播放的那一段（design §101.2）
    var highlighted = false

    var body: some View {
        // 没有录音的会议（例如导入逐字稿）点了也没办法播，显示成一般文字
        if let seconds = seek ?? TimeFormat.seconds(time), model.player.isLoaded {
            // 时间点平常是灰色，只有正在播放的地方是强调色（R127.4、D215）
            let active = highlighted || (anchor != nil && anchor == model.player.anchor)
            Button(time) { model.player.seek(to: seconds, anchor: anchor) }
                .buttonStyle(.plain)
                .contentFont(.callout, monospacedDigit: true)   // 跟着文字大小（design §38.5）
                .foregroundStyle(active ? Color.celadon : Color.secondary)
                .help("从 \(time) 开始播放")
        } else if !time.isEmpty {
            Text(time).contentFont(.callout, monospacedDigit: true).foregroundStyle(.secondary)
        }
    }
}

/// 录音音量表：模仿 VU 表的分段 LED，满格的地方是琥珀色（design §9.3）
struct VUMeter: View {
    var level: Float
    var segments = 14

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<segments, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color(i))
                    .frame(width: 4, height: 12)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("音量")
        .accessibilityValue("\(Int(level * 100))%")
    }

    private func color(_ i: Int) -> Color {
        let lit = Float(i) < level * Float(segments)
        guard lit else { return Color.secondary.opacity(0.18) }
        return i >= segments - 3 ? .signal : .celadon
    }
}

/// 跟 VUMeter 长得一样的音量条，但用 AppKit 的图层画、自己每 0.08 秒读一次音量（design §25）：
/// SwiftUI 的 view 每变一次，整个窗口都要重新排版、重算最小尺寸，录音时音量一直在变，CPU 会多用三成
struct LevelMeter: NSViewRepresentable {
    var segments = 14
    let level: @MainActor () -> Float

    func makeNSView(context: Context) -> LevelMeterView { LevelMeterView(segments: segments, level: level) }

    func updateNSView(_ view: LevelMeterView, context: Context) { view.level = level }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LevelMeterView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

final class LevelMeterView: NSView {
    var level: @MainActor () -> Float
    private let segments: Int
    private var bars: [CALayer] = []
    private var lit = -1
    private var timer: Timer?

    init(segments: Int, level: @escaping @MainActor () -> Float) {
        self.segments = segments
        self.level = level
        super.init(frame: NSRect(origin: .zero, size: CGSize(width: segments * 6 - 2, height: 12)))
        wantsLayer = true
        for i in 0..<segments {
            let bar = CALayer()
            bar.frame = CGRect(x: i * 6, y: 0, width: 4, height: 12)
            bar.cornerRadius = 1
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel(String(localized: "音量"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: segments * 6 - 2, height: 12) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        lit = -1
        refresh()
    }

    /// 亮的格数变了才改颜色（跟 VUMeter 同样的规则：最后三格是琥珀色）
    private func refresh() {
        let value = level()
        let count = (0..<segments).filter { Float($0) < value * Float(segments) }.count
        guard count != lit else { return }
        lit = count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let off = NSColor.secondaryLabelColor.withAlphaComponent(0.18).cgColor
            let green = NSColor.dynamic(light: 0x2D6A5D, dark: 0x6DB2A1).cgColor
            let amber = NSColor.dynamic(light: 0xB97F06, dark: 0xE2AD3B).cgColor
            for (i, bar) in bars.enumerated() {
                bar.backgroundColor = i < count ? (i >= segments - 3 ? amber : green) : off
            }
        }
        CATransaction.commit()
        setAccessibilityValue("\(Int(value * 100))%")
    }
}

/// 录音经过时间，每秒更新
struct ElapsedText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(TimeFormat.string(context.date.timeIntervalSince(since)))
                .monospacedDigit()
        }
    }
}
