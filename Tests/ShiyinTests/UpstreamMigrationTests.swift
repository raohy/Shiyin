import GRDB
import XCTest
@testable import Shiyin

final class UpstreamMigrationTests: XCTestCase {
    func testForkV16UpgradesWithoutLosingMeetingAssistanceOrFolders() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator(sidebarKeys: false)
        try migrator.migrate(queue, upTo: "v16")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO folders (name, created_at) VALUES ('项目', '2026-01-01')")
            try db.execute(sql: """
                INSERT INTO meetings (id, title, meeting_date, source_filename, audio_file, created_at, updated_at, folder)
                VALUES (1, '例会', '2026-01-01', '', '', '2026-01-01', '2026-01-01', '项目')
                """)
            try db.execute(sql: "INSERT INTO meeting_assistance (meeting_id, state) VALUES (1, '{\"summary\":\"保留\"}')")
            try db.execute(sql: "INSERT INTO folder_rules (folder, keywords, created_at) VALUES ('项目', '[\"需求\"]', '2026-01-01')")
            try db.execute(sql: """
                INSERT INTO documents (meeting_id, name, file, kind, pages, created_at)
                VALUES (1, '资料', 'test.pdf', 'pdf', '[]', '2026-01-01')
                """)
        }

        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM meeting_assistance WHERE meeting_id = 1"), "{\"summary\":\"保留\"}")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT f.name FROM meetings m JOIN folders f ON f.id = m.folder_id WHERE m.id = 1"), "项目")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT r.keywords FROM folder_rules r JOIN folders f ON f.id = r.folder_id WHERE f.name = '项目'"), "[\"需求\"]")
            XCTAssertTrue(try db.columns(in: "documents").contains { $0.name == "at" })
            XCTAssertTrue(try db.columns(in: "meetings").contains { $0.name == "notes_template" })
            XCTAssertTrue(try db.columns(in: "notes_versions").contains { $0.name == "template_id" })
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT name FROM documents WHERE meeting_id = 1"), "资料")
        }
        try migrator.migrate(queue) // 再次启动时不能重复执行迁移。
    }
}
