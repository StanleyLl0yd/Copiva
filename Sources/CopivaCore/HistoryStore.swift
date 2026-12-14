import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct TextClip: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let text: String
    public let copiedAt: Date
    public let isPinned: Bool
    public let kind: ClipKind

    init(id: Int64, text: String, copiedAt: Date, isPinned: Bool = false, kind: ClipKind = .text) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
        self.isPinned = isPinned
        self.kind = kind
    }
}

public enum HistoryError: Error, Equatable, Sendable {
    case invalidLocation
    case storageUnavailable
    case invalidText
    case invalidPayload
    case clipUnavailable
    case invalidTimestamp
    case invalidLimit
    case invalidQuery
    case unrecognizedDatabase
    case unsupportedSchema(Int64)
    case closed
    case database(Int32)
}

/// Owns a database in a directory dedicated to Copiva history.
public actor HistoryStore {
    public static let maximumTextBytes = 256 * 1024
    public static let maximumHistoryCount = 10_000
    public static let maximumResultCount = 200
    public static let maximumOrdinaryBytes = 256 * 1024 * 1024

    private let connection: HistoryConnection
    private let ordinaryByteLimit: Int
    public private(set) var historyLimit: Int

    public init(directory: URL, limit: Int = 500,
                ordinaryByteLimit: Int = HistoryStore.maximumOrdinaryBytes) throws {
        guard (1...Self.maximumHistoryCount).contains(limit),
              (1...Self.maximumOrdinaryBytes).contains(ordinaryByteLimit) else {
            throw HistoryError.invalidLimit
        }
        guard directory.isFileURL, !directory.path.utf8.contains(0) else {
            throw HistoryError.invalidLocation
        }
        let manager = FileManager.default
        let url = directory.appendingPathComponent("history.sqlite3")
        do {
            if let existing = try? manager.attributesOfItem(atPath: directory.path),
               existing[.type] as? FileAttributeType != .typeDirectory {
                throw HistoryError.invalidLocation
            }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let attributes = try manager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw HistoryError.invalidLocation
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if let attributes = try? manager.attributesOfItem(atPath: url.path),
               attributes[.type] as? FileAttributeType != .typeRegular {
                throw HistoryError.invalidLocation
            }
        } catch let error as HistoryError {
            throw error
        } catch {
            throw HistoryError.storageUnavailable
        }
        // Use POSIX canonicalization: Foundation can retain convenience aliases such as /var.
        guard let resolved = realpath(directory.path, nil) else {
            throw HistoryError.storageUnavailable
        }
        let physicalPath = String(cString: resolved) + "/history.sqlite3"
        free(resolved)
        let connection = try HistoryConnection(path: physicalPath)
        do {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw HistoryError.storageUnavailable
        }
        try connection.initializeSchema()
        self.connection = connection
        self.historyLimit = limit
        self.ordinaryByteLimit = ordinaryByteLimit
    }

    public func record(_ text: String, copiedAt: Date = Date()) throws -> TextClip {
        try record(ClipPayload(text: text), copiedAt: copiedAt)
    }

    public func record(_ payload: ClipPayload, copiedAt: Date = Date()) throws -> TextClip {
        let text = payload.searchText
        guard !text.isEmpty, text.utf8.count <= Self.maximumTextBytes else {
            throw HistoryError.invalidText
        }
        let timestamp = copiedAt.timeIntervalSince1970
        guard timestamp.isFinite else {
            throw HistoryError.invalidTimestamp
        }
        let encoded: Data? = try payload.isPlainTextOnly ? nil : payload.encoded()
        guard text.utf8.count + (encoded?.count ?? 0) <= ordinaryByteLimit else {
            throw HistoryError.invalidPayload
        }
        return try connection.transaction {
            let id = try connection.statement(
                "INSERT INTO clips(text, copied_at, kind, payload) VALUES (?, ?, ?, ?)") { statement, database in
                try HistoryConnection.bind(text, to: 1, in: statement)
                try HistoryConnection.check(sqlite3_bind_double(
                    statement, 2, timestamp))
                try HistoryConnection.check(sqlite3_bind_int(statement, 3, Int32(payload.kind.rawValue)))
                if let encoded {
                    try HistoryConnection.bind(encoded, to: 4, in: statement)
                } else {
                    try HistoryConnection.check(sqlite3_bind_null(statement, 4))
                }
                try HistoryConnection.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                return sqlite3_last_insert_rowid(database)
            }
            try connection.prune(to: historyLimit, bytes: ordinaryByteLimit)
            return TextClip(id: id, text: text, copiedAt: Date(timeIntervalSince1970: timestamp),
                            kind: payload.kind)
        }
    }

    /// Searches word prefixes, treating user text as words rather than FTS operators.
    public func search(_ query: String = "", limit: Int = 100,
                       pinned: Bool? = nil, offset: Int = 0) throws -> [TextClip] {
        guard (1...Self.maximumResultCount).contains(limit), offset >= 0 else {
            throw HistoryError.invalidLimit
        }
        guard query.utf8.count <= 512 else { throw HistoryError.invalidQuery }
        let words = query.split { !$0.isLetter && !$0.isNumber }
        guard words.count <= 32 else { throw HistoryError.invalidQuery }
        if words.isEmpty && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return []
        }
        let hasQuery = !words.isEmpty
        let scope = pinned.map { $0 ? "clips.pinned = 1" : "clips.pinned = 0" } ?? "1"
        let sql = hasQuery
            ? """
              SELECT clips.id, clips.text, clips.copied_at, clips.pinned, clips.kind FROM clips
              JOIN clips_fts ON clips_fts.rowid = clips.id
              WHERE clips_fts MATCH ? AND \(scope)
              ORDER BY clips.pinned DESC, clips.id DESC LIMIT ? OFFSET ?
              """
            : """
              SELECT id, text, copied_at, pinned, kind FROM clips WHERE \(scope)
              ORDER BY pinned DESC, id DESC LIMIT ? OFFSET ?
              """
        return try connection.statement(sql) { statement, _ in
            if hasQuery {
                let literal = words.map { "\"\($0)\"*" }.joined(separator: " AND ")
                try HistoryConnection.bind(literal, to: 1, in: statement)
            }
            try HistoryConnection.check(sqlite3_bind_int(
                statement, hasQuery ? 2 : 1, Int32(limit)))
            try HistoryConnection.check(sqlite3_bind_int64(
                statement, hasQuery ? 3 : 2, Int64(offset)))
            var clips: [TextClip] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return clips }
                try HistoryConnection.check(result, expecting: SQLITE_ROW)
                // Inspect storage classes before column accessors can convert their values.
                let timestampType = sqlite3_column_type(statement, 2)
                guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                      sqlite3_column_type(statement, 1) == SQLITE_TEXT,
                      timestampType == SQLITE_FLOAT || timestampType == SQLITE_INTEGER else {
                    throw HistoryError.unrecognizedDatabase
                }
                let id = sqlite3_column_int64(statement, 0)
                let timestamp = sqlite3_column_double(statement, 2)
                guard id > 0, timestamp.isFinite else {
                    throw HistoryError.unrecognizedDatabase
                }
                let size = Int(sqlite3_column_bytes(statement, 1))
                guard size > 0, size <= Self.maximumTextBytes,
                      let bytes = sqlite3_column_text(statement, 1),
                      let text = String(bytes: UnsafeBufferPointer(
                        start: bytes, count: size),
                                        encoding: .utf8) else {
                    throw HistoryError.invalidText
                }
                let pinned = sqlite3_column_int64(statement, 3)
                guard sqlite3_column_type(statement, 3) == SQLITE_INTEGER,
                      pinned == 0 || pinned == 1 else {
                    throw HistoryError.unrecognizedDatabase
                }
                guard sqlite3_column_type(statement, 4) == SQLITE_INTEGER,
                      let kind = ClipKind(rawValue: Int(sqlite3_column_int64(statement, 4))) else {
                    throw HistoryError.unrecognizedDatabase
                }
                clips.append(TextClip(
                    id: id, text: text,
                    copiedAt: Date(timeIntervalSince1970: timestamp), isPinned: pinned == 1, kind: kind))
            }
        }
    }

    /// Large representations are loaded only for a specifically selected clip.
    public func payload(for clip: TextClip) throws -> ClipPayload {
        try connection.statement("SELECT text, kind, payload FROM clips WHERE id = ?") { statement, _ in
            try HistoryConnection.check(sqlite3_bind_int64(statement, 1, clip.id))
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { throw HistoryError.clipUnavailable }
            try HistoryConnection.check(result, expecting: SQLITE_ROW)
            guard sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER,
                  sqlite3_column_int64(statement, 1) == Int64(clip.kind.rawValue),
                  sqlite3_column_bytes(statement, 0) == Int32(clip.text.utf8.count),
                  let bytes = sqlite3_column_text(statement, 0),
                  Data(bytes: bytes, count: clip.text.utf8.count) == Data(clip.text.utf8) else {
                throw HistoryError.invalidPayload
            }
            if sqlite3_column_type(statement, 2) == SQLITE_NULL {
                guard clip.kind == .text else { throw HistoryError.invalidPayload }
                return try ClipPayload(text: clip.text)
            }
            guard sqlite3_column_type(statement, 2) == SQLITE_BLOB else {
                throw HistoryError.invalidPayload
            }
            let count = Int(sqlite3_column_bytes(statement, 2))
            guard count > 0, count <= ClipPayload.maximumEncodedBytes,
                  let bytes = sqlite3_column_blob(statement, 2) else {
                throw HistoryError.invalidPayload
            }
            let payload = try ClipPayload(encoded: Data(bytes: bytes, count: count))
            guard payload.kind == clip.kind,
                  Data(payload.searchText.utf8) == Data(clip.text.utf8) else {
                throw HistoryError.invalidPayload
            }
            return payload
        }
    }

    public func searchSections(_ query: String, pinnedLimit: Int, pinnedOffset: Int)
        throws -> (pinned: [TextClip], ordinary: [TextClip]) {
        (try search(query, limit: pinnedLimit, pinned: true, offset: pinnedOffset),
         try search(query, pinned: false))
    }

    @discardableResult
    public func setPinned(id: Int64, pinned: Bool) throws -> Bool {
        try connection.transaction {
            let changed = try connection.statement(
                "UPDATE clips SET pinned = ? WHERE id = ? AND pinned != ?") { statement, database in
                let value: Int32 = pinned ? 1 : 0
                try HistoryConnection.check(sqlite3_bind_int(statement, 1, value))
                try HistoryConnection.check(sqlite3_bind_int64(statement, 2, id))
                try HistoryConnection.check(sqlite3_bind_int(statement, 3, value))
                try HistoryConnection.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                return sqlite3_changes(database) > 0
            }
            if changed && !pinned { try connection.prune(to: historyLimit, bytes: ordinaryByteLimit) }
            return changed
        }
    }

    public func setLimit(_ limit: Int) throws {
        guard (1...Self.maximumHistoryCount).contains(limit) else {
            throw HistoryError.invalidLimit
        }
        try connection.transaction { try connection.prune(to: limit, bytes: ordinaryByteLimit) }
        historyLimit = limit
    }

    @discardableResult
    public func remove(id: Int64) throws -> Bool {
        try connection.transaction {
            try connection.statement("DELETE FROM clips WHERE id = ?") { statement, database in
                try HistoryConnection.check(sqlite3_bind_int64(statement, 1, id))
                try HistoryConnection.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                return sqlite3_changes(database) > 0
            }
        }
    }

    public func clearOrdinaryHistory() throws {
        try connection.transaction {
            try connection.statement("DELETE FROM clips WHERE pinned = 0") { statement, _ in
                try HistoryConnection.check(sqlite3_step(statement), expecting: SQLITE_DONE)
            }
        }
    }

    public func close() { connection.close() }
}

// The actor exclusively owns this connection; this object also closes failed initializations.
private final class HistoryConnection {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(path, &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw HistoryError.database(result)
        }
        handle = database
        sqlite3_busy_timeout(database, 5_000)
        // Limit SQLite's own materialization of malformed oversized rows.
        sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 9 * 1024 * 1024)
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    static func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        guard result == expected else { throw HistoryError.database(result) }
    }

    func statement<T>(_ sql: String, _ body: (OpaquePointer, OpaquePointer) throws -> T) throws -> T {
        guard let handle else { throw HistoryError.closed }
        var prepared: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &prepared, nil)
        guard result == SQLITE_OK, let prepared else {
            if let prepared { sqlite3_finalize(prepared) }
            throw HistoryError.database(result)
        }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared, handle)
    }

    static func bind(_ text: String, to index: Int32, in statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = text.utf8CString.withUnsafeBufferPointer { bytes in
            sqlite3_bind_text(statement, index, bytes.baseAddress, Int32(bytes.count - 1), transient)
        }
        try check(result)
    }

    static func bind(_ data: Data, to index: Int32, in statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let result = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
        }
        try check(result)
    }

    private func execute(_ sql: String) throws {
        guard let handle else { throw HistoryError.closed }
        try Self.check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    private func integer(_ sql: String) throws -> Int64 {
        try statement(sql) { statement, _ in
            try Self.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            do { try execute("ROLLBACK") }
            catch { close() }
            throw error
        }
    }

    func prune(to limit: Int, bytes: Int) throws {
        try statement("""
            DELETE FROM clips WHERE pinned = 0 AND id NOT IN (
                SELECT id FROM (
                    SELECT id, sum(length(CAST(text AS BLOB)) + coalesce(length(payload), 0))
                        OVER (ORDER BY id DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS bytes
                    FROM clips WHERE pinned = 0 ORDER BY id DESC LIMIT ?
                ) WHERE bytes <= ?)
            """) { statement, _ in
            try Self.check(sqlite3_bind_int(statement, 1, Int32(limit)))
            try Self.check(sqlite3_bind_int64(statement, 2, Int64(bytes)))
            try Self.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
    }

    func initializeSchema() throws {
        let version = try integer("PRAGMA user_version")
        guard (0...3).contains(version) else {
            throw HistoryError.unsupportedSchema(version)
        }
        let application = try integer("PRAGMA application_id")
        if version == 0 {
            let objects = try integer(
                "SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'")
            guard objects == 0, application == 0 else {
                throw HistoryError.unrecognizedDatabase
            }
        } else {
            guard application == 0x43505641 else { throw HistoryError.unrecognizedDatabase }
            let objects = try integer("""
                SELECT count(*) FROM sqlite_master
                WHERE (type = 'table' AND name IN ('clips', 'clips_fts'))
                   OR (type = 'trigger' AND name IN ('clips_insert', 'clips_delete'))
                """)
            guard objects == 4 else { throw HistoryError.unrecognizedDatabase }
            try statement("SELECT id, text, copied_at FROM clips LIMIT 0") { _, _ in }
            try statement("SELECT rowid FROM clips_fts LIMIT 0") { _, _ in }
            if version >= 2 {
                try statement("SELECT pinned FROM clips LIMIT 0") { _, _ in }
            }
            if version == 3 {
                try statement("SELECT kind, payload FROM clips LIMIT 0") { _, _ in }
            }
        }
        let mode = try statement("PRAGMA journal_mode=WAL") { statement, _ in
            try Self.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_text(statement, 0).map { String(cString: $0) }
        }
        guard mode == "wal" else { throw HistoryError.storageUnavailable }
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA secure_delete=ON")
        if version == 0 {
            try transaction {
                try execute("""
                    CREATE TABLE clips (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        text TEXT NOT NULL,
                        copied_at REAL NOT NULL,
                        pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0, 1)),
                        kind INTEGER NOT NULL DEFAULT 0 CHECK(kind IN (0, 1, 2)),
                        payload BLOB
                    );
                    CREATE INDEX clips_pinned_id ON clips(pinned, id);
                    CREATE VIRTUAL TABLE clips_fts USING fts5(
                        text, content='clips', content_rowid='id',
                        tokenize='unicode61 remove_diacritics 2'
                    );
                    CREATE TRIGGER clips_insert AFTER INSERT ON clips BEGIN
                        INSERT INTO clips_fts(rowid, text) VALUES (new.id, new.text);
                    END;
                    CREATE TRIGGER clips_delete AFTER DELETE ON clips BEGIN
                        INSERT INTO clips_fts(clips_fts, rowid, text)
                            VALUES ('delete', old.id, old.text);
                    END;
                    PRAGMA application_id = 1129338433;
                    PRAGMA user_version = 3;
                    """)
            }
        } else if version < 3 {
            try transaction {
                let current = try integer("PRAGMA user_version")
                if current == 3 { return }
                guard current == 1 || current == 2 else {
                    throw HistoryError.unsupportedSchema(current)
                }
                if current == 1 {
                    try execute("""
                        ALTER TABLE clips ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0
                            CHECK(pinned IN (0, 1));
                        CREATE INDEX clips_pinned_id ON clips(pinned, id);
                        """)
                }
                try execute("""
                    ALTER TABLE clips ADD COLUMN kind INTEGER NOT NULL DEFAULT 0
                        CHECK(kind IN (0, 1, 2));
                    ALTER TABLE clips ADD COLUMN payload BLOB;
                    PRAGMA user_version = 3;
                    """)
            }
        }
    }
}
