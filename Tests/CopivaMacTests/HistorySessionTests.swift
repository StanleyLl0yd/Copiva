import AppKit
import CopivaCore
import SQLite3
import XCTest
@testable import CopivaMac

@MainActor
final class HistorySessionTests: XCTestCase {
    func testFirstLaunchNeedsConsentAndPauseIsPersisted() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        XCTAssertTrue(session.isReady)
        XCTAssertFalse(session.isRecording)
        session.setRecording(true)
        XCTAssertFalse(session.isRecording)
        session.setRecording(true, consent: true)
        XCTAssertTrue(session.isRecording)
        XCTAssertTrue(defaults.bool(forKey: "captureConsent"))
        session.setRecording(false)
        XCTAssertFalse(defaults.bool(forKey: "recordingEnabled"))
        await session.close()
        let reopened = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await reopened.open()
        XCTAssertTrue(reopened.hasConsented)
        XCTAssertFalse(reopened.isRecording)
        await reopened.close()
    }

    func testLegacyTextConsentDoesNotAuthorizeExpandedCapture() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: "captureConsent")
        defaults.set(true, forKey: "recordingEnabled")
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        XCTAssertFalse(session.hasConsented)
        XCTAssertFalse(session.isRecording)
        session.setRecording(true)
        XCTAssertFalse(session.isRecording)
        session.setRecording(true, consent: true)
        XCTAssertTrue(session.isRecording)
        XCTAssertTrue(defaults.bool(forKey: "captureFormatsConsent"))
        await session.close()
    }

    func testExistingHistoryLoadsWhilePausedAndCopyDoesNotAddRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directory: directory)
        let clip = try await store.record("synthetic saved copy")
        await store.close()
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        XCTAssertEqual(session.clips, [clip])
        session.query = "unloaded query"
        XCTAssertFalse(session.hasCurrentResults)
        let staleCopy = await session.copy(clip)
        XCTAssertFalse(staleCopy)
        session.query = ""
        let copied = await session.copy(clip)
        XCTAssertTrue(copied)
        XCTAssertEqual(board.string(forType: .string), clip.text)
        session.setRecording(true, consent: true)
        await session.pollOnce()
        XCTAssertEqual(session.clips, [clip])
        await session.changeLimit(100)
        XCTAssertEqual(session.historyLimit, 100)
        XCTAssertEqual(defaults.integer(forKey: "historyLimit"), 100)
        await session.clearHistory()
        XCTAssertTrue(session.clips.isEmpty)
        XCTAssertEqual(board.string(forType: .string), clip.text)
        await session.close()
    }

    func testLoadedPayloadCannotBeCopiedAfterSelectedClipIsEvicted() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record("synthetic older selection")
        let second = try await store.record("synthetic retained selection")
        await store.close()
        board.clearContents()
        board.setString("synthetic current clipboard", forType: .string)
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        let loaded = await session.loadPayload(first)
        let payload = try XCTUnwrap(loaded)
        let revision = session.clipboardChangeCount
        await session.changeLimit(1)
        XCTAssertEqual(session.clips, [second])
        XCTAssertFalse(session.copy(payload, for: first, expectedChangeCount: revision))
        XCTAssertNil(session.lastCopyChangeCount)
        XCTAssertEqual(board.string(forType: .string), "synthetic current clipboard")
        let copied = await session.copy(second)
        XCTAssertTrue(copied)
        XCTAssertEqual(board.string(forType: .string), second.text)
        await session.close()
    }

    func testPinControlsKeepHistoryAcrossClearAndRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record("synthetic keep")
        _ = try await store.record("synthetic clear")
        await store.close()
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        await session.togglePin(first)
        XCTAssertEqual(session.clips.first?.id, first.id)
        XCTAssertEqual(session.clips.first?.isPinned, true)
        await session.clearHistory()
        XCTAssertEqual(session.clips.map(\.id), [first.id])
        await session.close()
        let reopened = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await reopened.open()
        let pinned = try XCTUnwrap(reopened.clips.first)
        XCTAssertTrue(pinned.isPinned)
        await reopened.togglePin(pinned)
        XCTAssertEqual(reopened.clips, [first])
        await reopened.clearHistory()
        XCTAssertTrue(reopened.clips.isEmpty)
        await reopened.close()
    }

    func testExplicitPinnedDeletionKeepsOtherPinsAndClipboard() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directory: directory)
        let first = try await store.record("synthetic keep")
        let second = try await store.record("synthetic delete")
        _ = try await store.setPinned(id: first.id, pinned: true)
        _ = try await store.setPinned(id: second.id, pinned: true)
        await store.close()
        board.clearContents()
        board.setString("synthetic current clipboard", forType: .string)
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        let selected = try XCTUnwrap(session.clips.first)
        XCTAssertEqual(selected.id, second.id)
        await session.deleteClip(selected)
        XCTAssertEqual(session.clips.map(\.id), [first.id])
        XCTAssertTrue(session.clips.first?.isPinned ?? false)
        XCTAssertEqual(board.string(forType: .string), "synthetic current clipboard")
        await session.close()
    }

    func testCorruptStorageIsKeptAndCannotEnableCapture() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("history.sqlite3")
        let bytes = Data("synthetic broken storage".utf8)
        try bytes.write(to: path)
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        XCTAssertFalse(session.isReady)
        XCTAssertNotNil(session.errorMessage)
        session.setRecording(true, consent: true)
        XCTAssertFalse(session.isRecording)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        await session.close()
    }
    func testCapturePersistsNewCopiesAndSuppressesOwnWritesAcrossSession() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        board.clearContents()
        board.setString("synthetic before consent", forType: .string)
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        session.setRecording(true, consent: true)
        await session.pollOnce()
        XCTAssertTrue(session.clips.isEmpty)
        board.clearContents()
        board.setString("synthetic new copy", forType: .string)
        await session.pollOnce()
        let clip = try XCTUnwrap(session.clips.first)
        XCTAssertEqual(clip.text, "synthetic new copy")
        XCTAssertEqual(session.clips.count, 1)
        let copied = await session.copy(clip)
        XCTAssertTrue(copied)
        await session.pollOnce()
        XCTAssertEqual(session.clips, [clip])
        session.setRecording(false)
        board.clearContents()
        board.setString("synthetic paused copy", forType: .string)
        await session.pollOnce()
        XCTAssertEqual(session.clips, [clip])
        await session.close()
        let reopened = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await reopened.open()
        XCTAssertEqual(reopened.clips, [clip])
        XCTAssertFalse(reopened.isRecording)
        await reopened.close()
    }

    func testMalformedStoredRowsStopPreviouslyEnabledRecordingWithoutReset() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copiva-session-tests-\(UUID().uuidString)")
        let suite = "copiva-session-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let board = NSPasteboard(name: .init(suite))
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directory: directory)
        _ = try await store.record("synthetic malformed record")
        await store.close()
        let path = directory.appendingPathComponent("history.sqlite3")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "UPDATE clips SET copied_at = 'invalid'",
                                    nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(database), SQLITE_OK)
        let before = try Data(contentsOf: path)
        defaults.set(true, forKey: "captureConsent")
        defaults.set(true, forKey: "captureFormatsConsent")
        defaults.set(true, forKey: "recordingEnabled")
        let session = HistorySession(directory: directory, defaults: defaults, pasteboard: board)
        await session.open()
        XCTAssertFalse(session.isReady)
        XCTAssertFalse(session.isRecording)
        XCTAssertNotNil(session.errorMessage)
        session.setRecording(true)
        XCTAssertFalse(session.isRecording)
        await session.close()
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

}
