import Foundation
import SQLite3
import XCTest
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import CopivaCore

@MainActor
final class HistoryStoreTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-history-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private func sql(_ statement: String, in directory: URL) throws {
        var database: OpaquePointer?
        let path = directory.appendingPathComponent("history.sqlite3").path
        guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw HistoryError.storageUnavailable
        }
        defer { sqlite3_close_v2(database) }
        let result = sqlite3_exec(database, statement, nil, nil, nil)
        guard result == SQLITE_OK else { throw HistoryError.database(result) }
    }


    private func interruptWriter(in directory: URL, commit: Bool) async throws {
        let child = Process()
        let input = Pipe()
        let signal = directory.appendingPathComponent("writer-ready")
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        child.arguments = [directory.appendingPathComponent("history.sqlite3").path]
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            try? input.fileHandleForWriting.close()
        }
        let script = """
            .bail on
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            PRAGMA cache_size=1;
            BEGIN IMMEDIATE;
            INSERT INTO clips(text, copied_at) VALUES ('synthetic interrupted clip', 1234);
            DELETE FROM clips WHERE id != last_insert_rowid();
            \(commit ? "COMMIT;" : "")
            .output "\(signal.path)"
            .print READY
            .output

            """
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        var ready = false
        while clock.now < deadline, child.isRunning {
            if (try? String(contentsOf: signal, encoding: .utf8)) == "READY\n" {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard ready, child.isRunning else {
            XCTFail("SQLite writer did not reach the crash checkpoint")
            throw HistoryError.storageUnavailable
        }
        XCTAssertEqual(kill(child.processIdentifier, SIGKILL), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
    }

    func testReopenPreservesUnicodeNullsDatesAndIdentity() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let text = "Привет, cafe\u{301} 👋\u{0}and more text"
        let original = try await store.record(
            text, copiedAt: Date(timeIntervalSinceReferenceDate: 0.123456789))
        await store.close()
        let reopened = try HistoryStore(directory: directory)
        let rows = try await reopened.search()
        XCTAssertEqual(rows, [original])
        XCTAssertEqual(rows.first.map { Array($0.text.utf8) }, Array(text.utf8))
        let next = try await reopened.record("next")
        XCTAssertGreaterThan(next.id, original.id)
        await reopened.close()
    }

    func testSearchUsesUnicodePrefixesAndLiteralWords() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record("Café Привет alpha beta")
        let second = try await store.record("hello OR goodbye")
        let accent = try await store.search("cafe")
        let cyrillic = try await store.search("при")
        let operators = try await store.search("alpha OR beta")
        let literalOr = try await store.search("\" OR *")
        let punctuation = try await store.search("*")
        XCTAssertEqual(accent, [first])
        XCTAssertEqual(cyrillic, [first])
        XCTAssertTrue(operators.isEmpty)
        XCTAssertEqual(literalOr, [second])
        XCTAssertTrue(punctuation.isEmpty)
        await store.close()
    }

    func testRetentionRemovesOldRowsAndTheirSearchEntries() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 2)
        _ = try await store.record("obsolete")
        let middle = try await store.record("middle")
        let latest = try await store.record("latest")
        let rows = try await store.search()
        let removed = try await store.search("obsolete")
        XCTAssertEqual(rows, [latest, middle])
        XCTAssertTrue(removed.isEmpty)
        try await store.setLimit(1)
        let reduced = try await store.search()
        XCTAssertEqual(reduced, [latest])
        do {
            try await store.setLimit(0)
            XCTFail("An invalid retention limit must not be accepted")
        } catch {
            XCTAssertEqual(error as? HistoryError, .invalidLimit)
        }
        let limit = await store.historyLimit
        let unchanged = try await store.search()
        XCTAssertEqual(limit, 1)
        XCTAssertEqual(unchanged, [latest])
        await store.close()
    }

    func testFailedCleanupRollsBackInsertionAndLimitChange() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 2)
        let first = try await store.record("first")
        let second = try await store.record("second")
        try sql("""
            CREATE TRIGGER reject_cleanup BEFORE DELETE ON clips BEGIN
                SELECT RAISE(ABORT, 'synthetic cleanup failure');
            END;
            """, in: directory)
        do {
            _ = try await store.record("must not survive rollback")
            XCTFail("Failed pruning must roll back the whole insertion")
        } catch {
            XCTAssertEqual(error as? HistoryError, .database(SQLITE_CONSTRAINT))
        }
        do {
            try await store.setLimit(1)
            XCTFail("Failed pruning must not change the configured limit")
        } catch {
            XCTAssertEqual(error as? HistoryError, .database(SQLITE_CONSTRAINT))
        }
        let rows = try await store.search()
        let limit = await store.historyLimit
        XCTAssertEqual(rows, [second, first])
        XCTAssertEqual(limit, 2)
        try sql("DROP TRIGGER reject_cleanup", in: directory)
        let third = try await store.record("third")
        let afterRecovery = try await store.search()
        XCTAssertEqual(afterRecovery, [third, second])
        await store.close()
    }

    func testRejectsFutureSchemaWithoutReplacingHistory() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        _ = try await store.record("keep this history")
        await store.close()
        try sql("PRAGMA user_version = 4", in: directory)
        let path = directory.appendingPathComponent("history.sqlite3")
        let before = try Data(contentsOf: path)
        XCTAssertThrowsError(try HistoryStore(directory: directory)) {
            XCTAssertEqual($0 as? HistoryError, .unsupportedSchema(4))
        }
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    func testRejectsForeignUnversionedDatabaseWithoutChangingBytes() throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sql("CREATE TABLE sqlitex_notes(text); INSERT INTO sqlitex_notes VALUES ('keep');",
                in: directory)
        let path = directory.appendingPathComponent("history.sqlite3")
        let before = try Data(contentsOf: path)
        XCTAssertThrowsError(try HistoryStore(directory: directory)) {
            XCTAssertEqual($0 as? HistoryError, .unrecognizedDatabase)
        }
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    func testCorruptDatabaseIsPreservedInsteadOfReset() throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.sqlite3")
        let bytes = Data("synthetic broken database".utf8)
        try bytes.write(to: path)
        XCTAssertThrowsError(try HistoryStore(directory: directory))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testStorageIsPrivateAndDatabaseSymlinkIsRejected() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)
        let databaseURL = directory.appendingPathComponent("history.sqlite3")
        let databaseMode = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
        XCTAssertEqual((directoryMode[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((databaseMode[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        await store.close()
        try FileManager.default.removeItem(at: databaseURL)
        let target = directory.appendingPathComponent("untouched.txt")
        let bytes = Data("synthetic private file".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: databaseURL, withDestinationURL: target)
        XCTAssertThrowsError(try HistoryStore(directory: directory))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }

    func testPayloadAndQueryBoundsDoNotDiscardExistingClips() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let maximum = String(repeating: "🙂", count: HistoryStore.maximumTextBytes / 4)
        let clip = try await store.record(maximum)
        for invalid in ["", maximum + "🙂"] {
            do {
                _ = try await store.record(invalid)
                XCTFail("Invalid payload must be rejected")
            } catch {
                XCTAssertEqual(error as? HistoryError, .invalidText)
            }
        }
        do {
            _ = try await store.search(String(repeating: "a", count: 513))
            XCTFail("Oversized query must be rejected")
        } catch {
            XCTAssertEqual(error as? HistoryError, .invalidQuery)
        }
        do {
            _ = try await store.record("invalid date", copiedAt: Date(timeIntervalSince1970: .nan))
            XCTFail("Non-finite timestamps must be rejected")
        } catch {
            XCTAssertEqual(error as? HistoryError, .invalidTimestamp)
        }
        for invalidLimit in [0, Int.max] {
            do {
                _ = try await store.search(limit: invalidLimit)
                XCTFail("Invalid result limits must not reach SQLite")
            } catch {
                XCTAssertEqual(error as? HistoryError, .invalidLimit)
            }
        }
        let rows = try await store.search()
        XCTAssertEqual(rows, [clip])
        await store.close()
    }

    func testConcurrentWritersHaveUniqueStableOrdering() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask { _ = try await store.record("synthetic clip \(index)") }
            }
            try await group.waitForAll()
        }
        let rows = try await store.search()
        XCTAssertEqual(rows.count, 20)
        XCTAssertEqual(Set(rows.map(\.id)).count, 20)
        XCTAssertEqual(rows.map(\.id), rows.map(\.id).sorted(by: >))
        await store.close()
        do {
            _ = try await store.search()
            XCTFail("A closed connection must not be reused")
        } catch {
            XCTAssertEqual(error as? HistoryError, .closed)
        }
    }

    func testInvalidStoredTimestampFailsWithoutRewritingHistory() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        _ = try await store.record("preserve this record")
        await store.close()
        try sql("UPDATE clips SET copied_at = 'not a timestamp'", in: directory)
        let path = directory.appendingPathComponent("history.sqlite3")
        let before = try Data(contentsOf: path)
        let reopened = try HistoryStore(directory: directory)
        do {
            _ = try await reopened.search()
            XCTFail("Invalid storage must not be silently coerced to a different date")
        } catch {
            XCTAssertEqual(error as? HistoryError, .unrecognizedDatabase)
        }
        await reopened.close()
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    func testDirectorySymlinkDoesNotChangeItsTarget() throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("real")
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.path)
        let target = real.appendingPathComponent("history.sqlite3")
        let bytes = Data("synthetic untouched file".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        XCTAssertThrowsError(try HistoryStore(directory: alias))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: real.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
    }

    func testExplicitDeletionAndClearKeepIndexAndIdentifiersConsistent() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record("erasable")
        let second = try await store.record("retained")
        let removed = try await store.remove(id: first.id)
        let removedTwice = try await store.remove(id: first.id)
        let matches = try await store.search("erasable")
        XCTAssertTrue(removed)
        XCTAssertFalse(removedTwice)
        XCTAssertTrue(matches.isEmpty)
        let third = try await store.record("also retained")
        try sql("""
            CREATE TRIGGER reject_clear BEFORE DELETE ON clips
            WHEN old.id = \(third.id) BEGIN
                DELETE FROM clips WHERE id = \(second.id);
                SELECT RAISE(FAIL, 'synthetic clear failure');
            END;
            """, in: directory)
        do {
            try await store.clearOrdinaryHistory()
            XCTFail("Failed clear must roll back")
        } catch {
            XCTAssertEqual(error as? HistoryError, .database(SQLITE_CONSTRAINT))
        }
        let unchanged = try await store.search()
        XCTAssertEqual(unchanged, [third, second])
        let restoredSearch = try await store.search("retained")
        XCTAssertEqual(restoredSearch, [third, second])
        try sql("DROP TRIGGER reject_clear", in: directory)
        try await store.clearOrdinaryHistory()
        let empty = try await store.search()
        let oldMatches = try await store.search("retained")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(oldMatches.isEmpty)
        let next = try await store.record("after clearing")
        XCTAssertGreaterThan(next.id, third.id)
        await store.close()
    }

    func testInterruptedUncommittedWriterRestoresPriorHistoryAndSearch() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let original = try await store.record("durable original clip")
        await store.close()
        try await interruptWriter(in: directory, commit: false)
        let recovered = try HistoryStore(directory: directory)
        let rows = try await recovered.search()
        let originalMatches = try await recovered.search("durable")
        let pendingMatches = try await recovered.search("interrupted")
        XCTAssertEqual(rows, [original])
        XCTAssertEqual(originalMatches, [original])
        XCTAssertTrue(pendingMatches.isEmpty)
        await recovered.close()
    }

    func testCommittedWriterSurvivesInterruptionBeforeClose() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let original = try await store.record("durable original clip")
        await store.close()
        try await interruptWriter(in: directory, commit: true)
        let recovered = try HistoryStore(directory: directory)
        let rows = try await recovered.search()
        let originalMatches = try await recovered.search("durable")
        let committedMatches = try await recovered.search("interrupted")
        XCTAssertEqual(rows.map(\.text), ["synthetic interrupted clip"])
        XCTAssertGreaterThan(rows.first?.id ?? 0, original.id)
        XCTAssertEqual(committedMatches, rows)
        XCTAssertTrue(originalMatches.isEmpty)
        await recovered.close()
    }

    func testPinsSurviveRetentionClearAndReopen() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 1)
        let first = try await store.record("synthetic pinned original")
        let pinned = try await store.setPinned(id: first.id, pinned: true)
        XCTAssertTrue(pinned)
        let second = try await store.record("synthetic ordinary")
        let results = try await store.search("synthetic")
        XCTAssertEqual(results.map(\.id), [first.id, second.id])
        XCTAssertEqual(results.map(\.isPinned), [true, false])
        try await store.setLimit(1)
        try await store.clearOrdinaryHistory()
        await store.close()

        let reopened = try HistoryStore(directory: directory, limit: 1)
        let saved = try await reopened.search("pinned", pinned: true)
        XCTAssertEqual(saved.map(\.id), [first.id])
        XCTAssertEqual(saved.first?.text, first.text)
        XCTAssertEqual(saved.first?.copiedAt, first.copiedAt)
        XCTAssertEqual(saved.first?.isPinned, true)
        let ordinary = try await reopened.search(pinned: false)
        XCTAssertTrue(ordinary.isEmpty)
        let unpinned = try await reopened.setPinned(id: first.id, pinned: false)
        XCTAssertTrue(unpinned)
        try await reopened.clearOrdinaryHistory()
        let empty = try await reopened.search()
        XCTAssertTrue(empty.isEmpty)
        await reopened.close()
    }

    func testPinPagingAndExplicitRemoval() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 1)
        let first = try await store.record("synthetic shared word")
        _ = try await store.setPinned(id: first.id, pinned: true)
        let second = try await store.record("synthetic shared word")
        _ = try await store.setPinned(id: second.id, pinned: true)
        let third = try await store.record("synthetic shared word")
        let page1 = try await store.search("shared", limit: 1, pinned: true)
        let page2 = try await store.search("shared", limit: 1, pinned: true, offset: 1)
        let ordinary = try await store.search("shared", pinned: false)
        XCTAssertEqual(page1.map(\.id), [second.id])
        XCTAssertEqual(page2.map(\.id), [first.id])
        XCTAssertEqual(ordinary.map(\.id), [third.id])
        let removed = try await store.remove(id: first.id)
        XCTAssertTrue(removed)
        let remaining = try await store.search(pinned: true)
        XCTAssertEqual(remaining.map(\.id), [second.id])
        await store.close()
    }

    func testSchemaOneMigrationPreservesIDsTextAndSearch() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sql("""
            CREATE TABLE clips(id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL, copied_at REAL NOT NULL);
            CREATE VIRTUAL TABLE clips_fts USING fts5(text, content='clips', content_rowid='id',
                tokenize='unicode61 remove_diacritics 2');
            CREATE TRIGGER clips_insert AFTER INSERT ON clips BEGIN
                INSERT INTO clips_fts(rowid, text) VALUES (new.id, new.text);
            END;
            CREATE TRIGGER clips_delete AFTER DELETE ON clips BEGIN
                INSERT INTO clips_fts(clips_fts, rowid, text) VALUES ('delete', old.id, old.text);
            END;
            PRAGMA application_id = 1129338433;
            PRAGMA user_version = 1;
            INSERT INTO clips(id, text, copied_at) VALUES (42, 'synthetic migrated café', 1234);
            """, in: directory)
        let store = try HistoryStore(directory: directory, limit: 1)
        let rows = try await store.search("cafe")
        XCTAssertEqual(rows.map(\.id), [42])
        XCTAssertEqual(rows.first?.text, "synthetic migrated café")
        XCTAssertEqual(rows.first?.copiedAt, Date(timeIntervalSince1970: 1234))
        XCTAssertEqual(rows.first?.isPinned, false)
        _ = try await store.setPinned(id: 42, pinned: true)
        let next = try await store.record("synthetic next")
        XCTAssertGreaterThan(next.id, 42)
        await store.close()
        let reopened = try HistoryStore(directory: directory)
        let saved = try await reopened.search("cafe", pinned: true)
        XCTAssertEqual(saved.map(\.id), [42])
        await reopened.close()
    }

    func testUnpinAndFailedPruneAreAtomic() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 1)
        let first = try await store.record("synthetic first")
        _ = try await store.setPinned(id: first.id, pinned: true)
        _ = try await store.record("synthetic newer")
        try sql("""
            CREATE TRIGGER reject_unpin_prune BEFORE DELETE ON clips
            WHEN old.id = \(first.id) BEGIN
                SELECT RAISE(FAIL, 'synthetic prune failure');
            END;
            """, in: directory)
        do {
            _ = try await store.setPinned(id: first.id, pinned: false)
            XCTFail("Unpin must roll back when pruning fails")
        } catch {
            XCTAssertEqual(error as? HistoryError, .database(SQLITE_CONSTRAINT))
        }
        let saved = try await store.search(pinned: true)
        XCTAssertEqual(saved.map(\.id), [first.id])
        try sql("DROP TRIGGER reject_unpin_prune", in: directory)
        _ = try await store.setPinned(id: first.id, pinned: false)
        let remaining = try await store.search("first")
        XCTAssertTrue(remaining.isEmpty)
        await store.close()
    }

    func testRichAndFileRepresentationsSurviveRestartAndPinning() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 1)
        let text = "synthetic rich café"
        let rich = try ClipPayload(items: [[
            .init(format: .plainText, data: Data(text.utf8)),
            .init(format: .rtf, data: Data("{\\rtf1 synthetic rich}".utf8)),
            .init(format: .html, data: Data("<b>synthetic rich</b>".utf8))
        ]])
        let first = try await store.record(rich)
        _ = try await store.setPinned(id: first.id, pinned: true)
        let files = try ClipPayload(items: [
            [.init(format: .fileURL, data: Data("file:///synthetic/example%20one.txt".utf8))],
            [.init(format: .fileURL, data: Data("file:///synthetic/example%20two.txt".utf8))]
        ])
        let second = try await store.record(files)
        XCTAssertEqual(second.kind, .files)
        await store.close()

        let reopened = try HistoryStore(directory: directory, limit: 1)
        let found = try await reopened.search("cafe", pinned: true)
        let pinned = try XCTUnwrap(found.first)
        let restoredRich = try await reopened.payload(for: pinned)
        let restoredFiles = try await reopened.payload(for: second)
        XCTAssertEqual(restoredRich, rich)
        XCTAssertEqual(restoredFiles, files)
        let fileSearch = try await reopened.search("example")
        XCTAssertEqual(fileSearch.map(\.id), [second.id])
        try await reopened.clearOrdinaryHistory()
        let kept = try await reopened.payload(for: pinned)
        XCTAssertEqual(kept, rich)
        do {
            _ = try await reopened.payload(for: second)
            XCTFail("Deleted payload must not be copied from stale metadata")
        } catch {
            XCTAssertEqual(error as? HistoryError, .clipUnavailable)
        }
        await reopened.close()
    }

    func testRejectsMalformedAndUnboundedRepresentations() throws {
        XCTAssertThrowsError(try ClipPayload(items: [[
            .init(format: .fileURL, data: Data("https://example.invalid/synthetic".utf8))
        ]]))
        XCTAssertThrowsError(try ClipPayload(items: [[
            .init(format: .fileURL, data: Data("file://remote.invalid/synthetic".utf8))
        ]]))
        XCTAssertThrowsError(try ClipPayload(items: [[
            .init(format: .plainText, data: Data([0xff]))
        ]]))
        XCTAssertThrowsError(try ClipPayload(items: [[
            .init(format: .plainText, data: Data("synthetic".utf8)),
            .init(format: .html, data: Data(repeating: 1, count: 1024 * 1024 + 1))
        ]]))
        XCTAssertThrowsError(try ClipPayload(items: [[
            .init(format: .png, data: Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
                + Data(repeating: 1, count: ClipPayload.maximumBytes - 8)),
            .init(format: .tiff, data: Data([0x49, 0x49, 0x2a, 0]))
        ]]))
    }

    func testByteRetentionKeepsPinnedCopiesAndRejectsOversizeNewCopy() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory, limit: 10, ordinaryByteLimit: 20)
        let first = try await store.record("synthetic 1")
        _ = try await store.setPinned(id: first.id, pinned: true)
        let second = try await store.record("synthetic 2")
        let third = try await store.record("synthetic 3")
        let remaining = try await store.search()
        XCTAssertEqual(remaining.map(\.id), [first.id, third.id])
        do {
            _ = try await store.payload(for: second)
            XCTFail("Byte retention must remove the older ordinary clip")
        } catch {
            XCTAssertEqual(error as? HistoryError, .clipUnavailable)
        }
        do {
            _ = try await store.record(String(repeating: "x", count: 21))
            XCTFail("An individually oversize copy must not evict prior history")
        } catch {
            XCTAssertEqual(error as? HistoryError, .invalidPayload)
        }
        let unchanged = try await store.search()
        XCTAssertEqual(unchanged, remaining)
        await store.close()
    }

    func testSchemaTwoMigrationPreservesExistingPinAndText() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sql("""
            CREATE TABLE clips(id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL, copied_at REAL NOT NULL,
                pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0, 1)));
            CREATE INDEX clips_pinned_id ON clips(pinned, id);
            CREATE VIRTUAL TABLE clips_fts USING fts5(text, content='clips', content_rowid='id',
                tokenize='unicode61 remove_diacritics 2');
            CREATE TRIGGER clips_insert AFTER INSERT ON clips BEGIN
                INSERT INTO clips_fts(rowid, text) VALUES (new.id, new.text);
            END;
            CREATE TRIGGER clips_delete AFTER DELETE ON clips BEGIN
                INSERT INTO clips_fts(clips_fts, rowid, text) VALUES ('delete', old.id, old.text);
            END;
            PRAGMA application_id = 1129338433;
            PRAGMA user_version = 2;
            INSERT INTO clips(id, text, copied_at, pinned) VALUES (42, 'synthetic pin', 1234, 1);
            """, in: directory)
        let store = try HistoryStore(directory: directory, limit: 1)
        let rows = try await store.search("pin", pinned: true)
        let first = try XCTUnwrap(rows.first)
        XCTAssertEqual(first.id, 42)
        XCTAssertTrue(first.isPinned)
        let payload = try await store.payload(for: first)
        XCTAssertEqual(payload.plainText, "synthetic pin")
        _ = try await store.record("ordinary")
        try await store.clearOrdinaryHistory()
        let saved = try await store.search()
        XCTAssertEqual(saved, [first])
        await store.close()
    }

    func testImageBytesAreStoredWithoutIncludingMediaInSearchRows() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL5sAAAAASUVORK5CYII="))
        let image = try ClipPayload(items: [[.init(format: .png, data: png)]])
        let store = try HistoryStore(directory: directory)
        let clip = try await store.record(image)
        XCTAssertEqual(clip.kind, .image)
        XCTAssertEqual(clip.text, "Image")
        let matches = try await store.search("image")
        XCTAssertEqual(matches, [clip])
        await store.close()
        let reopened = try HistoryStore(directory: directory)
        let restored = try await reopened.payload(for: clip)
        XCTAssertEqual(restored, image)
        await reopened.close()
    }

    func testOversizedStoredBlobFailsWithoutReset() async throws {
        let directory = location()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let clip = try await store.record("synthetic keep")
        await store.close()
        try sql("UPDATE clips SET payload = zeroblob(10 * 1024 * 1024)", in: directory)
        let path = directory.appendingPathComponent("history.sqlite3")
        let before = try Data(contentsOf: path)
        let reopened = try HistoryStore(directory: directory)
        do {
            _ = try await reopened.payload(for: clip)
            XCTFail("An oversized stored payload must not be copied")
        } catch {
            XCTAssertTrue(error is HistoryError)
        }
        await reopened.close()
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    func testAncestorAliasIsAcceptedAndDanglingDatabaseLinkIsRejected() async throws {
        let directory = location().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let realParent = directory.appendingPathComponent("real")
        let aliasParent = directory.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: aliasParent, withDestinationURL: realParent)
        let history = aliasParent.appendingPathComponent("history")
        let store = try HistoryStore(directory: history)
        let clip = try await store.record("synthetic alias path")
        let rows = try await store.search()
        XCTAssertEqual(rows, [clip])
        await store.close()
        let database = history.appendingPathComponent("history.sqlite3")
        try FileManager.default.removeItem(at: database)
        let missing = directory.appendingPathComponent("must-not-be-created")
        try FileManager.default.createSymbolicLink(at: database, withDestinationURL: missing)
        XCTAssertThrowsError(try HistoryStore(directory: history)) {
            XCTAssertEqual($0 as? HistoryError, .invalidLocation)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
}
