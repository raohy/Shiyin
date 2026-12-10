import GRDB
import XCTest
@testable import Shiyin

final class UpstreamMigrationTests: XCTestCase {
    func testForkV30UpgradesWithoutLosingAssistanceOrFolders() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator(sidebarKeys: false)
        try migrator.migrate(queue, upTo: "v30")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO folders (id, name, created_at) VALUES (3, '项目', '2026-01-01')")
            try db.execute(sql: """
                INSERT INTO meetings (id, title, meeting_date, source_filename, audio_file, created_at, updated_at, folder_id)
                VALUES (1, '例会', '2026-01-01', '', '', '2026-01-01', '2026-01-01', 3)
                """)
            try db.execute(sql: "INSERT INTO meeting_assistance (meeting_id, state) VALUES (1, '{\"summary\":\"保留\"}')")
            try db.execute(sql: "INSERT INTO jobs (meeting_id, kind, status, payload, created_at) VALUES (1, 'transcribe', 'queued', '', '2026-01-01')")
        }
        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT state FROM meeting_assistance WHERE meeting_id = 1"), "{\"summary\":\"保留\"}")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT priority FROM jobs WHERE meeting_id = 1"), 0)
            XCTAssertTrue(try db.tableExists("glossary_groups"))
            XCTAssertTrue(try db.tableExists("meeting_shares"))
            XCTAssertTrue(try db.tableExists("mic_pauses"))
            XCTAssertTrue(try db.tableExists("cloud_links"))
            XCTAssertTrue(try db.columns(in: "meetings").contains { $0.name == "cloud_edited_at" })
            XCTAssertTrue(try db.columns(in: "folders").contains { $0.name == "parent_id" })
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), "v31")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT source_url FROM meetings WHERE id = 1"), "")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT folder_id FROM meetings WHERE id = 1"), 3)
            XCTAssertTrue(try db.columns(in: "meetings").contains { $0.name == "shared_id" })
            XCTAssertTrue(try db.columns(in: "speakers").contains { $0.name == "learn_voice" })
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        try migrator.migrate(queue)
    }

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
