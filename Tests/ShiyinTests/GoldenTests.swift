import XCTest
@testable import Shiyin

/// 核对所有生成的标准答案。Mac fork 的简体输出和额外数据库结构使用专属基准，其他文件仍比对上游的共用基准。
final class GoldenTests: ShiyinTestCase {
    /// expected/ 裡不是 dump-golden 產生的（要用 fake-llm-server.py 另外錄）
    private static let notGenerated: Set<String> = ["llm/mac-requests.jsonl"]

    @MainActor func testExpectedIsUpToDate() throws {
        let golden = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/golden", isDirectory: true)
        let expected = golden.appendingPathComponent("expected", isDirectory: true)
        let macExpected = golden.appendingPathComponent("mac-expected", isDirectory: true)
        MeetingLanguage.testInterface = "zh-Hans"
        defer { MeetingLanguage.testInterface = "zh-Hant" }
        let output = Self.home.appendingPathComponent("golden-\(UUID().uuidString)", isDirectory: true)
        GoldenDump.run(fixtures: golden.appendingPathComponent("fixtures.json").path, output: output.path)

        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("result.json"))) as? [String: Any])
        XCTAssertEqual(result["ok"] as? Bool, true, "dump-golden 失敗：\(result["error"] ?? "")")

        let produced = Self.files(under: output).subtracting(["result.json"])
        let macFiles = Self.files(under: macExpected)
        let committed = Self.files(under: expected).subtracting(Self.notGenerated).union(macFiles)
        XCTAssertEqual(produced.subtracting(committed).sorted(), [], "多出來、還沒提交的檔案")
        XCTAssertEqual(committed.subtracting(produced).sorted(), [], "expected 裡有、現在產生不出來的檔案")
        let changed = produced.intersection(committed).sorted().filter {
            let baseline = (macFiles.contains($0) ? macExpected : expected).appendingPathComponent($0)
            return (try? Data(contentsOf: output.appendingPathComponent($0))) != (try? Data(contentsOf: baseline))
        }
        XCTAssertEqual(changed, [], "标准答案有变化，检查差异后更新 Mac 或共用基准")
    }

    private static func files(under root: URL) -> Set<String> {
        let base = root.standardizedFileURL.path + "/"
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []
        return Set(all.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map { String($0.standardizedFileURL.path.dropFirst(base.count)) }.filter { !$0.hasSuffix(".DS_Store") })
    }
}
