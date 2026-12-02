import AppKit
import ScrunchCore
import SwiftUI

/// The result capsule (docs/design/README.md): drops from under the menu bar icon, stays about
/// 2 seconds, or while the pointer or VoiceOver focus is on it, then fades. It lives in its own borderless panel,
/// which never takes focus from the app the user is in.
@MainActor
final class ResultCapsulePresenter {
    /// How long the capsule stays: the one duration the design note sets.
    private static let shownFor: Duration = .seconds(2)
    /// Room for the capsule and the drop, centered under the icon.
    private static let panelSize = CGSize(width: 420, height: 56)

    private let state = CapsuleState()
    private let undo: () -> Void
    /// The History entry Compare opens for a run, once its write is on disk; nil when it is not
    /// in History: `ResultCapsule.compare`.
    private let compareEntry: (ClipboardOutcome) async -> HistoryEntry.ID?
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    init(undo: @escaping () -> Void, compareEntry: @escaping (ClipboardOutcome) async -> HistoryEntry.ID?) {
        self.undo = undo
        self.compareEntry = compareEntry
    }

    /// `outcome` is the run the capsule shows. With the menu bar icon hidden (#23), the capsule
    /// shows where the icon would be.
    func show(_ content: ResultCapsule, of outcome: ClipboardOutcome, underMenuBarIcon: Bool) {
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.setFrameOrigin(Self.origin(underMenuBarIcon: underMenuBarIcon))
        panel.orderFrontRegardless()
        state.content = content
        state.outcome = outcome
        state.compareEntryID = nil
        withAnimation { state.isShown = true }
        checkCompare()
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: content.accessibilityLabel, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
        hideLater()
    }

    func hide() {
        hideTask?.cancel()
        guard state.isShown else { return }
        withAnimation {
            state.isShown = false
        } completion: { [weak self] in
            if self?.state.isShown == false { self?.panel?.orderOut(nil) }
        }
    }

    /// Shows Compare once the run's entry is in History, and hides it when the entry goes. Called
    /// on show and after each History change while the capsule shows.
    func checkCompare() {
        guard state.isShown, let outcome = state.outcome, outcome.historyEntry != nil else { return }
        Task { [weak self, compareEntry] in
            let id = await compareEntry(outcome)
            guard let self, state.outcome == outcome, state.compareEntryID != id else { return }
            withAnimation { state.compareEntryID = id }
        }
    }

    private func hideLater() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.shownFor)
            guard !Task.isCancelled, let self, !state.isHeld else { return }
            hide()
        }
    }

    private func hover(_ isHovered: Bool) {
        state.isHovered = isHovered
        holdOrHideLater()
    }

    private func focus(_ isFocused: Bool) {
        state.isFocused = isFocused
        holdOrHideLater()
    }

    private func holdOrHideLater() {
        if state.isHeld { hideTask?.cancel() } else { hideLater() }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(
            rootView: ResultCapsuleView(
                state: state, undo: undo, dismiss: { [weak self] in self?.hide() },
                hover: { [weak self] in self?.hover($0) }, focus: { [weak self] in self?.focus($0) }
            )
        )
        return panel
    }

    /// Centered under the menu bar icon; at the top right of the screen with the menu bar when
    /// the icon is hidden or its window is not found. A hidden icon's window stays visible.
    private static func origin(underMenuBarIcon: Bool) -> CGPoint {
        let size = panelSize
        let icon = underMenuBarIcon ? NSApp.windows.first { $0.className == "NSStatusBarWindow" } : nil
        guard let screen = icon?.screen ?? NSScreen.screens.first else { return .zero }
        let visible = screen.visibleFrame
        let midX = icon?.frame.midX ?? (visible.maxX - size.width / 2)
        let top = icon?.frame.minY ?? visible.maxY
        let x = min(max(midX - size.width / 2, visible.minX), visible.maxX - size.width)
        return CGPoint(x: x, y: top - size.height)
    }
}

@MainActor
@Observable
private final class CapsuleState {
    var content: ResultCapsule?
    /// The run the capsule shows.
    var outcome: ClipboardOutcome?
    /// The History entry of the run, once found: Compare shows while it is set.
    var compareEntryID: HistoryEntry.ID?
    var isShown = false
    var isHovered = false
    var isFocused = false
    /// The pointer or VoiceOver focus is on the capsule, so it stays.
    var isHeld: Bool { isHovered || isFocused }
}

private struct ResultCapsuleView: View {
    let state: CapsuleState
    let undo: () -> Void
    /// Hides the capsule.
    let dismiss: () -> Void
    let hover: (Bool) -> Void
    let focus: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @AccessibilityFocusState private var focused: Part?

    /// The parts of the capsule VoiceOver can focus.
    private enum Part { case result, undo, compare }

    var body: some View {
        VStack {
            if state.isShown, let content = state.content {
                capsule(content)
                    .onHover(perform: hover)
                    .onChange(of: focused != nil) { focus($1) }
                    // With Reduce Motion, the capsule fades in place; it does not drop.
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func capsule(_ content: ResultCapsule) -> some View {
        GlassEffectContainer {
            HStack(spacing: 6) {
                switch content {
                case let .shrunk(before, after, change):
                    ShrunkSizes(before: before, after: after, change: change)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(content.accessibilityLabel)
                        .accessibilityFocused($focused, equals: .result)
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                    // For a run History records, Compare's room is kept from the start and the
                    // button shows there once its entry is found, so Undo never moves.
                    if state.outcome?.historyEntry != nil {
                        let id = state.compareEntryID
                        CapsuleButton(title: "Compare") {
                            guard let id else { return }
                            dismiss()
                            openWindow.compare(id)
                        }
                        .opacity(id == nil ? 0 : 1)
                        .disabled(id == nil)
                        .allowsHitTesting(id != nil)
                        .accessibilityHidden(id == nil)
                        .accessibilityFocused($focused, equals: .compare)
                    }
                case let .alreadyOptimal(size):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "checkmark")
                        Text("Already optimal").font(.title3.bold())
                        Text("\(size), no change").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(content.accessibilityLabel)
                    .accessibilityFocused($focused, equals: .result)
                case let .skipped(reason):
                    quiet(content, symbol: "nosign", symbolStyle: .secondary, text: "Skipped: \(reason)")
                case .hdrLost:
                    // A warning: the system orange with a filled warning symbol.
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.hdrLostText
                    )
                    // The original, with its HDR, goes back on the clipboard (#13). No Compare:
                    // both images are the same pixels.
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                }
            }
            .resultCapsuleShape(content)
        }
    }

    /// The smaller, quieter capsule's content: a symbol and one line.
    private func quiet(
        _ content: ResultCapsule, symbol: String, symbolStyle: some ShapeStyle, text: String
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(symbolStyle)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.accessibilityLabel)
        .accessibilityFocused($focused, equals: .result)
    }
}

/// The sizes in the Shrunk capsule: "2.4 MB → **380 KB** −84%". Onboarding's preview uses it too.
struct ShrunkSizes: View {
    let before: String
    let after: String
    let change: String

    init(before: String, after: String, change: String) {
        self.before = before
        self.after = after
        self.change = change
    }

    /// The sizes of a Shrunk capsule; nil for any other capsule.
    init?(_ capsule: ResultCapsule) {
        guard case let .shrunk(before, after, change) = capsule else { return nil }
        self.init(before: before, after: after, change: change)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(before) →").font(.callout).foregroundStyle(.secondary)
            Text(after).font(.title3.bold())
            Text(change).font(.callout).foregroundStyle(.secondary)
        }
        .monospacedDigit()
    }
}

/// A button in the capsule: Undo or Compare.
struct CapsuleButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.callout.weight(.medium))
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
    }
}

extension View {
    /// The capsule's padding, height and glass for `content` (docs/design/README.md). A compact
    /// capsule with a button (HDR lost) is as tall as Shrunk, so the button fits inside it.
    func resultCapsuleShape(_ content: ResultCapsule) -> some View {
        padding(.leading, content.isCompact ? 10 : 14)
            .padding(.trailing, content.hasButtons ? 5 : content.isCompact ? 12 : 14)
            .frame(height: content.isCompact && !content.hasButtons ? 28 : 38)
            .glassEffect(.regular, in: .capsule)
    }
}
