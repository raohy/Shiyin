import SwiftUI

/// 从链接导入（R135、design §99.4）：粘贴分享的网址，自动解析、先看是哪一场，再按「导入」
struct ImportLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var state: LinkImport

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: String(localized: "从链接导入"),
                        subtitle: String(localized: "粘贴同事给你的分享网址（浏览器打开是网页版的那一个），拾音先显示是哪一场，再按「导入」。"))
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "网址"))
                SheetTextField(placeholder: "https://…/s/…", text: $state.text, focusOnAppear: true) { importNow() }  // l10n-skip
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
                } else {
                    Button("导入") { importNow() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(SheetPillButtonStyle(.primary))
                        .disabled(state.ready == nil)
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
            note("exclamationmark.circle", String(localized: "这不是拾音分享的网址：要是浏览器打开分享时，网址列上的那一个（…/s/…）。"))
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

    private func importNow() {
        guard let ready = state.ready, !ready.summary.viewOnly else { return }
        dismiss()
        Task { await model.importFromLink(ready.link, summary: ready.summary) }
    }
}
