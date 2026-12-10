import Foundation

/// 模型的下载来源（design §132.1、R157）：官方的 Hugging Face，或用户自己选的镜像 hf-mirror.com
/// （给连不到 Hugging Face 的地区）。不管从哪里下载，每个文件都比对拾音内置的 SHA-256（§132.2）
enum ModelSource: String, CaseIterable, Sendable {
    case huggingFace = "huggingface"
    case hfMirror = "hf-mirror"

    /// 设置的值；没有值、不认得的值都当官方
    init(setting: String?) { self = ModelSource(rawValue: setting ?? "") ?? .huggingFace }

    static let officialPrefix = "https://huggingface.co/"
    static let mirrorPrefix = "https://hf-mirror.com/"

    /// 下载用的网址：官方 Hugging Face 的网址在镜像时只换主机，路径（repo、固定 commit、文件名）不变；其他网址照旧
    func url(_ official: URL) -> URL {
        let text = official.absoluteString
        guard self == .hfMirror, text.hasPrefix(Self.officialPrefix) else { return official }
        return URL(string: Self.mirrorPrefix + text.dropFirst(Self.officialPrefix.count)) ?? official
    }

    /// 连接类的错误（逾时、找不到主机、连不上、连接中断、加密连接失败）：换镜像可能有用。没有网络不算
    static func isConnectivityError(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed].contains(error.code)
    }

    /// 要不要提示改用镜像（R157.4）：连不到官方，而且是简体界面或系统地区是中国大陆
    static func suggestsMirror(source: ModelSource, connectivityFailed: Bool, simplifiedInterface: Bool, region: String?) -> Bool {
        source == .huggingFace && connectivityFailed && (simplifiedInterface || region == "CN")
    }
}
