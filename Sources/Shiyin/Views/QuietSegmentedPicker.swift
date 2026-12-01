import SwiftUI

/// 不用强调色的分段选择（R139.4、design §111）：淡灰的底，选到的那一段是灰色的圆角块、字是一般的颜色。
/// 系统的分段控制在窗口是前景时一定涂成 app 的强调色（青瓷绿），内容区的分段一律用这个
struct QuietSegmentedPicker<Value: Hashable>: View {
    /// 辅助功能念的名字（原本 Picker 的标题）
    var name: String = ""
    let options: [(Value, String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let on = selection == value
                Button { selection = value } label: {
                    Text(title)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .background(on ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(name))
    }
}
