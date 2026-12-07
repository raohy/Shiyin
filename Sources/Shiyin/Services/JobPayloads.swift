import Foundation

/// 工作的 payload（jobs.payload 的 JSON）
struct RevisePayload: Codable {
    var answers: [ReviewAnswer]
}

/// 整理工作的 payload：draft 是用实时逐字稿整理草稿（design §21.3）；people 是只补上每个人的重点，其他段落不动（design §66）；
/// review 是再找不确定的地方，只加待确认（design §88）
struct SummarizePayload: Codable {
    var draft = false
    var people = false
    var review = false

    init(draft: Bool = false, people: Bool = false, review: Bool = false) { (self.draft, self.people, self.review) = (draft, people, review) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        draft = (try? c.decode(Bool.self, forKey: .draft)) ?? false
        people = (try? c.decode(Bool.self, forKey: .people)) ?? false
        review = (try? c.decode(Bool.self, forKey: .review)) ?? false
    }

    /// people、review 是 false 时不写：草稿的 payload 跟以前一字不差
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(draft, forKey: .draft)
        if people { try c.encode(true, forKey: .people) }
        if review { try c.encode(true, forKey: .review) }
    }

    private enum CodingKeys: String, CodingKey { case draft, people, review }
}

/// 转录工作的 payload（design §35.3）：until 是只转录到第几秒（没人说话太久而自动停止的录音）；
/// remoteId 是企业服务器上还没拿到结果的工作（design §36.3），app 重开时接着传、接着等
struct TranscribePayload: Codable {
    var until: Double?
    var remoteId: String?
}
