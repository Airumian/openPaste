import Foundation
import SQLite3

// Confined to ClipStore.io after the synchronous initial load.
final class ClipDatabase: @unchecked Sendable {
    static let pageSize = 32
    private let dir: URL
    private final class CachedClip {
        let clip: Clip
        init(_ clip: Clip) { self.clip = clip }
    }
    private let cache = NSCache<NSUUID, CachedClip>()
    private static let columns = """
        id, kind, text, rich_text, image_file, image_hash, text_file,
        text_length, app_bundle_id, date, pinboard_id, title, text_bytes, rtf_bytes
        """

    private var connection: OpaquePointer?
    private var revision: Int64?
    private var clipOrder: [UUID] = []
    private var legacyFiles: [URL] = []
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(dir: URL) {
        self.dir = dir
        cache.countLimit = Self.pageSize * 6
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    deinit { sqlite3_close(connection) }

    private var url: URL { dir.appendingPathComponent("history.sqlite3") }

    func load() throws -> (clips: [Clip], pinboards: [Pinboard], needsImport: Bool) {
        if FileManager.default.fileExists(atPath: url.path) {
            let db = try connect()
            let loaded: ([Clip], [Pinboard])? = try db.transaction("BEGIN") {
                switch try db.version() {
                case 0: return nil
                case 1:
                    try Self.upgrade(db)
                    fallthrough
                case 2:
                    let snapshot = try db.statement(
                        "SELECT revision, clip_order, pinboards FROM snapshot")
                    guard try snapshot.next() else { throw StorageError.invalidSnapshot }
                    revision = snapshot.integer(0)

                    var byID: [UUID: Clip] = [:]
                    let rows = try db.statement(
                        """
                        SELECT id, kind, NULL, NULL, image_file, image_hash, text_file,
                               text_length, app_bundle_id, date, pinboard_id, title, NULL, NULL FROM clips
                        """)
                    while try rows.next() {
                        let clip = try rows.clip()
                        byID[clip.id] = clip
                    }
                    clipOrder = try decoder.decode([UUID].self, from: snapshot.blob(1) ?? Data())
                    var clips = try clipOrder.map {
                        guard let clip = byID.removeValue(forKey: $0) else {
                            throw StorageError.invalidSnapshot
                        }
                        return clip
                    }
                    guard byID.isEmpty else { throw StorageError.invalidSnapshot }
                    let first = try read(Array(clips.prefix(Self.pageSize)))
                    clips.replaceSubrange(0..<first.count, with: first)
                    let pinboards = try decoder.decode(
                        [Pinboard].self, from: snapshot.blob(2) ?? Data())
                    return (clips, pinboards)
                default: throw StorageError.unsupportedVersion
                }
            }
            if let loaded { return (loaded.0, loaded.1, false) }
        }
        let clips: [Clip] = try readLegacy("history.json")
        let pinboards: [Pinboard] = try readLegacy("pinboards.json")
        return (clips, pinboards, !legacyFiles.isEmpty)
    }

    // Runs inside the load transaction. A failure (including an invalid snapshot) rolls back
    // both the schema and the repacked payloads. Version 1 builds reject the new format.
    private static func upgrade(_ db: OpaquePointer) throws {
        try db.exec("""
            ALTER TABLE clips ADD COLUMN text_bytes INTEGER;
            ALTER TABLE clips ADD COLUMN rtf_bytes INTEGER;
            PRAGMA user_version = 2;
            """)
        let candidates = try db.statement("""
            SELECT id FROM clips WHERE length(CAST(text AS BLOB)) >= \(HistoryCompression.minimumBytes)
                OR length(rich_text) >= \(HistoryCompression.minimumBytes)
            """)
        var ids = [String]()
        while try candidates.next() {
            if let id = candidates.text(0) { ids.append(id) }
        }
        let source = try db.statement("SELECT text, rich_text FROM clips WHERE id = ?")
        let update = try db.statement("""
            UPDATE clips SET text = ?, rich_text = ?, text_bytes = ?, rtf_bytes = ? WHERE id = ?
            """)
        for id in ids {
            try autoreleasepool {
                try source.bind(id, at: 1)
                guard try source.next() else { throw StorageError.invalidSnapshot }
                let text = source.text(0)
                let rich = source.blob(1)
                try source.check(sqlite3_reset(source.handle))
                try update.bindContent(text, rich, start: 1, sizes: 3)
                try update.bind(id, at: 5)
                try update.run()
            }
        }
    }

    // All reads after load run on the same queue as writes. Only payloads are cached.
    func read(_ rows: [Clip]) throws -> [Clip] {
        var found: [UUID: Clip] = [:]
        let missing = rows.filter { row in
            guard row.isDeferred else { return false }
            found[row.id] = cache.object(forKey: row.id as NSUUID)?.clip
            return found[row.id] == nil
        }
        for offset in stride(from: 0, to: missing.count, by: Self.pageSize) {
            let page = missing[offset..<min(offset + Self.pageSize, missing.count)]
            let parameters = Array(repeating: "?", count: page.count).joined(separator: ",")
            let query = try connect().statement(
                "SELECT \(Self.columns) FROM clips WHERE id IN (\(parameters))")
            for (index, row) in page.enumerated() {
                try query.bind(row.id.uuidString, at: Int32(index + 1))
            }
            while try query.next() {
                let clip = try query.clip()
                found[clip.id] = clip
                cache.setObject(CachedClip(clip), forKey: clip.id as NSUUID,
                    cost: (clip.text?.utf8.count ?? 0) + (clip.richText?.count ?? 0))
            }
        }
        return try rows.map { row in
            guard row.isDeferred else { return row }
            guard let clip = found[row.id],
                  !clip.isDeferred else { throw StorageError.invalidSnapshot }
            return clip
        }
    }

    // Ranking uses only a page of text. Keep RTF and the scrolling cache untouched.
    func suggestionPage(_ rows: [Clip]) throws -> [Clip] {
        let missing = rows.filter(\.isDeferred)
        guard !missing.isEmpty else { return rows }
        let parameters = Array(repeating: "?", count: missing.count).joined(separator: ",")
        let query = try connect().statement(
            "SELECT id, text, text_bytes FROM clips WHERE id IN (\(parameters))")
        for (index, row) in missing.enumerated() {
            try query.bind(row.id.uuidString, at: Int32(index + 1))
        }
        var values = [UUID: String]()
        while try query.next() {
            if let id = query.text(0).flatMap(UUID.init(uuidString:)) {
                values[id] = try query.decodedText(1, size: 2)
            }
        }
        return rows.compactMap { clip in
            guard clip.isDeferred else { return clip }
            guard let text = values[clip.id] else { return nil }  // removed during ranking
            var candidate = clip
            candidate.text = text
            return candidate
        }
    }

    // Stream text without loading rich text or populating the scroll cache. Swift's localized
    // comparison preserves Unicode case matching (SQLite NOCASE only handles ASCII).
    func matching(_ query: String, board: UUID?) throws -> Set<UUID> {
        let rows = try connect().statement(
            "SELECT id, text, text_bytes FROM clips WHERE pinboard_id IS ? AND text IS NOT NULL")
        try rows.bind(board?.uuidString, at: 1)
        var ids = Set<UUID>()
        while try rows.next() {
            if try rows.decodedText(1, size: 2)?.localizedCaseInsensitiveContains(query) == true,
                let id = rows.text(0).flatMap(UUID.init(uuidString:)) {
                ids.insert(id)
            }
        }
        return ids
    }

    func duplicates(_ text: String, board: UUID?) throws -> Set<UUID> {
        // Compressed bytes can differ between OS versions. Compare decoded candidates of
        // the right UTF-8 length, without decompressing unrelated history on every copy.
        let rows = try connect().statement("""
            SELECT id, text, text_bytes FROM clips WHERE pinboard_id IS ? AND text_file IS NULL
                AND ((text_bytes IS NULL AND text = ?) OR text_bytes = ?)
            """)
        try rows.bind(board?.uuidString, at: 1)
        try rows.bind(text, at: 2)
        try rows.check(sqlite3_bind_int64(rows.handle, 3, Int64(text.utf8.count)))
        var ids = Set<UUID>()
        while try rows.next() {
            if try rows.decodedText(1, size: 2) == text,
                let id = rows.text(0).flatMap(UUID.init(uuidString:)) { ids.insert(id) }
        }
        return ids
    }

    // History and pinboards share SQLite pages. Exclude reusable pages and apportion
    // the rest by stored payload bytes, including the IDs in the order and primary key.
    func historyBytes(hasPins: Bool) throws -> Int64 {
        guard revision != nil else { return 0 }
        let db = try connect()
        let pages = try db.statement(
            """
            SELECT (page_count - freelist_count) * page_size
            FROM pragma_page_count, pragma_freelist_count, pragma_page_size
            """)
        guard try pages.next() else { throw StorageError.invalidSnapshot }
        let used = pages.integer(0)
        guard hasPins else { return used }
        let shares = try db.statement(
            """
            WITH sizes AS (
                SELECT pinboard_id, 3 * length(id) + length(kind) + 8
                    + ifnull(length(CAST(text AS BLOB)), 0) + ifnull(length(rich_text), 0)
                    + ifnull(length(image_file), 0) + ifnull(length(image_hash), 0)
                    + ifnull(length(text_file), 0) + ifnull(length(app_bundle_id), 0)
                    + ifnull(length(pinboard_id), 0) + ifnull(length(CAST(title AS BLOB)), 0)
                    AS bytes FROM clips
            )
            SELECT total(bytes) FILTER (WHERE pinboard_id IS NULL),
                   total(bytes) + (SELECT length(pinboards) FROM snapshot)
            FROM sizes
            """)
        guard try shares.next() else { throw StorageError.invalidSnapshot }
        return Int64(Double(used) * Double(shares.integer(0)) / Double(max(1, shares.integer(1))))
    }

    // Called on ClipStore's serial I/O queue after the initial load.
    func save(clips: [Clip], pinboards: [Pinboard], changed: Set<UUID>) throws {
        let db = try connect()
        let newOrder = clips.map(\.id)
        let newIDs = Set(newOrder)
        guard newIDs.count == newOrder.count else { throw StorageError.invalidSnapshot }
        let nextRevision = (revision ?? 0) + 1
        try db.transaction("BEGIN IMMEDIATE") {
            switch try db.version() {
            case 0:
                guard revision == nil else { throw StorageError.changedOnDisk }
                try db.exec(
                    """
                    CREATE TABLE clips (
                        id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, text TEXT,
                        rich_text BLOB, image_file TEXT, image_hash TEXT, text_file TEXT,
                        text_length INTEGER, app_bundle_id TEXT, date REAL NOT NULL,
                        pinboard_id TEXT, title TEXT,
                        text_bytes INTEGER, rtf_bytes INTEGER
                    );
                    CREATE TABLE snapshot (
                        id INTEGER PRIMARY KEY CHECK (id = 1), revision INTEGER NOT NULL,
                        clip_order BLOB NOT NULL, pinboards BLOB NOT NULL
                    );
                    PRAGMA user_version = 2;
                    """)
            case 2:
                let current = try db.statement("SELECT revision FROM snapshot")
                guard let revision, try current.next(), current.integer(0) == revision else {
                    throw StorageError.changedOnDisk
                }
            default: throw StorageError.unsupportedVersion
            }

            let delete = try db.statement("DELETE FROM clips WHERE id = ?")
            for id in clipOrder where !newIDs.contains(id) {
                try delete.bind(id.uuidString, at: 1)
                try delete.run()
            }
            let put = try db.statement(
                """
                REPLACE INTO clips (\(Self.columns))
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for clip in clips where revision == nil || changed.contains(clip.id) {
                guard !clip.isDeferred else { throw StorageError.invalidSnapshot }
                try put.bind(clip)
                try put.run()
            }

            let snapshot = try db.statement(
                """
                INSERT INTO snapshot (id, revision, clip_order, pinboards) VALUES (1, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET revision = excluded.revision,
                    clip_order = IFNULL(?, clip_order), pinboards = excluded.pinboards
                """)
            let order =
                revision == nil || clipOrder != newOrder ? try encoder.encode(newOrder) : nil
            try snapshot.check(sqlite3_bind_int64(snapshot.handle, 1, nextRevision))
            try snapshot.bind(order ?? Data(), at: 2)
            try snapshot.bind(try encoder.encode(pinboards), at: 3)
            try snapshot.bind(order, at: 4)
            try snapshot.run()
        }
        for id in changed { cache.removeObject(forKey: id as NSUUID) }
        for id in clipOrder where !newIDs.contains(id) { cache.removeObject(forKey: id as NSUUID) }
        revision = nextRevision
        clipOrder = newOrder
        legacyFiles.removeAll { file in
            do {
                try FileManager.default.removeItem(at: file)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch {
                return false
            }
        }
    }

    private func readLegacy<Value: Decodable>(_ name: String) throws -> [Value] {
        let file = dir.appendingPathComponent(name)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let values = try decoder.decode([Value].self, from: data)
        legacyFiles.append(file)
        return values
    }

    private func connect() throws -> OpaquePointer {
        if let connection { return connection }
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        do {
            guard result == SQLITE_OK, let handle else { throw StorageError.sqlite(handle, result) }
            try handle.exec("PRAGMA secure_delete = ON")
            connection = handle
            return handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    fileprivate enum StorageError: LocalizedError {
        case message(String)
        case invalidSnapshot, unsupportedVersion, changedOnDisk

        static func sqlite(_ db: OpaquePointer?, _ code: Int32) -> Self {
            let message = db.flatMap(sqlite3_errmsg) ?? sqlite3_errstr(code)
            return .message(message.map { String(cString: $0) } ?? "SQLite error \(code)")
        }

        var errorDescription: String? {
            switch self {
            case .message(let message): return message
            case .invalidSnapshot: return "Нарушена целостность истории OpenPaste."
            case .unsupportedVersion: return "Эта история создана несовместимой версией OpenPaste."
            case .changedOnDisk: return "История изменилась на диске. Перезапустите OpenPaste."
            }
        }
    }

    fileprivate final class Statement {
        let handle: OpaquePointer
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(_ db: OpaquePointer, _ sql: String) throws {
            var statement: OpaquePointer?
            let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
            guard result == SQLITE_OK, let statement else { throw StorageError.sqlite(db, result) }
            handle = statement
        }

        deinit { sqlite3_finalize(handle) }

        func check(_ result: Int32, expected: Int32 = SQLITE_OK) throws {
            guard result == expected else {
                throw StorageError.sqlite(sqlite3_db_handle(handle), result)
            }
        }

        func next() throws -> Bool {
            let result = sqlite3_step(handle)
            if result == SQLITE_ROW { return true }
            try check(result, expected: SQLITE_DONE)
            return false
        }

        func run() throws {
            try check(sqlite3_step(handle), expected: SQLITE_DONE)
            try check(sqlite3_reset(handle))
        }

        func bind(_ value: String?, at index: Int32) throws {
            guard let value else { return try check(sqlite3_bind_null(handle, index)) }
            try value.withCString {
                try check(
                    sqlite3_bind_text64(
                        handle, index, $0, UInt64(value.utf8.count), Self.transient,
                        UInt8(SQLITE_UTF8)))
            }
        }

        func bind(_ value: Data?, at index: Int32) throws {
            guard let value else { return try check(sqlite3_bind_null(handle, index)) }
            if value.isEmpty {
                try check(sqlite3_bind_zeroblob(handle, index, 0))
            } else {
                try value.withUnsafeBytes {
                    try check(
                        sqlite3_bind_blob64(
                            handle, index, $0.baseAddress, UInt64($0.count), Self.transient))
                }
            }
        }

        // A NULL size denotes an uncompressed field, even when the original starts with "bvx".
        func bindContent(_ text: String?, _ rich: Data?, start: Int32, sizes: Int32) throws {
            if let text, text.utf8.count >= HistoryCompression.minimumBytes,
                let packed = HistoryCompression.pack(Data(text.utf8)) {
                try bind(packed, at: start)
                try check(sqlite3_bind_int64(handle, sizes, Int64(text.utf8.count)))
            } else {
                try bind(text, at: start)
                try check(sqlite3_bind_null(handle, sizes))
            }
            if let rich, let packed = HistoryCompression.pack(rich) {
                try bind(packed, at: start + 1)
                try check(sqlite3_bind_int64(handle, sizes + 1, Int64(rich.count)))
            } else {
                try bind(rich, at: start + 1)
                try check(sqlite3_bind_null(handle, sizes + 1))
            }
        }

        func decodedText(_ column: Int32, size: Int32) throws -> String? {
            guard sqlite3_column_type(handle, size) != SQLITE_NULL else { return text(column) }
            guard let data = try decodedBytes(column, size: size),
                let value = String(data: data, encoding: .utf8) else { throw StorageError.invalidSnapshot }
            return value
        }

        private func decodedBytes(_ column: Int32, size: Int32) throws -> Data? {
            let bytes = blob(column)
            guard sqlite3_column_type(handle, size) != SQLITE_NULL else { return bytes }
            let count = Int(integer(size))
            guard count > 0, let bytes else { throw StorageError.invalidSnapshot }
            let data = try HistoryCompression.unpack(bytes, limit: count)
            guard data.count == count else { throw StorageError.invalidSnapshot }
            return data
        }

        func bind(_ clip: Clip) throws {
            try bind(clip.id.uuidString, at: 1)
            try bind(clip.kind.rawValue, at: 2)
            try bindContent(clip.text, clip.richText, start: 3, sizes: 13)
            try bind(clip.imageFile, at: 5)
            try bind(clip.imageHash, at: 6)
            try bind(clip.textFile, at: 7)
            if let length = clip.textLength {
                try check(sqlite3_bind_int64(handle, 8, Int64(length)))
            } else {
                try check(sqlite3_bind_null(handle, 8))
            }
            try bind(clip.appBundleID, at: 9)
            try check(sqlite3_bind_double(handle, 10, clip.date.timeIntervalSinceReferenceDate))
            try bind(clip.pinboardID?.uuidString, at: 11)
            try bind(clip.title, at: 12)
        }

        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }

        func blob(_ column: Int32) -> Data? {
            guard sqlite3_column_type(handle, column) != SQLITE_NULL else { return nil }
            guard let bytes = sqlite3_column_blob(handle, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(handle, column)))
        }

        func text(_ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(handle, column) else { return nil }
            return String(
                decoding: UnsafeBufferPointer(
                    start: bytes, count: Int(sqlite3_column_bytes(handle, column))),
                as: UTF8.self)
        }

        func clip() throws -> Clip {
            guard let id = text(0).flatMap(UUID.init(uuidString:)),
                let kind = text(1).flatMap(Clip.Kind.init(rawValue:))
            else { throw StorageError.invalidSnapshot }
            let board = text(10)
            let boardID = board.flatMap(UUID.init(uuidString:))
            guard board == nil || boardID != nil else { throw StorageError.invalidSnapshot }
            return Clip(
                id: id, kind: kind, text: try decodedText(2, size: 12),
                richText: try decodedBytes(3, size: 13), imageFile: text(4),
                imageHash: text(5), textFile: text(6),
                textLength: sqlite3_column_type(handle, 7) == SQLITE_NULL ? nil : Int(integer(7)),
                appBundleID: text(8),
                date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(handle, 9)),
                pinboardID: boardID, title: text(11))
        }
    }
}

extension OpaquePointer {
    fileprivate func statement(_ sql: String) throws -> ClipDatabase.Statement {
        try ClipDatabase.Statement(self, sql)
    }

    fileprivate func exec(_ sql: String) throws {
        let result = sqlite3_exec(self, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw ClipDatabase.StorageError.sqlite(self, result) }
    }

    fileprivate func version() throws -> Int64 {
        let query = try statement("PRAGMA user_version")
        guard try query.next() else { throw ClipDatabase.StorageError.invalidSnapshot }
        return query.integer(0)
    }

    fileprivate func transaction<Value>(_ begin: String, _ body: () throws -> Value) throws -> Value
    {
        try exec(begin)
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}
