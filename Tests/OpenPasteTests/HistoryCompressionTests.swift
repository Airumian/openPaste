import SQLite3
import XCTest

@testable import OpenPaste

final class HistoryCompressionTests: XCTestCase {
    func testBoundedDecode() throws {
        XCTAssertNil(HistoryCompression.pack(Data(repeating: 1, count: 255)))
        let data = Data(repeating: 42, count: 131072)
        let packed = try XCTUnwrap(HistoryCompression.pack(data))
        XCTAssertEqual(try HistoryCompression.unpack(packed, limit: data.count), data)
        XCTAssertThrowsError(try HistoryCompression.unpack(packed, limit: data.count - 1))
        XCTAssertThrowsError(try HistoryCompression.unpackPaste(Data("bvx2broken".utf8)))
    }

    func testCompressedColdRow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = String(repeating: "Привет 🌎\0", count: 500)
        let last = Clip(kind: .text, text: text, richText: Data(repeating: 7, count: 5000))
        let rows = (0..<ClipDatabase.pageSize).map { Clip(kind: .text, text: "bvx2\($0)") } + [last]
        try ClipDatabase(dir: dir).save(clips: rows, pinboards: [], changed: Set(rows.map(\.id)))
        let db = ClipDatabase(dir: dir)
        let loaded = try db.load().clips
        XCTAssertTrue(loaded.last?.isDeferred == true)
        XCTAssertEqual(try db.matching("ПРИВЕТ", board: nil), [last.id])
        XCTAssertEqual(try db.duplicates(text, board: nil), [last.id])
        XCTAssertEqual(try db.read(loaded), rows)
    }

    func testUpgradeFromVersionOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID().uuidString
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("history.sqlite3").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
            CREATE TABLE clips(id TEXT PRIMARY KEY, kind TEXT, text TEXT, rich_text BLOB,
                image_file TEXT, image_hash TEXT, text_file TEXT, text_length INTEGER,
                app_bundle_id TEXT, date REAL, pinboard_id TEXT, title TEXT);
            CREATE TABLE snapshot(id INTEGER PRIMARY KEY, revision INTEGER, clip_order BLOB, pinboards BLOB);
            INSERT INTO snapshot VALUES(1,1,CAST('["\(id)"]' AS BLOB),CAST('[]' AS BLOB));
            INSERT INTO clips(id,kind,text,rich_text,date)
                VALUES('\(id)','text',hex(zeroblob(1000)),zeroblob(500),0);
            PRAGMA user_version=1;
            """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        for _ in 0..<2 {
            let clip = try XCTUnwrap(ClipDatabase(dir: dir).load().clips.first)
            XCTAssertEqual(clip.text, String(repeating: "0", count: 2000))
            XCTAssertEqual(clip.richText, Data(repeating: 0, count: 500))
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let query = "SELECT 1 FROM clips WHERE text_bytes=2000 AND rtf_bytes=500 AND length(text)<2000"
        XCTAssertEqual(sqlite3_prepare_v2(handle, query, -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
    }
}
