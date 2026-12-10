import SwiftUI
import UniformTypeIdentifiers

// MARK: 高级：环境检查

struct AdvancedSettings: View {
    /// 一般一页（显示、引导、搜索索引、匿名统计）、检查与更新一页（更新、环境检查），同一份状态（R108）
    enum Part { case general, status }
    let part: Part
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.textSizeKey) private var textSize = 0
    @AppStorage(AppSettings.hideFromScreenSharingKey) private var hideFromScreenSharing = false
    @AppStorage(AppSettings.showDockIconKey) private var showDockIcon = true
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage(Updater.urlKey) private var updateURL = ""
    @State private var showingUsageStats = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            switch part {
            case .general:
                // 会议内容的文字大小（design §38.5、R59）
                Section("显示") {
                    Picker("会议内容的文字大小", selection: $textSize) {
                        ForEach(TextSize.levels, id: \.self) { Text(TextSize.label($0)).tag($0) }
                    }
                    Text("记录、逐字稿、提问、实时逐字稿和我的笔记的文字。也可以用 ⌘＋、⌘－ 调整，⌘0 回到标准大小。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // 分享画面时藏起拾音的窗口（design §53、R77）
                    Toggle("分享画面时藏起拾音的窗口", isOn: $hideFromScreenSharing)
                    Text("打开后，用 Zoom、Teams、Google Meet 分享整个屏幕时，别人看不到拾音（例如其他会议的记录）。截屏、屏幕录像也拍不到拾音。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // 只在菜单列（design §113、R141）
                    Toggle("在 Dock 显示拾音", isOn: $showDockIcon)
                    Text("关掉后，没有开着拾音的窗口时 Dock 上不会有拾音，从菜单列的图标打开；打开主窗口或设置时才暂时出现在 Dock。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button("重新显示首次使用引导") {
                        hasCompletedOnboarding = false
                        openWindow(id: "onboarding")
                    }
                    Button("重建搜索索引") { model.rebuildSearchIndex() }
                        .disabled(model.rebuildingSearch)
                }
                MediaImportConsentSection()
                // 匿名使用统计（design §30.5、R40.4）：有统计网址的版本才有。放在最下面、只留一行，开关收在「详细…」里
                if UsageStats.isOffered {
                    Section {
                        LabeledContent("匿名使用统计") {
                            Button("详细…") { showingUsageStats = true }
                        }
                    }
                }
            case .status:
                // app 内更新（R10.6）
                Section("更新") {
                    LabeledContent("目前版本", value: Updater.currentVersion)
                    TextField("更新网址", text: $updateURL,
                              prompt: Text(Bundle.main.object(forInfoDictionaryKey: "ShiyinUpdateURL") as? String ?? "https://…/shiyin-update.json"))
                    Text("发布拾音的人会给你这个网址（shiyin-update.json）。留空就用安装版本内置的网址；都没有的话不会检查更新。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("检查更新") { Task { await model.updater.check(userInitiated: true) } }
                            .disabled(model.updater.state == .checking || model.updater.state == .downloading || model.updater.state == .installing)
                        if case .available(let manifest) = model.updater.state {
                            Button("下载并更新到 \(manifest.version)") { Task { await model.updater.install(manifest, model: model) } }
                                .primaryActionStyle()
                        }
                        Text(model.updater.progress?.text ?? model.updater.state.label)
                            .font(.callout)
                            .foregroundStyle(isFailure ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // 下载的进度（design §12，4.7.1）
                    if let progress = model.updater.progress {
                        if let fraction = progress.fraction { ProgressView(value: fraction).tint(.signal) } else { ProgressView().progressViewStyle(.linear) }
                    }
                }
                Section("环境检查") {
                    ForEach(model.environment.items) { item in
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: item.ok ? "checkmark.circle.fill" : "minus.circle")
                                .foregroundStyle(item.ok ? Color.celadon : .secondary)
                            VStack(alignment: .leading) {
                                Text(item.name)
                                Text(item.ok ? item.detail : item.fix).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Button("重新检查") { model.refreshEnvironment() }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshEnvironment() }
        .sheet(isPresented: $showingUsageStats) {
            UsageStatsSheet { showingUsageStats = false }
        }
    }

    private var isFailure: Bool {
        if case .failed = model.updater.state { return true }
        return false
    }
}

/// 「匿名使用統計」的「詳細…」（design §30.5、R40.4）：開關、說明、重設匿名 ID。不顯示送出的 JSON（使用者決定）
private struct UsageStatsSheet: View {
    let done: () -> Void
    @AppStorage(UsageStats.enabledKey) private var usageStats = true
    @State private var didReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("匿名使用統計").font(.headline)
            Toggle("分享匿名使用統計", isOn: $usageStats)
                .onChange(of: usageStats) { _, on in
                    // 關掉時清掉還沒送的資料（R40.4），打開時建立今天的匯總
                    if on { UsageStats.shared.touch() } else { UsageStats.shared.clearPending() }
                }
            Text("每天送一份匿名的使用統計給拾音的開發者：版本、系統、錄音和轉錄了幾分鐘、用了哪些功能、失敗幾次和哪一種失敗。不會送會議標題、逐字稿、會議紀錄、人名、聲紋或任何檔案。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("重設匿名 ID") {
                    UsageStats.shared.resetInstallId()
                    didReset = true
                }
                if didReset { Text("已重設匿名 ID").font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("完成", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// 从网址导入的使用说明（R156.3、design §131.2）：同意的时间、撤回
private struct MediaImportConsentSection: View {
    @Environment(AppModel.self) private var model
    @State private var consented = AppSettings.mediaImportConsented

    var body: some View {
        Section("从网址导入") {
            if consented, let date = AppSettings.mediaImportConsentDate {
                LabeledContent("已同意使用说明（\(DateText.string(date))）") {
                    Button("撤回同意") {
                        model.withdrawMediaImportConsent()
                        consented = false
                    }
                    .help("排着的、下载中的也会取消")
                }
            } else {
                Text("第一次从网址导入视频、音档时会先说明，同意后才能用。")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { consented = AppSettings.mediaImportConsented }
    }
}
