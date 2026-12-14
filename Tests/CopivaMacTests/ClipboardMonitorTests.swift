import AppKit
import CopivaCore
import XCTest
@testable import CopivaMac

@MainActor
final class ClipboardMonitorTests: XCTestCase {
    private func board() -> NSPasteboard {
        NSPasteboard(name: .init("copiva-synthetic-tests-\(UUID().uuidString)"))
    }

    private func write(_ text: String, to board: NSPasteboard,
                       types: [NSPasteboard.PasteboardType] = []) {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(text, forType: .string))
        for type in types { XCTAssertTrue(item.setData(Data(), forType: type)) }
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
    }

    private func read(_ monitor: ClipboardMonitor,
                      source: String? = "test.synthetic.app",
                      exclusions: Set<String> = []) -> String? {
        guard let payload = try? monitor.readNewPayload(sourceBundleID: source, excludedBundleIDs: exclusions),
              payload.kind == .text else { return nil }
        return payload.plainText
    }

    func testConsentResumeAndPauseNeverImportExistingClipboard() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        write("before consent", to: board)
        XCTAssertNil(read(monitor))
        monitor.setRecording(true)
        XCTAssertNil(read(monitor))
        write("after consent", to: board)
        XCTAssertEqual(read(monitor), "after consent")
        XCTAssertNil(read(monitor))
        monitor.setRecording(false)
        write("during pause", to: board)
        XCTAssertNil(read(monitor))
        monitor.setRecording(true)
        XCTAssertNil(read(monitor))
        write("after resume", to: board)
        XCTAssertEqual(read(monitor), "after resume")
    }

    func testConfidentialTransientAndGeneratedMarkersAreConsumedWithoutReadingText() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        for marker in ClipboardMonitor.ignoredTypes {
            let provider = CountingProvider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            XCTAssertTrue(item.setData(Data(), forType: marker))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            XCTAssertNil(read(monitor))
            XCTAssertNil(read(monitor))
            XCTAssertEqual(provider.calls, 0)
        }
        write("ordinary text", to: board)
        XCTAssertEqual(read(monitor), "ordinary text")
    }

    func testOwnCopiesAreNotRecordedAndPreserveExactText() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let text = "synthetic e\u{301}\0🙂"
        XCTAssertTrue(monitor.copyText(text))
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertNil(read(monitor))
        write("a new external copy", to: board)
        XCTAssertEqual(read(monitor), "a new external copy")
    }

    func testOversizeInvalidAndEmptyTextAreSkippedWithoutReplacingClipboard() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let huge = String(repeating: "x", count: HistoryStore.maximumTextBytes + 1)
        write(huge, to: board)
        XCTAssertNil(read(monitor))
        XCTAssertFalse(monitor.copyText(huge))
        XCTAssertEqual(board.string(forType: .string), huge)
        for data in [Data(), Data([0xff, 0xfe])] {
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setData(data, forType: .string))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            XCTAssertNil(read(monitor))
        }
        let maximum = String(repeating: "🙂", count: HistoryStore.maximumTextBytes / 4)
        write(maximum, to: board)
        XCTAssertEqual(read(monitor), maximum)
    }

    func testFilesAndMultipleItemsAreNotSilentlyFlattenedToText() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        write("synthetic filename", to: board, types: [.fileURL])
        XCTAssertNil(read(monitor))
        let items = (0..<2).map { index in
            let item = NSPasteboardItem()
            item.setString("synthetic \(index)", forType: .string)
            return item
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects(items))
        XCTAssertNil(read(monitor))
    }

    func testOriginalAndPlainTextWritesPreserveSupportedBytesAndSuppressCapture() throws {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let item = NSPasteboardItem()
        let plain = Data("synthetic rich text".utf8)
        let rtf = Data("{\\rtf1 synthetic rich text}".utf8)
        let html = Data("<b>synthetic rich text</b>".utf8)
        XCTAssertTrue(item.setData(plain, forType: .string))
        XCTAssertTrue(item.setData(rtf, forType: .rtf))
        XCTAssertTrue(item.setData(html, forType: .html))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        let payload = try XCTUnwrap(try monitor.readNewPayload(
            sourceBundleID: "test.synthetic.app", excludedBundleIDs: []))
        XCTAssertEqual(payload.plainText, "synthetic rich text")
        XCTAssertTrue(monitor.copyPayload(payload))
        XCTAssertEqual(board.data(forType: .string), plain)
        XCTAssertEqual(board.data(forType: .rtf), rtf)
        XCTAssertEqual(board.data(forType: .html), html)
        XCTAssertNil(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
        XCTAssertTrue(monitor.copyPayload(payload, plainText: true))
        XCTAssertEqual(board.data(forType: .string), plain)
        XCTAssertFalse(board.types?.contains(.rtf) ?? true)
        XCTAssertFalse(board.types?.contains(.html) ?? true)
        XCTAssertNil(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
    }

    func testImageRoundTripAndRevisionGuard() throws {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL5sAAAAASUVORK5CYII="))
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(png, forType: .png))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        let payload = try XCTUnwrap(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
        XCTAssertEqual(payload.kind, .image)
        let revision = board.changeCount
        write("synthetic newer clipboard", to: board)
        XCTAssertFalse(monitor.copyPayload(payload, expectedChangeCount: revision))
        XCTAssertEqual(board.string(forType: .string), "synthetic newer clipboard")
        XCTAssertTrue(monitor.copyPayload(payload))
        XCTAssertEqual(board.data(forType: .png), png)
        XCTAssertNil(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
    }

    func testMultipleFileReferencesAndConfidentialItemAreHandledAsOneSnapshot() throws {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let first = Data("file:///synthetic/one.txt".utf8)
        let second = Data("file:///synthetic/two.txt".utf8)
        let a = NSPasteboardItem()
        let b = NSPasteboardItem()
        XCTAssertTrue(a.setData(first, forType: .fileURL))
        XCTAssertTrue(b.setData(second, forType: .fileURL))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([a, b]))
        let payload = try XCTUnwrap(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
        XCTAssertEqual(payload.kind, .files)
        XCTAssertTrue(monitor.copyPayload(payload))
        XCTAssertEqual(board.pasteboardItems?.map { $0.data(forType: .fileURL) }, [first, second])
        XCTAssertNil(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
        XCTAssertFalse(monitor.copyPayload(payload, plainText: true))
        XCTAssertEqual(board.pasteboardItems?.count, 2)

        let provider = CountingProvider()
        let confidential = NSPasteboardItem()
        confidential.setDataProvider(provider, forTypes: [.fileURL])
        XCTAssertTrue(confidential.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
        let ordinary = NSPasteboardItem()
        ordinary.setDataProvider(provider, forTypes: [.fileURL])
        board.clearContents()
        XCTAssertTrue(board.writeObjects([ordinary, confidential]))
        XCTAssertNil(try monitor.readNewPayload(sourceBundleID: nil, excludedBundleIDs: []))
        XCTAssertEqual(provider.calls, 0)
    }

    func testExcludedAndUnknownSourcesDoNotBecomeDelayedCaptures() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        write("excluded copy", to: board)
        XCTAssertNil(read(monitor, exclusions: ["test.synthetic.app"]))
        XCTAssertNil(read(monitor))
        write("unknown source", to: board)
        XCTAssertNil(read(monitor, source: nil, exclusions: ["test.synthetic.app"]))
        XCTAssertNil(read(monitor))
        write("allowed copy", to: board)
        XCTAssertEqual(read(monitor, source: "test.allowed.app",
                            exclusions: ["test.synthetic.app"]), "allowed copy")
    }

    func testChangingPasteboardProviderDoesNotRecordMixedSnapshot() {
        let board = board()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        monitor.setRecording(true)
        let provider = ChangingProvider(board: board)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertNil(read(monitor))
        // The replacement, if delivered by pboard synchronously, belongs to a later observation.
        XCTAssertGreaterThanOrEqual(provider.originalCount, 0)
        XCTAssertNotEqual(board.changeCount, provider.originalCount)
    }
    func testDeniedAccessNeverRequestsPayloadAndDoesNotConsumeAllowedFutureRead() throws {
        let board = board()
        defer { board.releaseGlobally() }
        let permission = SyntheticClipboardPermission()
        let monitor = ClipboardMonitor(pasteboard: board, accessBehavior: {
            permission.denied ? .alwaysDeny : .alwaysAllow
        })
        monitor.setRecording(true)
        let provider = CountingProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertThrowsError(try monitor.readNewPayload(
            sourceBundleID: "test.synthetic.app", excludedBundleIDs: [])) {
            XCTAssertEqual($0 as? ClipboardReadError, .accessDenied)
        }
        XCTAssertEqual(provider.calls, 0)
        permission.denied = false
        XCTAssertEqual(try monitor.readNewPayload(
            sourceBundleID: "test.synthetic.app", excludedBundleIDs: [])?.plainText, "synthetic allowed copy")
        XCTAssertEqual(provider.calls, 1)
    }

}

private final class ChangingProvider: NSObject, NSPasteboardItemDataProvider {
    let board: NSPasteboard
    var originalCount = -1

    init(board: NSPasteboard) { self.board = board }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        originalCount = board.changeCount
        item.setString("synthetic old snapshot", forType: type)
        board.clearContents()
        board.setString("synthetic replacement", forType: .string)
    }
}

private final class CountingProvider: NSObject, NSPasteboardItemDataProvider {
    var calls = 0
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        calls += 1
        item.setString("synthetic allowed copy", forType: type)
    }
}

@MainActor
private final class SyntheticClipboardPermission {
    var denied = true
}
