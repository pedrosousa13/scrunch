import ScrunchCore
import SwiftUI

/// The quiet "Beta" badge (#80), shown next to the Scrunch name in the menu bar panel, Settings >
/// About and the onboarding welcome step while the app version is below 1.0. It shows nothing
/// from 1.0 on. Accent text on a light accent capsule; with Increase Contrast, an accent outline
/// too.
struct BetaBadge: View {
    /// This build's `CFBundleShortVersionString`, such as "0.1.2". Settings > About shows it too.
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    /// Whether this build is a beta, from its version.
    static let isShown = Beta.isBeta(version: version)

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if Self.isShown {
            Text("Beta")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(.tint.quinary, in: .capsule)
                .overlay {
                    if contrast == .increased { Capsule().strokeBorder(.tint) }
                }
                .accessibilityLabel("Beta")
        }
    }
}
