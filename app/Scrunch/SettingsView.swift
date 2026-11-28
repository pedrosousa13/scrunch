import ScrunchCore
import SwiftUI

/// The Settings window. Clipboard access in General, Quality, and the paste switch of Formats,
/// for now; the rest of docs/design/README.md comes in later issues.
struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var pane: Pane? = .general

    enum Pane: String, CaseIterable, Identifiable {
        case general = "General"
        case quality = "Quality"
        case formats = "Formats"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .quality: return "dial.medium"
            case .formats: return "photo.on.rectangle.angled"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { pane in
                Label(pane.rawValue, systemImage: pane.symbol)
            }
            .navigationSplitViewColumnWidth(178)
        } detail: {
            switch pane ?? .general {
            case .general: GeneralPane(model: model)
            case .quality: QualityPane(quality: $model.quality)
            case .formats: FormatsPane(pasteTargetFormats: $model.pasteTargetFormats)
            }
        }
        .frame(width: 640, height: 420)
    }
}

/// Settings > General: only clipboard access for now (#22). Onboarding is not built yet, so
/// its line about Always Allow (docs/design/README.md) lives here.
struct GeneralPane: View {
    let model: AppModel

    var body: some View {
        Form {
            Section("Clipboard access") {
                if let notice = model.pasteAccess.notice {
                    Label(notice.title, systemImage: "exclamationmark.triangle.fill")
                } else {
                    Label("Always Allow is on", systemImage: "checkmark.circle.fill")
                }
                Text("""
                    If macOS asks whether Scrunch may read the clipboard, choose Always Allow. \
                    Otherwise macOS asks each time you copy.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if model.pasteAccess.notice != nil {
                    Button("Open Privacy Settings…") { model.openPrivacySettings() }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear { model.refreshPasteAccess() }
    }
}

/// Settings > Quality: three preset cards and how Scrunch picks the size.
struct QualityPane: View {
    @Binding var quality: QualityPreset

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(QualityPreset.allCases, id: \.self) { preset in
                        PresetCard(preset: preset, isSelected: quality == preset) { quality = preset }
                    }
                }
            }
            Section("How Scrunch picks the size") {
                Text("""
                    Scrunch tries several sizes and keeps the smallest one that still passes a \
                    visual check. The check compares the result with the original the way your \
                    eyes do, not pixel by pixel.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Quality")
    }
}

/// Settings > Formats: only "When you paste" for now; the format per kind and per app come later.
struct FormatsPane: View {
    @Binding var pasteTargetFormats: Bool

    var body: some View {
        Form {
            Section("When you paste") {
                Toggle("Give each app the best format it accepts", isOn: $pasteTargetFormats)
                Text("""
                    Scrunch makes the image when you paste, for the app you paste into: every \
                    pixel for design apps, small files for chat and mail.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Formats")
    }
}

struct PresetCard: View {
    let preset: QualityPreset
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 4) {
                Text(preset.title).font(.headline)
                Text(preset.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .padding(11)
            .background(
                isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
                in: .rect(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                                  lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private extension QualityPreset {
    var title: String {
        switch self {
        case .lossless: return "Lossless"
        case .balanced: return "Balanced"
        case .smallest: return "Smallest"
        }
    }

    /// Plain words from docs/design: no engine terms outside Advanced.
    var summary: String {
        switch self {
        case .lossless: return "Every pixel stays exactly the same. Smaller files only where that is free."
        case .balanced: return "Looks the same as the original. Recommended."
        case .smallest: return "You may see small changes if you zoom in."
        }
    }
}
