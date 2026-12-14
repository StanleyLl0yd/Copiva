import AppKit
import CopivaCore
import Observation

@MainActor @Observable
public final class HistorySession {
    public private(set) var clips: [TextClip] = []
    public private(set) var pinnedPage = 0
    public private(set) var hasMorePinned = false
    private static let pinnedPageSize = 100
    public private(set) var isReady = false
    public private(set) var isBusy = false
    public private(set) var isRecording = false
    public private(set) var hasConsented: Bool
    public private(set) var historyLimit: Int
    public var query = ""
    private var loadedQuery: String?
    private var loadedPinnedPage: Int?
    public var hasCurrentResults: Bool {
        isReady && loadedQuery == query && loadedPinnedPage == pinnedPage
    }
    public var errorMessage: String?
    public var notice: String?
    public private(set) var lastCopyChangeCount: Int?
    public var excludedApplications: String {
        didSet { defaults.set(excludedApplications, forKey: "excludedApplications") }
    }

    @ObservationIgnored private let monitor: ClipboardMonitor
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private var store: HistoryStore?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var reloadGeneration: UInt64 = 0
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    public init(directory: URL? = nil, defaults: UserDefaults = .standard,
                pasteboard: NSPasteboard = .general) {
        self.directory = directory
        self.defaults = defaults
        monitor = ClipboardMonitor(pasteboard: pasteboard)
        hasConsented = defaults.bool(forKey: "captureConsent")
            && defaults.bool(forKey: "captureFormatsConsent")
        let savedLimit = defaults.integer(forKey: "historyLimit")
        historyLimit = (1...HistoryStore.maximumHistoryCount).contains(savedLimit) ? savedLimit : 500
        excludedApplications = defaults.string(forKey: "excludedApplications") ?? ""
    }

    public func open() async {
        guard !started else { return }
        started = true
        isBusy = true
        defer { isBusy = false }
        do {
            let location: URL
            if let directory {
                location = directory
            } else {
                location = try FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: true)
                    .appendingPathComponent("Copiva/History", isDirectory: true)
            }
            let limit = historyLimit
            store = try await Task.detached(priority: .utility) {
                try HistoryStore(directory: location, limit: limit)
            }.value
            isReady = true
            if hasConsented && defaults.bool(forKey: "recordingEnabled") {
                setRecording(true)
            } else if defaults.bool(forKey: "captureConsent") && !hasConsented {
                notice = "Recording is paused until you consent to the new supported clipboard formats."
            }
            await reload()
            pollingTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(350)) }
                    catch { return }
                    guard let self else { return }
                    await self.pollOnce()
                }
            }
        } catch {
            errorMessage = "History could not be opened. Existing files have been kept. Quit and check the app's storage before trying again."
        }
    }

    public func setRecording(_ enabled: Bool, consent: Bool = false) {
        guard isReady else { return }
        guard !enabled || hasConsented || consent else { return }
        if consent {
            hasConsented = true
            defaults.set(true, forKey: "captureConsent")
            defaults.set(true, forKey: "captureFormatsConsent")
        }
        monitor.setRecording(enabled)
        isRecording = enabled
        defaults.set(enabled, forKey: "recordingEnabled")
        notice = enabled ? "Recording supported new copies." : "Recording paused."
    }

    func pollOnce() async {
        guard !isBusy, let store else { return }
        let excluded = Set(excludedApplications.split { $0 == "," || $0.isWhitespace }.map(String.init))
        do {
            guard let payload = try monitor.readNewPayload(
                sourceBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                excludedBundleIDs: excluded) else { return }
            _ = try await store.record(payload)
            await reload()
        } catch ClipboardReadError.accessDenied {
            setRecording(false)
            errorMessage = "macOS denied clipboard access. Allow Copiva in System Settings, then resume recording."
        } catch {
            setRecording(false)
            errorMessage = "Recording stopped because history could not be saved. Existing files have been kept."
        }
    }

    public func search() {
        pinnedPage = 0
        hasMorePinned = false
        scheduleSearch()
    }

    public func changePinnedPage(by delta: Int) {
        guard hasCurrentResults, !isBusy,
              (delta == -1 && pinnedPage > 0) || (delta == 1 && hasMorePinned) else { return }
        pinnedPage += delta
        hasMorePinned = false
        clips.removeAll(where: \.isPinned)
        scheduleSearch()
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            await self?.reload()
        }
    }

    private func reload() async {
        guard let store else { return }
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let expectedQuery = query
        let page = pinnedPage
        do {
            let (pinned, ordinary) = try await store.searchSections(
                expectedQuery, pinnedLimit: Self.pinnedPageSize + 1,
                pinnedOffset: page * Self.pinnedPageSize)
            guard !Task.isCancelled, isReady, reloadGeneration == generation,
                  query == expectedQuery, pinnedPage == page else { return }
            clips = Array(pinned.prefix(Self.pinnedPageSize)) + ordinary
            hasMorePinned = pinned.count > Self.pinnedPageSize
            loadedQuery = expectedQuery
            loadedPinnedPage = page
        } catch {
            guard !Task.isCancelled, isReady, reloadGeneration == generation,
                  query == expectedQuery, pinnedPage == page else { return }
            clips = []
            hasMorePinned = false
            loadedQuery = nil
            loadedPinnedPage = nil
            if error as? HistoryError == .invalidQuery {
                errorMessage = "Keep the search under 512 bytes and 32 words."
            } else {
                setRecording(false)
                isReady = false
                errorMessage = "History could not be read. Recording stopped and existing files have been kept."
            }
        }
    }

    public var clipboardChangeCount: Int { monitor.changeCount }

    public func loadPayload(_ clip: TextClip, reportFailure: Bool = true) async -> ClipPayload? {
        guard isReady, let store else { return nil }
        do {
            let payload = try await store.payload(for: clip)
            guard isReady, !Task.isCancelled else { return nil }
            return payload
        } catch {
            if reportFailure && !Task.isCancelled && isReady {
                errorMessage = "The selected copy is no longer available or could not be read. No clipboard write was attempted."
            }
            return nil
        }
    }

    @discardableResult
    public func copy(_ payload: ClipPayload, for clip: TextClip, plainText: Bool = false,
                     expectedChangeCount: Int) -> Bool {
        lastCopyChangeCount = nil
        guard hasCurrentResults, clips.contains(clip), !Task.isCancelled else {
            notice = "Copy cancelled because the selected copy is no longer available."
            return false
        }
        guard monitor.changeCount == expectedChangeCount else {
            notice = "Copy cancelled because the clipboard changed or history is unavailable."
            return false
        }
        let copied = monitor.copyPayload(payload, plainText: plainText,
                                         expectedChangeCount: expectedChangeCount)
        lastCopyChangeCount = monitor.lastWriteChangeCount
        notice = copied ? "Copied. Use Command-V in the destination app." : "Copy failed. Try again."
        return copied
    }

    @discardableResult
    public func copy(_ clip: TextClip) async -> Bool {
        guard hasCurrentResults, !isBusy, clips.contains(clip) else { return false }
        isBusy = true
        defer { isBusy = false }
        let revision = clipboardChangeCount
        guard let payload = await loadPayload(clip),
              hasCurrentResults, clips.contains(clip) else { return false }
        return copy(payload, for: clip, expectedChangeCount: revision)
    }

    public func togglePin(_ clip: TextClip) async {
        guard hasCurrentResults, !isBusy, clips.contains(clip), let store else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let changed = try await store.setPinned(id: clip.id, pinned: !clip.isPinned)
            pinnedPage = 0
            await reload()
            if changed {
                notice = clip.isPinned
                    ? "Unpinned. Ordinary history limits apply."
                    : "Pinned. Ordinary cleanup will keep this copy."
            }
        } catch {
            errorMessage = "The pin could not be changed. Existing history has been kept."
        }
    }

    /// The caller must obtain explicit confirmation, including for pinned copies.
    public func deleteClip(_ clip: TextClip) async {
        guard hasCurrentResults, !isBusy, clips.contains(clip), let store else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let removed = try await store.remove(id: clip.id)
            pinnedPage = 0
            await reload()
            notice = removed ? "Selected copy deleted." : "That copy is no longer available."
        } catch {
            errorMessage = "The selected copy could not be deleted. No automatic reset was attempted."
        }
    }

    public func changeLimit(_ limit: Int) async {
        guard !isBusy, let store else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await store.setLimit(limit)
            historyLimit = limit
            defaults.set(limit, forKey: "historyLimit")
            await reload()
        } catch {
            errorMessage = "The history limit could not be changed. The previous setting has been kept."
        }
    }

    /// The view must obtain explicit confirmation before calling this operation.
    public func clearHistory() async {
        guard !isBusy, let store else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await store.clearOrdinaryHistory()
            await reload()
            notice = "Ordinary history cleared. Pinned copies kept."
        } catch {
            errorMessage = "History could not be cleared. No automatic reset was attempted."
        }
    }

    public func close() async {
        reloadGeneration &+= 1
        pollingTask?.cancel()
        searchTask?.cancel()
        pollingTask = nil
        searchTask = nil
        monitor.setRecording(false)
        isRecording = false
        isReady = false
        await store?.close()
        store = nil
    }
}
