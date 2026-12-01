import SwiftUI

/// 翻译的显示方式（R132.3、design §106.2）：录音画面、字幕窗口、会议页共用
enum TranslationDisplay: String, CaseIterable, Identifiable {
    case translationFirst, originalFirst, translationOnly
    var id: String { rawValue }

    var label: String {
        switch self {
        case .translationFirst: String(localized: "翻译在上")
        case .originalFirst: String(localized: "原文在上")
        case .translationOnly: String(localized: "只看翻译")
        }
    }
}

/// 逐字稿上方的「翻译」菜单（design §106.4）：开关、显示方式。录音画面、会议页共用同一个设置；
/// 自己画的菜单（同「版本记录」，design §79），打开时字是一般的颜色、关着是灰色
struct TranslationMenu: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.liveTranslationKey) private var on = false
    @AppStorage(AppSettings.translationDisplayKey) private var display: TranslationDisplay = .translationFirst
    /// 窄的时候只放图标（会议页上方那一列放不下时）
    var iconOnly = false

    var body: some View {
        let _ = display   // 显示方式换了，菜单里的勾跟着换
        FloatingMenuDropdown(name: String(localized: "翻译"), help: String(localized: "在这台 Mac 上用系统的翻译，把逐字稿翻成\(LiveTranslator.targetName)；翻译不会送出去"),
                             entries: { Self.entries(model) }) {
            HStack(spacing: 4) {
                Image(systemName: "translate")
                if !iconOnly { Text(title) }
            }
        }
        .foregroundStyle(on ? Color.primary : Color.secondary)   // 不用强调色（R128.6）
        .accessibilityValue(on ? MeetingLanguage.ui(zh: "已打开", en: "On") : MeetingLanguage.ui(zh: "已关闭", en: "Off"))
    }

    private var title: String { on ? String(localized: "翻译成\(LiveTranslator.targetName)") : String(localized: "翻译") }

    /// 开关一项、分隔线、三种显示方式（选到的打勾）
    static func entries(_ model: AppModel) -> [MenuEntry] {
        let on = AppSettings.liveTranslation, display = AppSettings.translationDisplay
        return [.toggle(String(localized: "翻译成\(LiveTranslator.targetName)"), isOn: on) { model.setTranslation($0) }, .divider]
            + MenuEntry.choices(TranslationDisplay.allCases.map { ($0, $0.label) }, selected: display) {
                UserDefaults.standard.set($0.rawValue, forKey: AppSettings.translationDisplayKey)
            }
    }
}

/// 一句原文和它的译文，照显示方式排（design §106.4）：主要的那一行用一般的字，次要的灰色小一号
struct TranslatedText: View {
    let original: String
    let translation: String?
    let display: TranslationDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let translation {
                switch display {
                case .translationFirst:
                    Text(translation)
                    Text(original).font(.callout).foregroundStyle(.secondary)
                case .originalFirst:
                    Text(original)
                    Text(translation).font(.callout).foregroundStyle(.secondary)
                case .translationOnly:
                    Text(translation)
                }
            } else {
                // 还没有译文：原文照常（只看翻译时灰色），译文来了再换
                Text(original).foregroundStyle(display == .translationOnly ? .secondary : .primary)
            }
        }
    }
}
