import AuthenticationServices
import SwiftUI

/// 设置 → 账号，登录了公司的服务器时（R49、design §36.3、§109.3）：账号、转录和整理要不要用企业服务器（R49.3）、退出登录。
/// 还没登录时是 AccountSettings 的三个选项
struct EnterpriseServerSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var signIn = AccountSignIn()

    private var server: EnterpriseServer { .shared }

    var body: some View {
        if let account = server.account {
            LabeledContent("服务器") {
                HStack(spacing: 8) {
                    // 公司的 logo（R142.1、design §114.2）
                    if let logo = server.companyLogo {
                        Image(nsImage: logo)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 20, height: 20)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .accessibilityLabel(Text("公司的 logo"))
                    }
                    Text("\(account.companyName)（\(server.host)）").textSelection(.enabled)
                }
            }
            LabeledContent("账号") {
                HStack(spacing: 8) {
                    Text(account.email).textSelection(.enabled)
                    if server.isSignedIn {
                        Text("已登录").foregroundStyle(Color.celadon)
                    } else {
                        Text("登录已失效").foregroundStyle(.red)
                    }
                }
            }
            if case .expired(let message) = server.status {
                Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button(signIn.busy != nil ? "登录中…" : "重新登录") {
                    signIn.companyURL = server.savedURL?.absoluteString ?? ""
                    signIn.signIn(.company, session: webAuthenticationSession, model: model)
                }
                .disabled(signIn.busy != nil)
                if let error = signIn.errors[.company] {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            // 公司规定（R142.3）：资料保留、导出浮水印
            if !CompanyPolicy.lines(account).isEmpty {
                LabeledContent("公司规定") {
                    VStack(alignment: .trailing, spacing: 3) {
                        ForEach(CompanyPolicy.lines(account), id: \.self) { Text($0) }
                    }
                    .multilineTextAlignment(.trailing)
                }
            }
            ServerUseToggles()
            // 云端记录（R144.1）：公司打开了才有
            if account.records == true { CloudRecordsSettings() }
            // 公司关掉服务器转录时（R50.9）：录音不会送到服务器；服务器用外部服务转录时写出送到哪里（R143）
            Group {
                if !server.transcribes {
                    Text("转录：公司的服务器没有提供转录，录音在这台 Mac 上转录，不会送出。")
                } else if let external = account.transcriptionExternal {
                    Text("转录：录音会送到 \(server.host)（公司的服务器），再由服务器切成小段送到\(external.phrase)转录，转完就删。说话者识别和声纹在这台 Mac 上做，声纹、笔记、会议记录不会因为转录送出。")
                } else {
                    Text("转录：录音会送到 \(server.host)（公司的服务器），转完就删。说话者识别和声纹在这台 Mac 上做，声纹、笔记、会议记录不会因为转录送出。服务器用的转录引擎：\(engineName(account.engine))。")
                }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // 分享（R125.8、design §99.5）：公司有开时
            if account.sharing != nil {
                Text("分享：你分享的会议（封包）存在 \(server.host)，直到你停止分享或到期；收到的人导入后是他自己的一份。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("退出登录", role: .destructive) { Task { await signIn.signOut(model: model) } }
        }
    }

    private func engineName(_ engine: String) -> String {
        engine == "qwen" ? String(localized: "Qwen3-ASR（阿里巴巴开源）") : String(localized: "Breeze ASR 25（联发科）")
    }
}
