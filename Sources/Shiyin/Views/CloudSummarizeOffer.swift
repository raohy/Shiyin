import SwiftUI

/// 还没设置整理工具时的「用拾音云端整理」（R148、design §125.1）：按了先确认（写清楚会送出什么），确认后才登录、改设置、整理这场。
/// 不加 fixedSize：预留位置不在 ScrollView 里，量最小高度时整个窗口的内容会被往上推
struct CloudSummarizeOffer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    let meetingId: Int64

    var body: some View {
        let signIn = model.cloudOfferSignIn
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if signIn.busy == .cloud {
                    ProgressView().controlSize(.small)
                    Text("在浏览器登录中…").foregroundStyle(.secondary)
                    Button("取消") { signIn.cancel() }
                } else {
                    Button("用拾音云端整理") { model.cloudOfferRequest = meetingId }
                        .disabled(signIn.busy != nil)
                    Button("设置整理工具") { openWindow.settings(.provider) }
                }
            }
            Text("会把这场的逐字稿送到拾音云端整理。免费注册，每个月有整理的次数。")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = signIn.errors[.cloud] {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(item: Binding(get: { model.cloudOfferRequest.map(request) }, set: { if $0 == nil { model.cloudOfferRequest = nil } })) {
            ConfirmSheet(request: $0)
        }
    }

    /// 确认（R148.2）：送出什么、之后的会议也会用云端、还没登录时接下来要登录
    private func request(_ id: Int64) -> ConfirmRequest {
        // 登录失效的照没登录走（重新登录）
        let signedIn = EnterpriseServer.shared.kind == .cloud && EnterpriseServer.shared.status == .signedIn
        var lines = [String(localized: "・整理、提問、猜說話者時，會把逐字稿文字、你的筆記、參考文件的文字、詞彙表和會議基本資料送到拾音雲端整理，整理完不會留著。錄音檔不會送出。"),
                     String(localized: "・之後的會議轉錄完也會自動用拾音雲端整理，可以在「設定 → 整理工具」換掉。")]
        if !signedIn { lines.append(String(localized: "・接下來會在瀏覽器登入，沒有帳號可以免費註冊。")) }
        return ConfirmRequest(id: "cloudOffer:\(id)", title: String(localized: "用拾音云端整理会议记录？"), message: lines.joined(separator: "\n"),
                              confirmTitle: signedIn ? String(localized: "用拾音云端整理") : String(localized: "登录并整理"), destructive: false) {
            // 确认之后才改设置、送出（R148.4）；取消、关掉登录网页、失败都不碰整理工具
            if signedIn {
                if !model.useCloudSummarizer(for: id) { model.cloudOfferSignIn.report(.cloud, String(localized: "拾音云端目前不能整理会议记录")) }
            } else {
                model.cloudOfferSignIn.signIn(.cloud, session: webAuthenticationSession, model: model) {
                    model.useCloudSummarizer(for: id)
                }
            }
        }
    }
}
