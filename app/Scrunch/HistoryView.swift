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

    var body: some View {
        HStack(spacing: 10) {
            EntryRowLabel(entry: entry, model: model, showsFormat: true)
            Spacer(minLength: 8)
            Button("Restore") { model.restoreFromHistory(entry) }
                .help("Put the original back on the clipboard")
            Button("Compare", action: compare)
            Button("Copy Again") { model.copyAgain(entry) }
                .help("Put the smaller image on the clipboard again")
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
            Button("Restore Original") { model.restoreFromHistory(entry) }
            Button("Compare", action: compare)
            Button("Copy Again") { model.copyAgain(entry) }
            Divider()
            Button("Delete", role: .destructive) { model.deleteFromHistory(entry) }
        }
    }
}

/// The layout Recent and History share: thumbnail, "2.4 MB → **380 KB**", then "−84%, just now",
/// with the format in History ("−84%, PNG, just now").
struct EntryRowLabel: View {
    let entry: HistoryEntry
    let model: AppModel
    let showsFormat: Bool

    var body: some View {
        HStack(spacing: 10) {
            EntryThumbnail(entry: entry, model: model)
            VStack(alignment: .leading, spacing: 1) {
                EntrySizes(entry: entry)
                TimelineView(.everyMinute) { context in
                    Text(detail(now: context.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .accessibilityLabel(spokenDetail(now: context.date))
                }
            }
        }
    }

    /// "−84%, PNG, just now".
    private func detail(now: Date) -> String {
        let parts = [entry.change] + (showsFormat ? [entry.optimizedType.name] : []) + [RelativeTime.string(entry.date, now: now)]
        return parts.joined(separator: ", ")
    }

    /// "84 percent smaller, PNG, just now": no minus sign for VoiceOver.
    private func spokenDetail(now: Date) -> String {
        let change = FileSize.spokenChange(from: entry.originalSize, to: entry.optimizedSize)
        let parts = [change] + (showsFormat ? [entry.optimizedType.name] : []) + [RelativeTime.string(entry.date, now: now)]
        return parts.joined(separator: ", ")
    }
}

/// "2.4 MB → **380 KB**": the new size is the hero, the old one quiet.
struct EntrySizes: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(FileSize.string(entry.originalSize)) →").foregroundStyle(.secondary)
            Text(FileSize.string(entry.optimizedSize)).bold()
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.accessibilityLabel)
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
    /// "−84%".
    var change: String { FileSize.change(from: originalSize, to: optimizedSize) }

    /// "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller".
    var accessibilityLabel: String {
        ResultCapsule(.replaced(before: originalSize, after: optimizedSize))?.accessibilityLabel ?? ""
    }
}

extension ImageType {
    /// "PNG", "JPEG".
    var name: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        }
    }
}
