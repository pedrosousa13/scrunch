import ScrunchCore
import SwiftUI

/// Compare (docs/design/README.md): the original and the optimized image in one frame, with a
/// divider the user drags or moves with the arrow keys. Both images are decoded in the helper.
struct CompareView: View {
    static let windowID = "compare"
    let model: AppModel
    let entryID: HistoryEntry.ID?
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: Comparison?
    @State private var isLoading = true
    /// Where the divider sits, from 0 (all optimized) to 1 (all original).
    @State private var split = 0.5
    @State private var zoom = Zoom.actualSize
    @Environment(\.displayScale) private var displayScale

    enum Zoom: String, CaseIterable, Identifiable {
        case actualSize = "Actual Size"
        case fit = "Fit in Window"
        var id: Self { self }
    }

    private var entry: HistoryEntry? { model.historyEntries.first { $0.id == entryID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            stage
                .frame(height: 300)
                .clipShape(.rect(cornerRadius: 10))
            if let entry {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        // From the result's score; the preset's verdict when it has none.
                        Text(CompareVerdict.line(score: entry.score, preset: entry.preset)).bold()
                        Text(details(entry))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer()
                    Button("Restore Original") { model.restoreFromHistory(entry) }
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(12)
        .frame(width: 580)
        .toolbar {
            Picker("Zoom", selection: $zoom) {
                ForEach(Zoom.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            .fixedSize()
        }
        // Keyed on the entry, not only its id: a window macOS restores at launch opens before
        // History loads, and loads its images once the entry shows up.
        .task(id: entry?.id) {
            isLoading = true
            comparison = nil
            if let entry { comparison = await model.comparison(of: entry) }
            isLoading = false
        }
    }

    @ViewBuilder private var stage: some View {
        if let comparison, let entry {
            GeometryReader { geometry in
                ZStack(alignment: .top) {
                    switch zoom {
                    case .fit:
                        layers(comparison, size: geometry.size)
                    case .actualSize:
                        // One image pixel on one screen pixel; scroll to see the rest.
                        ScrollView([.horizontal, .vertical]) {
                            layers(comparison, size: CGSize(
                                width: CGFloat(comparison.original.width) / displayScale,
                                height: CGFloat(comparison.original.height) / displayScale
                            ))
                        }
                        .defaultScrollAnchor(.center)
                    }
                    HStack {
                        tag("Original", entry.originalSize)
                        Spacer()
                        tag("Optimized", entry.optimizedSize)
                    }
                    .padding(8)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
        } else {
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                if isLoading {
                    ProgressView()
                } else {
                    Text("This image is no longer in History.").foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Both images in one frame of `size`, the optimized one right of the divider.
    private func layers(_ comparison: Comparison, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            image(comparison.original)
            image(comparison.optimized)
                .mask(alignment: .trailing) {
                    Rectangle().frame(width: size.width * (1 - split))
                }
            divider(at: size.width * split, height: size.height)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            split = min(1, max(0, value.location.x / size.width))
        })
    }

    private func image(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func divider(at x: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color(nsColor: .windowBackgroundColor))
                .frame(width: 2, height: height)
            Image(systemName: "arrow.left.and.right")
                .font(.caption.weight(.semibold))
                .frame(width: 28, height: 28)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .position(x: x, y: height / 2)
        .focusable()
        .onKeyPress(.leftArrow) { move(by: -0.05) }
        .onKeyPress(.rightArrow) { move(by: 0.05) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Divider between original and optimized")
        .accessibilityValue("\(Int((split * 100).rounded())) percent original")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: _ = move(by: 0.05)
            case .decrement: _ = move(by: -0.05)
            @unknown default: break
            }
        }
    }

    private func move(by step: Double) -> KeyPress.Result {
        split = min(1, max(0, split + step))
        return .handled
    }

    private func tag(_ title: String, _ size: Int) -> some View {
        HStack(spacing: 4) {
            Text(title)
            Text(FileSize.string(size)).bold().monospacedDigit()
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(FileSize.spoken(size))")
    }

    /// "Balanced preset, PNG, 2560 × 1600".
    private func details(_ entry: HistoryEntry) -> String {
        var parts = ["\(entry.preset.title) preset", entry.optimizedType.name]
        if let comparison { parts.append("\(comparison.original.width) × \(comparison.original.height)") }
        return parts.joined(separator: ", ")
    }
}
