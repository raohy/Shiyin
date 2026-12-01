import SwiftUI

/// 麦克风暂停的时段放在逐字稿的哪里（R116.7、design §90.2）：同 ScreenPlacement，放在第一个开始时间不早于暂停开始的段落前面
enum MicPausePlacement {
    static func place(_ pauses: [Recorder.MicPause], starts: [Double]) -> (before: [Int: [Recorder.MicPause]], trailing: [Recorder.MicPause]) {
        var before: [Int: [Recorder.MicPause]] = [:]
        var trailing: [Recorder.MicPause] = []
        for pause in pauses {
            if let index = starts.firstIndex(where: { $0 >= pause.start }) { before[index, default: []].append(pause) }
            else { trailing.append(pause) }
        }
        return (before, trailing)
    }
}

/// 逐字稿里的一列：时间栏是暂停开始的时间，接斜线的麦克风和灰字；宽度、间距跟着那一份逐字稿的时间栏
struct MicPauseRow: View {
    @Environment(\.textScale) private var scale
    let pause: Recorder.MicPause
    var timeWidth: CGFloat = 58
    var spacing: CGFloat = 14
    /// 段落那一列外面的左右内距（逐字稿 10、实时逐字稿 0）
    var inset: CGFloat = 10

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: spacing) {
            Text(TimeFormat.string(pause.start)).contentFont(.callout, monospacedDigit: true).foregroundStyle(.tertiary)
                .frame(width: timeWidth * scale, alignment: .trailing)
            Label { Text(text) } icon: { Image(systemName: "mic.slash") }
                .contentFont(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, inset)
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        if let end = pause.end { return String(localized: "到 \(TimeFormat.string(end)) 麦克风暂停中，只录电脑声音") }
        return String(localized: "麦克风暂停中，只录电脑声音")
    }
}
