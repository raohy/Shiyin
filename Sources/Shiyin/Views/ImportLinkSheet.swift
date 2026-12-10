import SwiftUI

/// 从网址导入（R135、design §99.4）：粘贴分享的网址，自动解析、先看是哪一场，再按「导入」。
/// 视频、音档的网址（R156、design §131）：第一次先同意使用说明，读到信息后选模板、语言再导入
struct ImportLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: LinkImport

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: String(localized: "从网址导入"),
                        subtitle: String(localized: "粘贴视频、音档的网址，或同事给你的分享网址，拾音先显示是什么，再按「导入」。"))
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "网址"))
                SheetTextField(placeholder: "https://…", text: $state.text, focusOnAppear: true) { submit() }  // l10n-skip
            }
            statusView
                .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                if let ready = state.ready, ready.summary.viewOnly {
                    // 只能看（R137.2）：换成打开网页版
                    Button("在网页上看") {
                        NSWorkspace.shared.open(ready.link.webURL)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(SheetPillButtonStyle(.primary))
                } else if case .needsConsent = state.status {
                    // 使用说明（R156.3）：勾了才能按
                    Button("同意并继续") { state.acceptConsent() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(SheetPillButtonStyle(.primary))
                        .disabled(!state.consentChecked)
                } else {
                    Button("导入") { importNow() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(SheetPillButtonStyle(.primary))
                        .disabled(state.ready == nil && state.media == nil)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .onDisappear { state.cancel() }
    }

    @ViewBuilder private var statusView: some View {
        switch state.status {
        case .empty, .waiting:
            Text("链接的网址、通知信里的网址都可以，整段消息贴进来也行。")
                .font(.callout).foregroundStyle(.secondary)
        case .invalid:
            note("exclamationmark.circle", String(localized: "找不到网址：请粘贴拾音分享的网址，或视频、音档的网址。"))
        case .needsConsent(let link):
            consentView(link)
        case .installingTool(let received, let total):
            VStack(alignment: .leading, spacing: 8) {
                Text("第一次使用，正在下载开源的下载工具 yt-dlp…").font(.callout).foregroundStyle(.secondary)
                if total > 0 {
                    ProgressView(value: Double(received), total: Double(total)).tint(.signal)
                    Text("\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        case .loadingMedia(let host):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取 \(host) 上的内容…").font(.callout).foregroundStyle(.secondary)
            }
        case .media(let link, let info):
            mediaPreview(link, info)
        case .loading(let host):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取 \(host) 上的分享…").font(.callout).foregroundStyle(.secondary)
            }
        case .failed(let message):
            note("exclamationmark.triangle", message)
        case .ready(let link, let summary):
            preview(link, summary)
        case .needsPassword(let host, let wrong):
            // 密码链接（R137.1）
            VStack(alignment: .leading, spacing: 8) {
                note(wrong ? "exclamationmark.triangle" : "lock", wrong ? String(localized: "密码不对，再试一次。")
                                                                       : String(localized: "这个链接要密码（\(host)）。请向分享的人要密码。"))
                HStack(spacing: 8) {
                    SheetCompactField(placeholder: String(localized: "密码"), text: $state.password, secure: true) { state.submitPassword() }
                        .frame(maxWidth: 260)
                    Button("确定") { state.submitPassword() }
                        .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                        .disabled(state.password.isEmpty)
                }
            }
        }
    }

    private func note(_ icon: String, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: icon) }
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    /// 預覽卡：標題、誰分享・日期・長度、帶了哪些內容、大小・來自哪台伺服器
    private func preview(_ link: EnterpriseShares.ShareLink, _ summary: EnterpriseShares.Summary) -> some View {
        let first = [String(localized: "\(summary.from.display) 分享"), summary.meeting?.meetingDate ?? "",
                     summary.meeting?.durationSeconds.map { TimeFormat.duration($0) } ?? ""].filter { !$0.isEmpty }
        let second = [ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file),
                      String(localized: "来自 \(EnterpriseServer.displayHost(link.server))")]
        let imported = !((try? model.db.meetingsFromShare(link.id)) ?? []).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            Text(summary.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
            Text(first.joined(separator: " · ")).foregroundStyle(.secondary)
            Text("内容：\(summary.contents.displayText)").foregroundStyle(.secondary)
            Text(second.joined(separator: " · ")).foregroundStyle(.secondary)
            if summary.viewOnly {
                Text("分享的人设置只能看，不能导入；可以在网页上看记录、逐字稿、听录音。").foregroundStyle(.secondary).padding(.top, 2)
            } else if imported {
                Text("之前导入过，导入时会问要取代还是另存一份。").foregroundStyle(.secondary).padding(.top, 2)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.cardStroke))
    }

    /// 使用说明（R156.3）：四句分行，勾「我了解并同意」才能按「同意并继续」
    private func consentView(_ link: MediaLink) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("从网址下载视频、音档之前").font(.system(size: 14, weight: .semibold))
            VStack(alignment: .leading, spacing: 5) {
                bullet(String(localized: "下载的视频、音档可能受著作权保护，网站的服务条款也可能不允许下载。"))
                bullet(String(localized: "只用在你有权使用的内容：自己的、公司内部的、取得授权的，或法律允许的合理使用。"))
                bullet(String(localized: "拾音只在这台电脑下载和处理，不会上传或分享。"))
                bullet(String(localized: "是否有权下载由你自己判断、自行负责。"))
            }
            if !link.isDirect && !MediaTool.isInstalled {
                Text("第一次使用会下载开源的下载工具 yt-dlp（约 35 MB）。").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("我了解并同意", isOn: $state.consentChecked)
                .toggleStyle(.checkbox)
                .padding(.top, 2)
        }
        .font(.callout)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.secondary)  // l10n-skip
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 影片、音檔的預覽（R156.5）：標題、網站・上傳者・長度・日期，下面是範本、會議語言
    private func mediaPreview(_ link: MediaLink, _ info: MediaInfo) -> some View {
        let detail = [info.site, info.uploader ?? "", info.duration.map { TimeFormat.duration(Int($0)) } ?? "", info.uploadDate ?? ""]
            .filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(info.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Text(detail.joined(separator: " · ")).foregroundStyle(.secondary)
                Text("只下载声音，下载和转录都在这台电脑。").foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.cardFill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.cardStroke))
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "模板"))
                    SheetMenuField(options: model.templates.map { ($0.id, $0.displayName) }, selection: $state.templateId)
                }
                VStack(alignment: .leading, spacing: 6) {
                    SheetFieldLabel(String(localized: "会议语言"))
                    SheetMenuField(options: MeetingLanguage.allCases.map { ($0, $0.name) }, selection: $state.language)
                        .help("决定转录和会议记录用的语言")
                }
            }
        }
        .onAppear {
            // 「课堂／演讲」被藏起来、删掉了：用设置的默认模板
            if !model.templates.contains(where: { $0.id == state.templateId }) { state.templateId = AppSettings.defaultTemplate }
        }
    }

    /// 网址栏按 Return：同主要按钮（使用说明勾了就是「同意并继续」，R156.3）
    private func submit() {
        if case .needsConsent = state.status { state.acceptConsent() } else { importNow() }
    }

    private func importNow() {
        if let media = state.media {
            dismiss()
            if let meetingId = state.retrying {
                model.retryDownload(meetingId, link: media.link, templateId: state.templateId, language: state.language)
            } else {
                model.importMedia(media.link, info: media.info, templateId: state.templateId, language: state.language)
            }
            return
        }
        guard let ready = state.ready, !ready.summary.viewOnly else { return }
        dismiss()
        Task { await model.importFromLink(ready.link, summary: ready.summary) }
    }
}
