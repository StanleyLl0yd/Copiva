import AppKit
import CopivaCore
import CopivaMac
import SwiftUI

@MainActor
final class ApplicationController {
    let session = HistorySession()
    let shortcuts = ShortcutSettings()
    private let picker: PickerController

    init() { picker = PickerController(session: session) }

    func start() {
        shortcuts.start { [weak self] in self?.showPicker() }
        Task { await session.open() }
    }

    func showPicker() { picker.toggle() }

    func quit() {
        shortcuts.stop()
        picker.dismiss()
        Task {
            await session.close()
            NSApplication.shared.terminate(nil)
        }
    }
}

@main
struct CopivaApp: App {
    @State private var controller: ApplicationController

    init() {
        let controller = ApplicationController()
        _controller = State(initialValue: controller)
        controller.start()
    }

    var body: some Scene {
        MenuBarExtra("Copiva", systemImage: "clipboard") {
            HistoryMenu(session: controller.session, shortcuts: controller.shortcuts,
                        onShowPicker: controller.showPicker, onQuit: controller.quit)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HistoryMenu: View {
    @Bindable var session: HistorySession
    @Bindable var shortcuts: ShortcutSettings
    let onShowPicker: () -> Void
    let onQuit: () -> Void
    @State private var recordingShortcut = false
    @State private var askingConsent = false
    @State private var askingClear = false
    @State private var askingDelete = false
    @State private var deletingClip: TextClip?
    @State private var showingSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(AppInfo.displayName).font(.headline)
                Spacer()
                Text(session.isRecording ? "Recording" : "Paused")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = session.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red)
                    .accessibilityLabel("History error: " + error)
                Button("Dismiss error") { session.errorMessage = nil }
            }
            Button("Open history · " + shortcuts.shortcut.displayLabel, action: onShowPicker)
                .disabled(!session.isReady)
            if let error = shortcuts.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button(session.isRecording ? "Pause recording" : "Record clipboard copies") {
                    if session.isRecording {
                        session.setRecording(false)
                    } else if session.hasConsented {
                        session.setRecording(true)
                    } else {
                        askingConsent = true
                    }
                }
                .disabled(!session.isReady || session.isBusy)
                Spacer()
                Button {
                    showingSettings.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("History settings")
            }
            TextField("Search copies", text: $session.query)
                .textFieldStyle(.roundedBorder)
                .onChange(of: session.query) { session.search() }
                .disabled(!session.isReady)
            if session.clips.isEmpty {
                Text(session.isReady
                     ? (session.query.isEmpty ? "No saved copies yet." : "No matching copies.")
                     : "Opening history…")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 100)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(session.clips) { clip in
                            if clip.id == session.clips.first(where: { $0.isPinned == clip.isPinned })?.id {
                                Text(clip.isPinned ? "Pinned" : "History")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button {
                                Task { await session.copy(clip) }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: String(clip.text.prefix(300)))
                                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                    Text(clip.copiedAt, style: .relative)
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(8).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!session.hasCurrentResults || session.isBusy)
                            .help("Copy this item with its supported original formats")
                            .contextMenu {
                                Button(clip.isPinned ? "Unpin (history limits apply)" : "Pin") {
                                    Task { await session.togglePin(clip) }
                                }
                                .disabled(!session.hasCurrentResults || session.isBusy)
                                Button("Delete…", role: .destructive) {
                                    deletingClip = clip
                                    askingDelete = true
                                }
                                .disabled(!session.hasCurrentResults || session.isBusy)
                            }
                        }
                    }
                }
                .frame(height: 260)
            }
            if session.pinnedPage > 0 || session.hasMorePinned {
                HStack {
                    Button("Previous pins") { session.changePinnedPage(by: -1) }
                        .disabled(session.pinnedPage == 0)
                    Spacer()
                    Button("More pins") { session.changePinnedPage(by: 1) }
                        .disabled(!session.hasMorePinned)
                }
                .disabled(session.isBusy || !session.isReady)
            }
            if showingSettings {
                Divider()
                if recordingShortcut {
                    Text("Press a shortcut with Command, Control or Option. Escape cancels.")
                        .font(.caption)
                    ShortcutRecorder(onRecord: { shortcut in
                        shortcuts.change(to: shortcut)
                        recordingShortcut = false
                    }, onCancel: { recordingShortcut = false })
                    .frame(height: 28)
                    .background(Color.accentColor.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 6))
                    Button("Cancel shortcut change") { recordingShortcut = false }
                } else {
                    Button("Change shortcut…") { recordingShortcut = true }
                }
                Picker("Keep copies", selection: Binding(
                    get: { session.historyLimit },
                    set: { limit in Task { await session.changeLimit(limit) } }
                )) {
                    ForEach([100, 500, 1_000, 5_000, 10_000], id: \.self) { limit in
                        Text("\(limit)").tag(limit)
                    }
                }
                .disabled(!session.isReady || session.isBusy)
                TextField("Excluded app bundle IDs, separated by commas",
                          text: $session.excludedApplications)
                    .textFieldStyle(.roundedBorder)
                Text("Exclusions use the app in front when a copy is observed. Confidential markers are skipped, but unmarked secrets can still be saved.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear ordinary history…", role: .destructive) { askingClear = true }
                    .disabled(!session.isReady || session.isBusy)
            }
            if let notice = session.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Button("Quit Copiva", action: onQuit)
        }
        .padding(16).frame(width: 380)
        .alert("Save clipboard copies on this Mac?", isPresented: $askingConsent) {
            Button("Enable recording") { session.setRecording(true, consent: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Supported text, RTF, HTML, images and local file references (not file contents) will be stored on this Mac without encryption. Copiva skips recognized confidential markers, but cannot identify every password or secret. macOS may also ask to allow clipboard access. You can pause recording, exclude apps, or clear ordinary history in settings.")
        }
        .alert("Delete selected copy?", isPresented: $askingDelete, presenting: deletingClip) { clip in
            Button("Delete", role: .destructive) {
                deletingClip = nil
                Task { await session.deleteClip(clip) }
            }
            Button("Cancel", role: .cancel) { deletingClip = nil }
        } message: { clip in
            Text(clip.isPinned
                 ? "This removes the pinned copy from Copiva. Your clipboard is not changed. Backups may retain older data."
                 : "This removes the selected copy from Copiva. Your clipboard is not changed. Backups may retain older data.")
        }
        .alert("Clear ordinary history?", isPresented: $askingClear) {
            Button("Clear history", role: .destructive) {
                Task { await session.clearHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes ordinary saved copies from Copiva. Pinned copies and your current clipboard are kept. Filesystem backups may retain older data.")
        }
    }
}
