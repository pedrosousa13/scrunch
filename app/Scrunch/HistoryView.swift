import ScrunchCore
import SwiftUI

/// The History window (#24): past results, newest first. Rows are lazy and each thumbnail
/// loads off the main actor when its row shows, so 500 entries scroll smoothly.
extension OpenWindowAction {
    /// Opens History in front: a menu bar app is not active on its own.
    @MainActor func history() {
        NSApplication.shared.activate()
        self(id: HistoryView.windowID)
    }

    /// Opens Compare for `entry` in front, from the result capsule (#51).
    @MainActor func compare(_ entry: HistoryEntry.ID) {
        NSApplication.shared.activate()
        self(id: CompareView.windowID, value: entry)
    }
}

struct HistoryView: View {
    static let windowID = "history"
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var selection: HistoryEntry.ID?
    @State private var confirmsClear = false

    var body: some View {
        content
            .frame(minWidth: 460, minHeight: 300)
            .toolbar {
                Button("Clear History…") { confirmsClear = true }
                    .disabled(model.historyEntries.isEmpty)
            }
            .confirmationDialog("Clear History?", isPresented: $confirmsClear) {
                Button("Clear History", role: .destructive) { model.clearHistory() }
            } message: {
                Text("Every past image is deleted from this Mac. You can't undo this.")
            }
            .onAppear { model.refreshHistory() }
    }

    @ViewBuilder private var content: some View {
        if model.historyRetention == .off {
            ContentUnavailableView {
                Label("History Is Off", systemImage: "clock.arrow.circlepath")
            } description: {
                Text("Scrunch keeps no past images. Restore Original covers only the current clipboard.")
            } actions: {
                Button("Open Advanced Settings…") {
                    model.settingsPane = .advanced
                    model.showSettings()
                }
            }
        } else if model.historyEntries.isEmpty {
            Text("Images you shrink show here.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.historyEntries, selection: $selection) { entry in
                HistoryRow(entry: entry, model: model) {
                    openWindow(id: CompareView.windowID, value: entry.id)
                }
            }
            .onDeleteCommand {
                if let entry = model.historyEntries.first(where: { $0.id == selection }) { model.deleteFromHistory(entry) }
            }
        }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let model: AppModel
    let compare: () -> Void

    private var text: HistoryRowText { HistoryRowText(entry) }

    var body: some View {
        HStack(spacing: 10) {
            EntryRowLabel(entry: entry, model: model, showsFormat: true)
            Spacer(minLength: 8)
            // A skip (#135) changed nothing: nothing to restore, compare or copy.
            if entry.skipped == nil {
                Button("Restore") { model.restoreFromHistory(entry) }
                    .help("Put the original back on the clipboard")
                // An HDR entry has no Compare: HistoryRowText.hasCompare.
                if text.hasCompare { Button("Compare", action: compare) }
                Button("Copy Again") { model.copyAgain(entry) }
                    .help(text.copyAgainHelp)
            }
            Button {
                model.deleteFromHistory(entry)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete")
            .accessibilityLabel("Delete")
        }
        .controlSize(.small)
        .padding(.vertical, 4)
        .contextMenu {
            if entry.skipped == nil {
                Button("Restore Original") { model.restoreFromHistory(entry) }
                if text.hasCompare { Button("Compare", action: compare) }
                Button("Copy Again") { model.copyAgain(entry) }
                Divider()
            }
            Button("Delete", role: .destructive) { model.deleteFromHistory(entry) }
        }
    }
}

/// The layout Recent and History share: thumbnail, "2.4 MB → **380 KB**", then "−84%, just now",
/// with the format in History ("−84%, PNG, just now"). An HDR entry shows its HDR outcome in
/// place of the percent change: `HistoryRowText`.
struct EntryRowLabel: View {
    let entry: HistoryEntry
    let model: AppModel
    let showsFormat: Bool

    private var text: HistoryRowText { HistoryRowText(entry) }

    var body: some View {
        HStack(spacing: 10) {
            EntryThumbnail(entry: entry, model: model)
            VStack(alignment: .leading, spacing: 1) {
                EntrySizes(entry: entry)
                TimelineView(.everyMinute) { context in
                    Text(text.detail(showsFormat: showsFormat, now: context.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .accessibilityLabel(text.spokenDetail(showsFormat: showsFormat, now: context.date))
                }
            }
        }
    }
}

/// "2.4 MB → **380 KB**": the new size is the hero, the old one quiet. Where one line is too
/// narrow, as in a Recent row with Restore and Copy (#178), the new size goes on a second line,
/// so neither size truncates or breaks inside. A skip (#135) shows its one size.
struct EntrySizes: View {
    let entry: HistoryEntry

    var body: some View {
        if entry.skipped != nil {
            Text(FileSize.string(entry.originalSize)).bold()
                .monospacedDigit()
                .accessibilityLabel(entry.accessibilityLabel)
        } else {
            sizes
        }
    }

    private var sizes: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) { oldSize; newSize }
            VStack(alignment: .leading, spacing: 1) { oldSize; newSize }
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.accessibilityLabel)
    }

    private var oldSize: some View {
        Text("\(FileSize.string(entry.originalSize)) →").foregroundStyle(.secondary)
    }

    private var newSize: some View {
        Text(FileSize.string(entry.optimizedSize)).bold()
    }
}

/// A 34 × 25 thumbnail, made in the decoder helper the first time and kept with the entry.
struct EntryThumbnail: View {
    let entry: HistoryEntry
    let model: AppModel
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().scaledToFill()
            } else {
                Color(nsColor: .quaternaryLabelColor)
            }
        }
        .frame(width: 34, height: 25)
        .clipShape(.rect(cornerRadius: 5))
        .task(id: entry.id) { image = await model.thumbnail(of: entry) }
    }
}

extension HistoryEntry {
    /// What VoiceOver reads for the sizes: `HistoryRowText.sizesLabel`.
    var accessibilityLabel: String { HistoryRowText(self).sizesLabel }
}
