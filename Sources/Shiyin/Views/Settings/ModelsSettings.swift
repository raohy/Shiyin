import SwiftUI
import UniformTypeIdentifiers

/// 模型与空间（R108）：模型清单、保存空间、第二版留下的文件
struct ModelsSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("模型") { ModelRows() }
            MediaToolSection()
            Section("保存空间") { StorageSection() }
            if model.legacyBytes > 0 {
                Section("第二版留下的文件") {
                    Text("第二版用的 Python 环境和旧模型已经用不到了，占用 \(ByteCountFormatter.string(fromByteCount: model.legacyBytes, countStyle: .file))。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("删除第二版的 Python 环境和旧模型", role: .destructive) { model.deleteLegacyItems() }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// 模型清單（R10.3；R108 在「模型與空間」一頁）
struct ModelRows: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.modelSourceKey) private var source = ""

    private var transcribing: Bool { model.runner.running[.transcribe] != nil }

    var body: some View {
        ModelRow(title: ModelStore.breeze.name, state: model.models.state,
                 start: { model.models.start() }, pause: { model.models.pause() },
                 delete: { model.models.delete(); model.refreshEnvironment() }, deleteDisabled: transcribing,
                 speed: { model.models.speed(.breeze) })
        Text("中文、英文会议用，1.66 GB。").font(.caption).foregroundStyle(.secondary)
        ModelRow(title: String(localized: "Qwen3-ASR 1.7B（q8_0，含音频编码器）"), state: model.models.combinedState(.qwen),
                 start: { model.models.startAll(.qwen) }, pause: { model.models.pauseAll(.qwen) },
                 delete: { model.models.deleteAll(.qwen); model.refreshEnvironment() }, deleteDisabled: transcribing,
                 speed: { model.models.speed(.qwen) })
        Text(MeetingLanguage.uiNames(model: "qwen").isEmpty ? String(localized: "正式转录选「Qwen3-ASR」时用，2.5 GB。")
             : String(localized: "正式转录选「Qwen3-ASR」时用；\(MeetingLanguage.uiNames(model: "qwen"))会议一律用。2.5 GB。"))
            .font(.caption).foregroundStyle(.secondary)
        ModelRow(title: ModelStore.japanese.name, state: model.models.state(.japanese),
                 start: { model.models.start(.japanese) }, pause: { model.models.pause(.japanese) },
                 delete: { model.models.delete(.japanese); model.refreshEnvironment() }, deleteDisabled: transcribing,
                 speed: { model.models.speed(.japanese) })
        Text("\(MeetingLanguage.uiNames(model: "turbo"))会议用，574 MB。第一次转录这些语言的会议时会自动下载。").font(.caption).foregroundStyle(.secondary)
        ModelRow(title: ModelStore.languageDetection.name, state: model.models.state(.languageDetection),
                 start: { model.models.start(.languageDetection) }, pause: { model.models.pause(.languageDetection) },
                 delete: { model.models.delete(.languageDetection); model.refreshEnvironment() }, deleteDisabled: model.recorder.isRecording,
                 speed: { model.models.speed(.languageDetection) })
        Text("自动检测会议语言用，60 MB。").font(.caption).foregroundStyle(.secondary)
        ModelRow(title: String(localized: "说话者识别模型（FluidAudio）"), state: model.models.diarizerState,
                 start: model.models.prepareDiarizer, pause: nil, delete: nil)
        // Nemotron-3（R87）：選了或下載過才列
        if AppSettings.diarizationModel == .nemotron || model.models.nemotronState != .missing {
            ModelRow(title: String(localized: "說話者辨識模型 Nemotron-3（NVIDIA）"), state: model.models.nemotronState,
                     start: model.models.prepareNemotron, pause: nil,
                     delete: { model.models.deleteNemotron() }, deleteDisabled: transcribing)
            // 版本没有固定、没有内置哈希：只从官方下载（design §132.3）
            Text(ModelSource(setting: source) == .hfMirror ? String(localized: "说话者识别选「Nemotron-3」时用，约 190 MB。这个模型只从 Hugging Face 下载。")
                 : String(localized: "说话者识别选「Nemotron-3」时用，约 190 MB。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        ModelSourceRows()
    }
}

/// 下载来源（design §132.4、R157）：官方或镜像；连不到官方时提示改用镜像。换了就让下载中、失败的模型从新的来源重新下载
private struct ModelSourceRows: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.modelSourceKey) private var stored = ""

    private var source: ModelSource { ModelSource(setting: stored) }

    var body: some View {
        if ModelSource.suggestsMirror(source: source, connectivityFailed: model.models.connectivityFailed,
                                      simplifiedInterface: MeetingLanguage.simplifiedInterface, region: Locale.current.region?.identifier) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连不到 Hugging Face")
                    Text("在中国大陆的话，可以改从 hf-mirror.com 下载。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("改用 hf-mirror.com") { choose(.hfMirror) }.primaryActionStyle()
            }
        }
        Picker("下载来源", selection: Binding(get: { source }, set: choose)) {
            Text("Hugging Face（官方）").tag(ModelSource.huggingFace)
            Text("hf-mirror.com（镜像）").tag(ModelSource.hfMirror)
        }
        Text("hf-mirror.com 是第三方架设的镜像，给连不到 Hugging Face 的地区（例如中国大陆）用。不管从哪里下载，每个文件都会比对拾音内置的 SHA-256，跟官方的不一样就不使用。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ new: ModelSource) {
        guard new != source else { return }
        // 官方是默认：不留值
        if new == .huggingFace { UserDefaults.standard.removeObject(forKey: AppSettings.modelSourceKey) } else { stored = new.rawValue }
        model.models.sourceChanged()
    }
}

/// 儲存空間（R9.4；R44.5 從「模型與儲存空間」搬到「進階」）：是 Form 的 Section 的內容
struct StorageSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.compressAudioKey) private var compress = true
    @State private var audioBytes: Int64 = 0
    @State private var modelBytes: Int64 = 0

    var body: some View {
        LabeledContent(MeetingLanguage.ui(zh: "錄音", en: "Recordings"), value: ByteCountFormatter.string(fromByteCount: audioBytes, countStyle: .file))
        LabeledContent("模型", value: ByteCountFormatter.string(fromByteCount: modelBytes, countStyle: .file))
        Toggle("轉錄完成後把錄音壓縮成 m4a（約每小時 10～30 MB）", isOn: $compress)
        LabeledContent("資料位置") {
            Button(Paths.home.path) { NSWorkspace.shared.activateFileViewerSelecting([Paths.home]) }
                .buttonStyle(.link)
        }
        .onAppear(perform: measure)
    }

    private func measure() {
        audioBytes = AppModel.directorySize(Paths.audioDir)
        modelBytes = AppModel.directorySize(Paths.modelsDir)
    }
}

struct ModelRow: View {
    let title: String
    let state: ModelStore.State
    let start: () -> Void
    let pause: (() -> Void)?
    let delete: (() -> Void)?
    /// 正在轉錄時不能刪：用到一半的模型被刪掉，那場轉錄會失敗
    var deleteDisabled = false
    /// 下载速度（R159）：下载中每秒读一次；nil 是这个模型没有字节的进度（说话者识别）
    var speed: (() -> Double?)? = nil

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                switch state {
                case .downloading(let received, let total):
                    if total > 0 {
                        ProgressView(value: Double(received), total: Double(total))
                        // 速度每秒更新（卡住时要降下来，不能等下一次进度回报，design §134.3）
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let size = "\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))／\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"  // l10n-skip
                            Group {
                                if let rate = speed?() { Text("\(size)・\(DownloadRate.text(rate))") } else { Text(verbatim: size) }
                            }
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                case .paused(let received, _):
                    Text(received > 0 ? "已暫停（\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))）" : "已暫停，可以接著下載")
                        .font(.caption).foregroundStyle(.secondary)
                case .verifying: Text("正在驗證檔案…").font(.caption).foregroundStyle(.secondary)
                case .installed: Text("已下載").font(.caption).foregroundStyle(Color.celadon)
                case .missing: Text("還沒下載").font(.caption).foregroundStyle(.secondary)
                case .failed(let message): Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            switch state {
            case .downloading: if let pause { Button("暫停", action: pause) }
            case .verifying: EmptyView()
            case .installed:
                if let delete {
                    // 拾音样式的确认（R160.1、R160.8：会开确认的加「…」）
                    Button("删除…", role: .destructive) {
                        AppDialog.present(ConfirmRequest(id: "deleteModel", title: String(localized: "删除「\(title)」？"),
                                                         message: String(localized: "之后要用的时候需要重新下载。"),
                                                         confirmTitle: String(localized: "删除"), action: delete))
                    }
                    .disabled(deleteDisabled)
                    .help(deleteDisabled ? "正在转录，完成后才能删除模型" : "")
                }
            case .paused, .failed: Button("繼續下載", action: start)
            case .missing: Button("下載", action: start).primaryActionStyle()
            }
        }
    }
}

/// yt-dlp（从网址导入用，R156.4、design §131.3）：装了才列，版本、大小、删除（下次用到再下载）
private struct MediaToolSection: View {
    @Environment(AppModel.self) private var model
    @State private var installed = MediaTool.isInstalled
    @State private var version: String?

    var body: some View {
        if installed {
            Section("从网址导入") {
                LabeledContent {
                    Button("删除", role: .destructive) {
                        MediaTool.remove()
                        installed = MediaTool.isInstalled
                    }
                    .disabled(model.runner.running[.download] != nil)
                } label: {
                    Text("yt-dlp")  // l10n-skip
                    Text([version, ByteCountFormatter.string(fromByteCount: MediaTool.installedSize, countStyle: .file)]
                        .compactMap { $0 }.joined(separator: " · "))
                }
                Text("从网址导入视频、音档时用的开源下载工具，每天检查一次新版。删掉的话下次用到再下载。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .task { version = await MediaTool.installedVersion() }
        }
    }
}
