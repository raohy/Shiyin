import Foundation

/// 实时翻译和字幕窗口跟著录音走（R132、design §106.3、§106.5）：主窗口关掉、在看别场会议时字幕照样有翻译
extension AppModel {
    /// 录音开始：看这场的语言能不能翻、要不要翻；字幕窗口上次开着就打开
    func recordingStartedTranslation() {
        Task { await liveTranslator.start(language: recorder.language, enabled: AppSettings.liveTranslation) }
        syncSubtitles()
    }

    /// 翻译的开关（菜单、第一次问的提示列、录音按钮的菜单；R132.1、R132.6）：录音中马上开始或停止
    func setTranslation(_ on: Bool) {
        AppSettings.setLiveTranslation(on)
        guard recorder.isRecording else { return }
        liveTranslator.setEnabled(on)
        if on { liveTranslator.enqueue(recorder.liveLines) }
    }

    func toggleSubtitles() { setSubtitles(!subtitlesVisible) }

    func setSubtitles(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: AppSettings.subtitleWindowKey)
        syncSubtitles()
    }

    /// 录音中、设置开着时显示字幕窗口，其他时候收起（设置不变，下次录音照上次）
    func syncSubtitles() {
        let show = recorder.isRecording && AppSettings.subtitleWindow
        if show { SubtitlePanel.shared.show(self) } else { SubtitlePanel.shared.hide() }
        if subtitlesVisible != show { subtitlesVisible = show }
    }
}
