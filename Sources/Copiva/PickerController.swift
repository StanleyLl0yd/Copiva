import AppKit
import CopivaCore
import CopivaMac
import ImageIO
import Observation
import SwiftUI

private enum PickerAction: Equatable {
    case original, plainText, copy
}

@MainActor @Observable
final class PickerState {
    var selection = PickerSelection()
    var isBusy = false
    var message: String?
}

@MainActor
final class PickerController: NSObject, NSWindowDelegate {
    private let session: HistorySession
    private let state = PickerState()
    private let paste = PasteCoordinator()
    private var panel: PickerPanel?
    private var isShowing = false
    private var presentationGeneration: UInt64 = 0

    init(session: HistorySession) { self.session = session }

    func toggle() {
        if isShowing { dismiss(); return }
        presentationGeneration &+= 1
        paste.prepare()
        state.message = nil
        session.query = ""
        session.search()
        state.selection.update(ids: session.clips.map(\.id))
        let panel = panel ?? makePanel()
        panel.contentView = NSHostingView(rootView: HistoryPicker(
            session: session, state: state,
            onCopy: { [weak self] in self?.perform(.copy) },
            onPaste: { [weak self] plain in self?.perform(plain ? .plainText : .original) },
            onDismiss: { [weak self] in self?.dismiss() }))
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
            panel.setFrame(PickerPlacement.frame(size: CGSize(width: 440, height: 460),
                                                pointer: pointer, visibleFrame: screen.visibleFrame),
                           display: false)
        }
        isShowing = true
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> PickerPanel {
        let panel = PickerPanel(
            contentRect: CGRect(x: 0, y: 0, width: 440, height: 460),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Copiva History"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.onMove = { [weak self] in self?.state.selection.move(by: $0) }
        panel.onChoose = { [weak self] action in self?.perform(action) }
        panel.onCancel = { [weak self] in self?.dismiss() }
        self.panel = panel
        return panel
    }

    func dismiss() {
        presentationGeneration &+= 1
        paste.cancel()
        dismissForAction()
    }

    private func dismissForAction() {
        isShowing = false
        panel?.orderOut(nil)
    }

    private var selected: TextClip? {
        session.clips.first { $0.id == state.selection.selectedID }
    }

    private func perform(_ action: PickerAction) {
        guard !state.isBusy, session.hasCurrentResults, !session.isBusy, let selected else { return }
        if action == .plainText && selected.kind != .text {
            state.message = "Plain-text paste is available for text copies."
            return
        }
        let presentation = presentationGeneration
        let revision = session.clipboardChangeCount
        state.isBusy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { state.isBusy = false }
            guard let payload = await session.loadPayload(selected),
                  isShowing, presentationGeneration == presentation,
                  state.selection.selectedID == selected.id,
                  session.hasCurrentResults, !session.isBusy else { return }
            if action == .copy {
                if session.copy(payload, expectedChangeCount: revision) { dismiss() }
                return
            }
            let outcome = await paste.paste(
                selected, dismiss: { self.dismissForAction() },
                copy: { _ in
                    guard !self.session.isBusy,
                          self.session.copy(payload, plainText: action == .plainText,
                                            expectedChangeCount: revision) else { return nil }
                    return self.session.lastCopyChangeCount
                })
            state.message = outcome.message
            session.notice = outcome.message
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if isShowing { dismiss() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismiss()
        return false
    }
}

@MainActor
private final class PickerPanel: NSPanel {
    var onMove: ((Int) -> Void)?
    var onChoose: ((PickerAction) -> Void)?
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown,
              (firstResponder as? NSTextView)?.hasMarkedText() != true else {
            super.sendEvent(event)
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 { onCancel?(); return }
        if modifiers.isEmpty {
            if event.keyCode == 125 { onMove?(1); return }
            if event.keyCode == 126 { onMove?(-1); return }
        }
        if [36, 76].contains(event.keyCode),
           modifiers.isEmpty || modifiers == .command || modifiers == .shift {
            onChoose?(modifiers == .command ? .copy : (modifiers == .shift ? .plainText : .original))
            return
        }
        super.sendEvent(event)
    }
}

private struct HistoryPicker: View {
    @Bindable var session: HistorySession
    @Bindable var state: PickerState
    let onCopy: () -> Void
    let onPaste: (Bool) -> Void
    let onDismiss: () -> Void
    @FocusState private var searchFocused: Bool
    @State private var thumbnail: NSImage?

    private var selectedClip: TextClip? {
        session.clips.first { $0.id == state.selection.selectedID }
    }

    private func refreshThumbnail() async {
        thumbnail = nil
        guard let selectedClip, selectedClip.kind == .image else { return }
        do { try await Task.sleep(for: .milliseconds(150)) }
        catch { return }
        guard let payload = await session.loadPayload(selectedClip, reportFailure: false),
              !Task.isCancelled, state.selection.selectedID == selectedClip.id else { return }
        let representations = payload.items.first ?? []
        guard let data = (representations.first { $0.format == .png }
                          ?? representations.first { $0.format == .tiff })?.data,
              let source = CGImageSourceCreateWithData(data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              let sourceType = CGImageSourceGetType(source),
              ["public.png", "public.tiff"].contains(sourceType as String),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 16_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 128,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return }
        thumbnail = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Copiva").font(.headline)
                Spacer()
                Button("Close", action: onDismiss)
            }
            TextField("Search copies", text: $session.query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .onChange(of: session.query) { session.search() }
                .disabled(!session.isReady || state.isBusy)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if session.clips.isEmpty {
                            Text(session.query.isEmpty ? "No saved copies yet." : "No matching copies.")
                                .foregroundStyle(.secondary).padding()
                        }
                        ForEach(session.clips) { clip in
                            if clip.id == session.clips.first(where: { $0.isPinned == clip.isPinned })?.id {
                                Text(clip.isPinned ? "Pinned" : "History")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button {
                                state.selection.select(clip.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    if clip.kind != .text {
                                        Label(clip.kind == .image ? "Image" : "Files",
                                              systemImage: clip.kind == .image ? "photo" : "doc")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: String(clip.text.prefix(300))).lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(clip.copiedAt, style: .relative)
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(10).contentShape(Rectangle())
                                .background(state.selection.selectedID == clip.id
                                            ? Color.accentColor.opacity(0.18) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain).id(clip.id)
                            .accessibilityAddTraits(state.selection.selectedID == clip.id ? .isSelected : [])
                        }
                    }
                }
                .onChange(of: state.selection.selectedID) {
                    if let id = state.selection.selectedID { proxy.scrollTo(id) }
                }
            }
            .frame(maxHeight: .infinity)
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable().scaledToFit().frame(maxHeight: 76)
                    .accessibilityLabel("Selected image preview")
            }
            if session.pinnedPage > 0 || session.hasMorePinned {
                HStack {
                    Button("Previous pins") { session.changePinnedPage(by: -1) }
                        .disabled(session.pinnedPage == 0)
                    Spacer()
                    Button("More pins") { session.changePinnedPage(by: 1) }
                        .disabled(!session.hasMorePinned)
                }
                .disabled(state.isBusy || session.isBusy || !session.isReady)
            }
            if let error = session.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let message = state.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let clip = session.clips.first(where: { $0.id == state.selection.selectedID }) {
                    Button(clip.isPinned ? "Unpin" : "Pin") {
                        Task { await session.togglePin(clip) }
                    }
                    .help(clip.isPinned ? "Unpin; ordinary history limits apply" : "Keep this copy indefinitely")
                }
                Button("Copy · ⌘↩", action: onCopy)
                Spacer()
                Button("Plain · ⇧↩") { onPaste(true) }
                    .disabled(selectedClip?.kind != .text)
                Button("Paste · ↩") { onPaste(false) }
            }
            .disabled(state.selection.selectedID == nil || state.isBusy || !session.hasCurrentResults || session.isBusy)
            Text("↑ ↓ choose · Esc close. Return uses supported original formats; if automatic paste is unavailable, use Command-V.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(18).padding(.top, 16)
        .onAppear { searchFocused = true }
        .task(id: state.selection.selectedID) { await refreshThumbnail() }
        .onChange(of: session.clips.map(\.id)) { state.selection.update(ids: session.clips.map(\.id)) }
    }
}
