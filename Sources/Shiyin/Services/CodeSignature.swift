import Foundation
import Security

/// 这个拾音是怎么签的（design §112.4、§112.5）
enum CodeSignature {
    /// Developer ID 签的（符合 Updater.developerIDRequirement）：钥匙串用新的 service、换签名的提示。启动后问一次记住
    static let isDeveloperID: Bool = {
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(Updater.developerIDRequirement() as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }()
}
