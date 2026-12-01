import Foundation

/// 「从链接导入」的弹窗（R135、design §99.4）：字改了 0.4 秒后解析网址、问服务器是哪一场（再改就取消上一次）
@MainActor @Observable
final class LinkImport: Identifiable {
    enum Status: Equatable {
        /// 没有字
        case empty
        /// 刚改过字，等 0.4 秒
        case waiting
        /// 不是拾音分享的网址
        case invalid
        /// 正在问服务器
        case loading(host: String)
        case ready(EnterpriseShares.ShareLink, EnterpriseShares.Summary)
        case failed(String)
        /// 密码链接（R137.1）：wrong 是刚才输入的不对
        case needsPassword(host: String, wrong: Bool)
    }

    var text: String { didSet { if text != oldValue { password = ""; refresh(after: .milliseconds(400)) } } }
    private(set) var status: Status = .empty
    /// 密码链接的密码：只在这个弹窗，不存
    var password = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    /// 带着字打开（DEBUG 的 importlink）时马上解析
    init(text: String = "") {
        self.text = text
        refresh(after: .zero)
    }

    var ready: (link: EnterpriseShares.ShareLink, summary: EnterpriseShares.Summary)? {
        if case .ready(let link, let summary) = status { return (link, summary) }
        return nil
    }

    /// 输入密码后再查一次
    func submitPassword() {
        guard !password.isEmpty else { return }
        refresh(after: .zero, password: password)
    }

    private func refresh(after delay: Duration, password: String? = nil) {
        task?.cancel()
        let value = text
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { status = .empty; return }
        status = .waiting
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            guard let pasted = EnterpriseShares.parsePastedLink(value) else { status = .invalid; return }
            let host = EnterpriseServer.displayHost(pasted.server)
            status = .loading(host: host)
            do {
                let (link, summary) = try await EnterpriseShares.resolve(pasted, password: password)
                guard !Task.isCancelled else { return }
                status = .ready(link, summary)
            } catch EnterpriseServer.Failure.server(let kind, _) where kind == "password_required" || kind == "wrong_password" {
                guard !Task.isCancelled else { return }
                status = .needsPassword(host: host, wrong: kind == "wrong_password" && password != nil)
            } catch EnterpriseServer.Failure.loginExpired {
                guard !Task.isCancelled else { return }
                status = .failed(String(localized: "要先在「设置 → 账号」登录 \(host)，才打得开这个分享"))
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled, !(error is CancellationError) else { return }
                status = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() { task?.cancel() }
}
