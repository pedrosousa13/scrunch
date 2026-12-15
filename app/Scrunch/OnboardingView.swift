import ScrunchCore
import SwiftUI

/// The first-launch onboarding window (docs/design/README.md, "Onboarding"): one glass window,
/// three steps and a finish screen. The preset and the hotkey save as the user picks them;
/// "Open Scrunch at login" applies when the window closes, by Done or its close button.
struct OnboardingView: View {
    @Bindable var model: AppModel
    /// Closes the window: Done.
    let close: () -> Void
    @State private var step = Step.welcome
    /// Which way the last step change went, so the slide comes from the right side.
    @State private var isMovingForward = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Step: Int, CaseIterable {
        case welcome, privacy, setup, finish
        /// The finish screen has no page dot.
        var hasPageDot: Bool { self != .finish }
        static let withPageDots = allCases.filter(\.hasPageDot)

        /// Where Back goes; nil when the step has no Back: the first step and the finish screen.
        var previous: Step? {
            switch self {
            case .welcome, .finish: return nil
            case .privacy: return .welcome
            case .setup: return .privacy
            }
        }

        /// Where Continue goes; nil on the finish screen, which has Done instead.
        var next: Step? {
            switch self {
            case .welcome: return .privacy
            case .privacy: return .setup
            case .setup: return .finish
            case .finish: return nil
            }
        }
    }

    /// The example in step 1 and the capsule preview: a typical screenshot, 2.4 MB to 380 KB.
    private static let exampleBefore = 2_400_000
    private static let exampleAfter = 380_000
    private static let example = ResultCapsule(.replaced(before: exampleBefore, after: exampleAfter))!

    /// Makes the window: 420 × 430 at least, its glass drawn by the view with radius 24.
    static func makeWindow(model: AppModel) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 430),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true
        )
        window.title = "Welcome to Scrunch"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        let controller = NSHostingController(rootView: OnboardingView(model: model) { [weak window] in window?.close() }.scrunchTint())
        controller.sizingOptions = .preferredContentSize
        window.contentViewController = controller
        window.center()
        return window
    }

    var body: some View {
        GlassEffectContainer {
            VStack(spacing: 0) {
                dots
                    .frame(height: 20)
                content
                    .id(step)
                    .transition(transition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 18)
                    .padding(.bottom, 10)
                footer
            }
            .padding(.top, 16)
            .padding(.horizontal, 26)
            .padding(.bottom, 22)
            .frame(width: 420)
            .frame(minHeight: 430)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
        // Under the transparent title bar too: the close button sits on the glass.
        .ignoresSafeArea()
    }

    /// With Reduce Motion the steps cross-fade; they do not slide.
    private var transition: AnyTransition {
        reduceMotion ? .opacity : .push(from: isMovingForward ? .trailing : .leading)
    }

    private func go(to new: Step) {
        isMovingForward = new.rawValue > step.rawValue
        withAnimation { step = new }
    }

    @ViewBuilder
    private var dots: some View {
        if let index = Step.withPageDots.firstIndex(of: step) {
            HStack(spacing: 6) {
                ForEach(Step.withPageDots.indices, id: \.self) { dot in
                    Circle()
                        .fill(dot <= index ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary))
                        .frame(width: 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(index + 1) of \(Step.withPageDots.count)")
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome: welcome
        case .privacy: privacy
        case .setup: setup
        case .finish: finish
        }
    }

    private var footer: some View {
        HStack {
            if let previous = step.previous {
                Button("Back") { go(to: previous) }
                    .buttonStyle(.glass)
            }
            Spacer()
            if let next = step.next {
                Button("Continue") { go(to: next) }
                    .buttonStyle(.glassProminent)
                    .foregroundStyle(.labelOnTint)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Done", action: close)
                    .buttonStyle(.glassProminent)
                    .foregroundStyle(.labelOnTint)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    // MARK: - Steps

    private var welcome: some View {
        VStack(spacing: 10) {
            Image(nsImage: AppIcon.image())
                .resizable()
                .frame(width: 92, height: 92)
                .accessibilityHidden(true)
            BetaBadge()
            title("Scrunch shrinks the images you copy")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(FileSize.string(Self.exampleBefore)) →").font(.title3).foregroundStyle(.secondary)
                Text(FileSize.string(Self.exampleAfter)).font(.largeTitle.bold())
            }
            .monospacedDigit()
            .padding(.top, 8)
            .accessibilityElement(children: .ignore)
            // What shows: the two sizes, in words.
            .accessibilityLabel("From \(FileSize.spoken(Self.exampleBefore)) to \(FileSize.spoken(Self.exampleAfter))")
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var privacy: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.largeTitle)
                .accessibilityHidden(true)
            title("Your images stay on your Mac")
            VStack(alignment: .leading, spacing: 12) {
                promise("shippingbox", "Sandboxed.", "Scrunch runs in the macOS App Sandbox. It reads only the files you choose.")
                // Update checks (#4) are the only network traffic, and only when turned on below.
                promise("network.slash", "No uploads.", "Scrunch never uploads anything. It goes online only to check for updates, if you let it.")
                promise("eye.slash", "No telemetry.", "No account, no usage data, no tracking.")
                Toggle("Check for updates automatically", isOn: $model.onboardingChecksForUpdates)
                    .toggleStyle(.checkbox)
            }
            .padding(.top, 6)
            .onAppear { model.onboardingAskedAboutUpdates = true }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("Choose how small")
                .frame(maxWidth: .infinity)
            Picker("Preset", selection: $model.quality) {
                ForEach(QualityPreset.allCases, id: \.self) { preset in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(preset.title)
                        Text(preset.onboardingLine).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(preset)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Optimize Clipboard hotkey")
                        Text("Press it any time to shrink the copied image.").font(.caption).foregroundStyle(.secondary)
                    }
                    .layoutPriority(1)
                    Spacer()
                    HotkeyRecorder(hotkey: model.hotkey)
                }
                HotkeyWarning(hotkey: model.hotkey)
            }
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Screenshots")
                    Text("New screenshots and screen recordings shrink in place.").font(.caption).foregroundStyle(.secondary)
                }
                .layoutPriority(1)
                Spacer()
                // A folder watched already, such as one just picked (#124).
                if let name = model.watchedFolderRows.lazy.compactMap(\.name).first {
                    Label("Watching \(name)", systemImage: "checkmark")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Watch Screenshots Folder…") { model.addWatchedFolder(screenshots: true) }
                        .buttonStyle(.glass)
                }
            }
            Toggle("Open Scrunch at login", isOn: $model.onboardingOpensAtLogin)
                .toggleStyle(.checkbox)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear(perform: model.hotkey.dismissRefusal)
    }

    private var finish: some View {
        VStack(spacing: 10) {
            title("Copy an image to try it")
            VStack(alignment: .trailing, spacing: 6) {
                // The menu bar, with Scrunch's glyph.
                HStack {
                    Spacer()
                    Image(nsImage: MenuBarGlyph.image(.normal))
                        .padding(.trailing, 10)
                }
                .frame(height: 24)
                .background(.quaternary, in: .rect(cornerRadius: 8))
                capsulePreview
                    .padding(.trailing, 4)
            }
            .padding(.top, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Scrunch's icon in the menu bar. After each copy, a result shows under it: \(Self.example.accessibilityLabel).")
            Text("If macOS asks whether Scrunch may read the clipboard, choose Always Allow. Otherwise macOS asks each time you copy.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            Button("Open Privacy Settings…") { model.openPrivacySettings() }
                .buttonStyle(.glass)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The result capsule as it shows after a shrink, from the capsule's own parts; a picture,
    /// not a control.
    private var capsulePreview: some View {
        HStack(spacing: 6) {
            ShrunkSizes(Self.example)
            CapsuleButton(title: "Undo") {}
        }
        .resultCapsuleShape(Self.example)
        .allowsHitTesting(false)
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.title.bold())
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    private func promise(_ symbol: String, _ name: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text("\(Text(name).fontWeight(.semibold)) \(Text(detail).foregroundStyle(.secondary))")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension QualityPreset {
    /// The short line under each preset in onboarding, from `verdict`.
    var onboardingLine: String {
        switch self {
        case .balanced: return "\(verdict). Recommended."
        case .lossless, .smallest: return verdict
        }
    }
}
