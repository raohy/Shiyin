import Foundation
import XCTest
@testable import Shiyin

/// 拾音云端的问题用中性的说法（R164、design §109.8）：连不上、5xx、没有消息的错误是「忙碌中」，没有网络时照实说；企业服务器照旧
@MainActor
final class CloudWordingTests: ShiyinTestCase {
    /// 依序回这些回应（用完了一直回最后一个）
    final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var replies: [(status: Int, body: String)] = []
        nonisolated(unsafe) static var requests = 0

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let reply = Self.replies[min(Self.requests, Self.replies.count - 1)]
            Self.requests += 1
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private let suite = "com.weiwei.shiyin.tests.cloud-wording-\(UUID().uuidString)"
    private var savedDelays: [Double] = []
    private var savedNetworkDelay: Double = 0

    override func setUp() async throws {
        try await super.setUp()
        // 登录的账号存在测试自己的一份设置（同 DEBUG 的 SHIYIN_DEBUG_LOGIN_SUITE），不碰用户的
        setenv("SHIYIN_DEBUG_LOGIN_SUITE", suite, 1)
        // 不看这台电脑真的网络状态（没有网络的环境照样过）
        NetworkStatus.testOverride = false
        savedDelays = APIRequest.retryDelays
        APIRequest.retryDelays = [0, 0, 0]
        savedNetworkDelay = APIRequest.networkRetryDelay
        APIRequest.networkRetryDelay = 0
    }

    override func tearDown() async throws {
        APIRequest.retryDelays = savedDelays
        APIRequest.networkRetryDelay = savedNetworkDelay
        NetworkStatus.testOverride = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        unsetenv("SHIYIN_DEBUG_LOGIN_SUITE")
        try await super.tearDown()
    }

    private func signIn(cloud: Bool) throws {
        let account = EnterpriseServer.Account(email: "amy@example.com", name: "Amy", serverName: cloud ? "拾音云端" : "公司", engine: "breeze", llm: true, cloud: cloud)
        EnterpriseServer.loginDefaults.set(try JSONEncoder().encode(account), forKey: EnterpriseServer.accountKey)
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://cloud.test/api/v1/x")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func testFailureTextIsNeutralForTheCloud() {
        let unreachable = EnterpriseServer.Failure.unreachable("要求逾时。")
        XCTAssertEqual(unreachable.text(cloud: true), "拾音云端忙碌中，请稍后再试")
        XCTAssertEqual(unreachable.text(cloud: false), "连不到企业服务器（要求逾时）。请确认网址，在公司外面要先连 VPN。")
        XCTAssertEqual(EnterpriseServer.Failure.serverTooOld.text(cloud: true), "拾音云端忙碌中，请稍后再试")
        // 用户自己能处理的照旧（R164.3）
        XCTAssertEqual(EnterpriseServer.Failure.loginExpired.text(cloud: true), "拾音云端的登录已失效，请重新登录")
        NetworkStatus.testOverride = true
        XCTAssertEqual(unreachable.text(cloud: true), "目前没有网络，请连上网络后再试")
    }

    func testServerErrorsAreNeutralOnlyForTheCloud() throws {
        try signIn(cloud: true)
        XCTAssertEqual(EnterpriseServer.failure(Data("<html>Bad gateway</html>".utf8), response(502)).errorDescription, "拾音云端忙碌中，请稍后再试")
        // 服务器带 kind 的消息照用（服务器那边也是中性的说法，有的不是忙碌）；没有附消息的 413 照实说太大
        let refused = #"{"error": {"kind": "upstream_error", "message": "这场会议没办法用拾音云端整理，可以改用其他整理工具"}}"#
        XCTAssertEqual(EnterpriseServer.failure(Data(refused.utf8), response(502)).errorDescription, "这场会议没办法用拾音云端整理，可以改用其他整理工具")
        XCTAssertEqual(EnterpriseServer.failure(Data("<html>Too large</html>".utf8), response(413)).errorDescription, "内容太大，拾音云端没办法处理")
        let wrongPassword = #"{"error": {"kind": "wrong_password", "message": "密码不对"}}"#
        XCTAssertEqual(EnterpriseServer.failure(Data(wrongPassword.utf8), response(403)).errorDescription, "密码不对")
        XCTAssertEqual(EnterpriseServer.redirected(302).errorDescription, "拾音云端的连接被转到别的网址：所在的网络可能拦截了连接，换一个网络再试。")
        try signIn(cloud: false)
        XCTAssertEqual(EnterpriseServer.failure(Data("<html>Bad gateway</html>".utf8), response(502)).errorDescription, "企业服务器回传错误（HTTP 502）")
    }

    /// 云端整理：没有 kind 的错误、连不上一律忙碌中，种类照旧（匿名统计的分类不变）；服务器带 kind 的消息照用；公司的服务器照原本的写法
    func testCloudSummarizeErrorsAreNeutral() async throws {
        func fail(cloud: Bool, baseURL: String = "https://cloud.test/v1", _ replies: [(Int, String)] = []) async throws -> LLMError {
            try signIn(cloud: cloud)
            StubProtocol.replies = replies.map { (status: $0.0, body: $0.1) }
            StubProtocol.requests = 0
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubProtocol.self]
            let api = OpenAICompatibleAPI(model: "", baseURL: baseURL, key: { "token" }, requiresModel: false, name: cloud ? "拾音云端" : "公司的服务器",
                                          plainServerErrors: true, session: replies.isEmpty ? .shared : URLSession(configuration: configuration))
            do {
                _ = try await api.generateJSON(system: "S", prompt: "P", format: .meetingNotes, images: [], onStart: { _ in })
            } catch let error as LLMError { return error }
            XCTFail("没有丢出错误")
            return .failed("", cause: .unknown)
        }
        let busy = try await fail(cloud: true, [(502, "<html>Bad gateway</html>")])
        guard case .failed(let message, cause: .http502) = busy else { return XCTFail("\(busy)") }
        XCTAssertEqual(message, "拾音云端忙碌中，请稍后再试")
        let refused = try await fail(cloud: true, [(502, #"{"error": {"kind": "upstream_error", "message": "这场会议没办法用拾音云端整理，可以改用其他整理工具"}}"#)])
        XCTAssertEqual(refused.errorDescription, "这场会议没办法用拾音云端整理，可以改用其他整理工具")
        // 没有 kind 的 403（代理挡下的）不是账号的问题、不露出 HTTP 代码；401 是登录失效
        let blocked = try await fail(cloud: true, [(403, "<html>Blocked</html>")])
        guard case .failed(let blockedMessage, _) = blocked else { return XCTFail("\(blocked)") }
        XCTAssertEqual(blockedMessage, "拾音云端忙碌中，请稍后再试")
        let expired = try await fail(cloud: true, [(401, "<html>Unauthorized</html>")])
        guard case .rejected(let expiredMessage) = expired else { return XCTFail("\(expired)") }
        XCTAssertEqual(expiredMessage, "拾音云端的登录已失效，请重新登录")
        let limited = try await fail(cloud: true, [(429, "<html>Too many</html>")])
        guard case .limited(let limitedMessage) = limited else { return XCTFail("\(limited)") }
        XCTAssertEqual(limitedMessage, "拾音云端忙碌中，请稍后再试")
        let tooLarge = try await fail(cloud: true, [(413, #"{"error": {"kind": "too_large", "message": "这场会议太长了"}}"#)])
        XCTAssertEqual(tooLarge.errorDescription, "这场会议太长了")
        let unreachable = try await fail(cloud: true, baseURL: "http://127.0.0.1:1/v1")
        guard case .unreachable(let unreachableMessage) = unreachable else { return XCTFail("\(unreachable)") }
        XCTAssertEqual(unreachableMessage, "拾音云端忙碌中，请稍后再试")
        let company = try await fail(cloud: false, [(502, "<html>Bad gateway</html>")])
        XCTAssertTrue(company.errorDescription?.hasPrefix("公司的服务器 回传 HTTP 502") == true, company.errorDescription ?? "")
    }

    /// 已经登录拾音云端时点公司的加入链接：公司那台连不到用公司的说法（先连 VPN），不是「拾音云端忙碌中」；加入的是云端时照云端的说法
    func testJoiningCompanyWhileSignedInToCloud() throws {
        try signIn(cloud: true)
        let failure = EnterpriseServer.Failure.unreachable("要求逾时")
        XCTAssertEqual(failure.errorDescription, EnterpriseServer.cloudBusy)
        let company = EnterpriseJoin.errorText(failure, joining: URL(string: "https://shiyin.example.com")!)
        XCTAssertTrue(company.hasPrefix("连不到企业服务器"), company)
        XCTAssertEqual(EnterpriseJoin.errorText(failure, joining: CloudService.url), EnterpriseServer.cloudBusy)
    }
}
