import ScrunchCore
import SwiftUI

/// The Settings window. Clipboard access in General, Quality, the paste switch of Formats, Apps,
/// and the metadata switches and History of Advanced, for now; the rest of docs/design/README.md
/// comes in later issues.
struct SettingsView: View {
    @Bindable var model: AppModel

    enum Pane: String, CaseIterable, Identifiable {
        case general = "General"
        case quality = "Quality"
        case formats = "Formats"
        case apps = "Apps"
        case advanced = "Advanced"
        case about = "About"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .quality: return "dial.medium"
            case .formats: return "photo.on.rectangle.angled"
            case .apps: return "square.grid.2x2"
            case .advanced: return "slider.horizontal.3"
            case .about: return "info.circle"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $model.settingsPane) { pane in
                Label(pane.rawValue, systemImage: pane.symbol)
            }
            .navigationSplitViewColumnWidth(178)
        } detail: {
            switch model.settingsPane ?? .general {
            case .general: GeneralPane(model: model)
            case .quality: QualityPane(quality: $model.quality)
            case .formats: FormatsPane(pasteTargetFormats: $model.pasteTargetFormats, outputFormats: $model.outputFormats)
            case .apps:
                AppsPane(
                    rules: $model.appRules, pasteTargetFormats: model.pasteTargetFormats, quality: model.quality,
                    openFormats: { model.settingsPane = .formats }
                )
            case .advanced: AdvancedPane(model: model)
            case .about: AboutPane()
            }
        }
        .frame(width: 640, height: 420)
        .background(WindowReader { model.trackSettingsWindow($0) })
        // Here, not in General, so a ⌘-drag that opens Settings on any pane shows it.
        .confirmationDialog(
            "Hide both icons?",
            // Any dismissal, Escape included, cancels: the menu bar icon comes back.
            isPresented: Binding(get: { model.icons.pendingConfirmation != nil }, set: { if !$0 { model.icons.cancel() } }),
            presenting: model.icons.pendingConfirmation
        ) { new in
            Button("Hide Both Icons") { model.icons.confirm(new) }
            Button("Cancel", role: .cancel) { model.icons.cancel() }
        } message: { _ in
            Text("To get back to Settings, open Scrunch again from Finder, Spotlight or Launchpad.")
        }
        .confirmationDialog(
            "Import these settings?",
            isPresented: Binding(get: { model.pendingSettingsImport != nil }, set: { if !$0 { model.pendingSettingsImport = nil } }),
            presenting: model.pendingSettingsImport
        ) { pending in
            Button("Import") { model.confirmSettingsImport(pending) }
            Button("Cancel", role: .cancel) { model.pendingSettingsImport = nil }
        } message: { pending in
            Text(pending.message)
        }
        .alert(item: $model.settingsFileNotice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message))
        }
    }
}

/// Hands over the window its view is in, once it is in one.
private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { ReaderView(found: found) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class ReaderView: NSView {
        let found: (NSWindow) -> Void

        init(found: @escaping (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            if let window { found(window) }
        }
    }
}

/// Settings > General: launch at login (#68), automatic mode (#77), the hotkey, where shrunk
/// files go (#109), the result capsule, the menu bar and Dock icons (#23), clipboard access (#22),
/// the totals and Quit (#77), for now.
struct GeneralPane: View {
    @Bindable var model: AppModel

    /// The two Save shrunk files choices (#109). Picking the folder opens the folder picker;
    /// Cancel there keeps the current choice.
    private enum SaveChoice { case inPlace, folder }

    private var saveChoice: Binding<SaveChoice> {
        Binding {
            model.destination == .inPlace ? .inPlace : .folder
        } set: { choice in
            switch choice {
            case .inPlace: model.destination = .inPlace
            case .folder: model.chooseOutputFolder(saveThere: true)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding { model.launchAtLogin.isOn } set: { model.launchAtLogin.set($0) }) {
                    Text("Launch at login")
                    if model.launchAtLogin.refused {
                        Text("macOS didn't change the login item. Change it in System Settings > General > Login Items.")
                    }
                }
                // A new switch after each refusal, so it shows the real status again, also when a
                // second refusal in a row changes nothing else.
                .id(model.launchAtLogin.refusals)
                // Also in the menu bar panel; here too, so Settings can pause it when the panel
                // does not open (#77).
                Toggle("Automatic mode", isOn: $model.automaticMode)
                LabeledContent("Optimize Clipboard") {
                    HStack {
                        HotkeyRecorder(hotkey: model.hotkey)
                        Button("Restore Default") { model.hotkey.restoreDefault() }
                            .disabled(model.hotkey.isDefault)
                    }
                }
                HotkeyWarning(hotkey: model.hotkey)
                Toggle(isOn: $model.shrinkCopiedFiles) {
                    Text("Shrink copied image files")
                    Text("A copied PNG, JPEG, HEIC, WebP, AVIF, TIFF or GIF file is shrunk into a new copy, and a WAV, AIFF or FLAC sound into an MP3 or AAC copy. The original file stays as it is.")
                }
                Toggle(isOn: $model.shrinkFilesDroppedOnIcon) {
                    Text("Shrink files dropped on the menu bar icon")
                    Text("Image files dropped on the icon shrink.")
                }
                Toggle(isOn: $model.shakeToShowDropZone) {
                    Text("Shake while dragging to show drop zone")
                    Text("Drop images on it to shrink them, as on the menu bar icon.")
                }
                Toggle(isOn: $model.optionShowsDropZone) {
                    Text("Option shows the drop zone while dragging")
                    Text("Press Option while dragging images to show the drop zone at the pointer.")
                }
                Toggle(isOn: $model.shrinkWithScrunchService) {
                    Text("\(ShrinkService.title()) in Finder")
                    Text("Right-click PNG, JPEG, HEIC, WebP, AVIF, TIFF, GIF, WAV, AIFF or FLAC files, or press ⌘⇧J, to shrink them. Change the shortcut, or hide the menu item, in System Settings > Keyboard > Keyboard Shortcuts > Services.")
                }
                Picker(selection: saveChoice) {
                    Text("In place (original backed up)").tag(SaveChoice.inPlace)
                    Text("In a folder you choose…").tag(SaveChoice.folder)
                } label: {
                    Text("Save shrunk files")
                }
                if model.outputFolderMissing {
                    WarningRow(notice: model.destination == .inPlace ? OutputFolder.notFoundInPlaceNotice : OutputFolder.notFoundNotice)
                }
                // Also while saving in place: ⌘ while dropping saves to the folder (#209).
                LabeledContent("Folder") {
                    HStack {
                        if let name = model.outputFolderName {
                            Label(name, systemImage: "folder")
                        }
                        Button(model.outputFolderName == nil ? "Choose…" : "Change…") { model.chooseOutputFolder(saveThere: false) }
                    }
                }
                LabeledContent {
                    HStack {
                        Button("Watch Screenshots Folder…") { model.addWatchedFolder(.screenshots) }
                        Button("Add…") { model.addWatchedFolder(.add) }
                    }
                } label: {
                    Text("Watched folders")
                    Text("\(WatchedFolders.newFiles) in these folders shrink in place, like a drop. Pause Automatic Mode pauses them.")
                }
                ForEach(model.watchedFolderRows) { row in
                    HStack {
                        if let name = row.name {
                            Label(name, systemImage: "folder")
                        } else {
                            WarningRow(notice: WatchedFolders.notFoundNotice)
                        }
                        Spacer()
                        Picker("Preset", selection: watchedFolderPreset(row)) {
                            Text("Default").tag(QualityPreset?.none)
                            Divider()
                            ForEach(QualityPreset.allCases, id: \.self) { preset in
                                Text(preset.title).tag(Optional(preset))
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Preset for \(row.name ?? "missing folder")")
                        Picker("Format", selection: watchedFolderFormat(row)) {
                            Text("Default").tag(OutputFormat?.none)
                            Divider()
                            ForEach(OutputFormat.allCases, id: \.self) { format in
                                Text(format.title).tag(Optional(format))
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Format for \(row.name ?? "missing folder")")
                        Button("Remove") { model.removeWatchedFolder(row.bookmark) }
                    }
                }
                Toggle(isOn: $model.showResultCapsule) {
                    Text("Show result capsule")
                    Text("Shows the result of each shrink. Restore Original always says what it did.")
                }
                Toggle(isOn: icon(\.showInMenuBar)) {
                    Text("Show in menu bar")
                    Text("When the icon is hidden, open Scrunch again to see Settings.")
                }
                Toggle("Show in Dock", isOn: icon(\.showInDock))
            }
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
            Section("Since you installed Scrunch") {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    total(model.imagesOptimized.formatted(), Statistics.imagesOptimizedLabel(model.imagesOptimized))
                    total(FileSize.string(model.bytesSaved), "saved")
                    Spacer()
                    Button("Reset") { model.resetStatistics() }
                }
            }
            // As in the menu bar panel, so Scrunch can be quit when the panel does not open (#77).
            Section {
                LabeledContent("Automatic mode and the hotkey stop until Scrunch opens again.") {
                    Button("Quit Scrunch") { NSApplication.shared.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear {
            model.refreshOutputFolder()
            model.refreshWatchedFolders()
            model.refreshPasteAccess()
            model.hotkey.dismissRefusal()
            model.launchAtLogin.refresh()
        }
    }

    /// A switch for one of the two icons. Hiding the last one asks first.
    private func icon(_ icon: WritableKeyPath<AppPresence, Bool>) -> Binding<Bool> {
        Binding { model.icons.presence[keyPath: icon] } set: { model.setIcon(icon, to: $0) }
    }

    /// A watched folder's preset (#144); nil is Default, which follows Quality.
    private func watchedFolderPreset(_ row: AppModel.WatchedFolderRow) -> Binding<QualityPreset?> {
        Binding { row.folder.preset } set: {
            model.setWatchedFolder(row.bookmark, preset: $0, format: row.folder.format)
        }
    }

    /// A watched folder's output format (#144); nil is Default, which follows Formats.
    private func watchedFolderFormat(_ row: AppModel.WatchedFolderRow) -> Binding<OutputFormat?> {
        Binding { row.folder.format } set: {
            model.setWatchedFolder(row.bookmark, preset: row.folder.preset, format: $0)
        }
    }

    private func total(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title.bold()).monospacedDigit()
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The hotkey recorder: click, then press the new shortcut. Escape cancels. A key needs ⌘ or ⌃.
/// While recording it takes every key press in the app, so it stops when it loses focus, its
/// window stops being key, or the app stops being active.
struct HotkeyRecorder: View {
    let shortcut: Shortcut
    let onStart: () -> Void
    let record: (Shortcut) -> Void
    @State private var monitor: Any?
    @FocusState private var isFocused: Bool

    var body: some View {
        Button {
            monitor == nil ? start() : stop()
        } label: {
            Text(monitor == nil ? shortcut.displayString : "Type Shortcut")
                .frame(minWidth: 96)
        }
        .accessibilityLabel("Optimize Clipboard hotkey")
        .accessibilityValue(monitor == nil ? shortcut.displayString : "Type Shortcut")
        .focusable()
        .focused($isFocused)
        .onChange(of: isFocused) { if !isFocused { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onDisappear(perform: stop)
    }

    private func start() {
        onStart()
        isFocused = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch RecorderKey(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            case let .record(new):
                stop()
                record(new)
            case .cancel:
                stop()
            case .ignore:
                break
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension HotkeyRecorder {
    /// Records into `hotkey`, the Optimize Clipboard hotkey, as Settings and onboarding do.
    init(hotkey: HotkeyController) {
        self.init(shortcut: hotkey.shortcut, onStart: hotkey.dismissRefusal) { hotkey.change(to: $0) }
    }
}

/// Why the hotkey does not work: the last recorded shortcut that was refused, or else the
/// current hotkey being unavailable. Nothing when it works.
struct HotkeyWarning: View {
    let hotkey: HotkeyController

    var body: some View {
        if let refused = hotkey.refused {
            WarningRow(notice: refused.notice)
        } else if let unavailable = hotkey.unavailable {
            WarningRow(notice: unavailable.notice)
        }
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

/// Settings > Formats: "When you shrink files", the output format per preset (#159), and "When
/// you paste"; the format per kind and per app come later.
struct FormatsPane: View {
    @Binding var pasteTargetFormats: Bool
    @Binding var outputFormats: [QualityPreset: OutputFormat]

    var body: some View {
        Form {
            Section("When you shrink files") {
                ForEach(QualityPreset.allCases, id: \.self) { preset in
                    Picker(preset.title, selection: outputFormat(for: preset)) {
                        ForEach(OutputFormat.allCases, id: \.self) { format in
                            Text(format.title).tag(format)
                            if format == .sameAsOriginal { Divider() }
                        }
                    }
                }
                Text("""
                    For dropped files, Shrink with Scrunch and watched folders. A file in another \
                    format is saved under the new extension, only when it is smaller. Images on \
                    the clipboard keep their format.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Text("At Lossless, JPEG and AVIF leave files as they are.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("""
                    Sounds do not follow this choice: WAV becomes MP3, and AIFF and FLAC become \
                    AAC. At Lossless, sounds stay as they are.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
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

    private func outputFormat(for preset: QualityPreset) -> Binding<OutputFormat> {
        Binding { outputFormats[preset] ?? .sameAsOriginal } set: { outputFormats[preset] = $0 }
    }
}

/// Settings > Apps: the app rules. A "Copied from" rule (#8) matches the app in front when you
/// copy; a "Pasted into" rule (#21) matches the app in front when you paste.
struct AppsPane: View {
    @Binding var rules: [AppRule]
    /// Formats' "Give each app the best format it accepts": paste rules need it (#21).
    let pasteTargetFormats: Bool
    /// The preset in Quality, where a new "Pasted into" rule starts.
    let quality: QualityPreset
    let openFormats: () -> Void

    var body: some View {
        Form {
            Section {
                if rules.isEmpty {
                    Text("Copies from every app use the preset in Quality.")
                        .foregroundStyle(.secondary)
                }
                // Rows read `rules` by value and find their rule by ID, so removing one leaves
                // no row binding pointing past the end of the array. An app's two rules show
                // together.
                ForEach(sortedRules) { rule in
                    HStack(spacing: 14) {
                        Picker(selection: action(of: rule.id)) {
                            if rule.kind.takesOptimizeAndSkip {
                                Text("Optimize").tag(AppRule.Action.optimize)
                                Text("Skip").tag(AppRule.Action.skip)
                                Divider()
                            }
                            ForEach(QualityPreset.allCases, id: \.self) { preset in
                                Text(preset.title).tag(AppRule.Action.preset(preset))
                            }
                        } label: {
                            Text(rule.name)
                            Text(rule.kind.title)
                        }
                        Button {
                            rules.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(rule.name), \(rule.kind.title)")
                    }
                    // A "Pasted into" rule's own switch (#120), in the row under it.
                    if rule.kind == .pastedInto {
                        Toggle(isOn: halves(of: rule.id)) {
                            Text("Halve Retina screenshots")
                            Text("Pastes Retina screenshots at half their pixel size.")
                        }
                        .accessibilityLabel("Halve Retina screenshots pasted into \(rule.name)")
                    }
                }
            } header: {
                Text("Rules")
            } footer: {
                HStack {
                    Menu("Add App") {
                        ForEach(AppRule.Kind.allCases, id: \.self) { kind in
                            Menu(kind.title) {
                                ForEach(runningApps(kind), id: \.bundleID) { app in
                                    Button(app.name) { add(app) }
                                }
                                Divider()
                                Button("Choose App…") { chooseApp(kind) }
                            }
                        }
                    }
                    .fixedSize()
                    Spacer()
                }
            }
            Section {
                Text("""
                    "Copied from" sets how copies from an app shrink. "Pasted into" sets the \
                    preset of images you paste into an app. The first paste of a copy decides its \
                    image: pasting that copy again, into any app, gives the same image.
                    """)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if !pasteTargetFormats {
                    HStack {
                        Text("\"Pasted into\" rules work only with \"Give each app the best format it accepts\" on.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Formats", action: openFormats)
                    }
                }
                Text("Password managers and content marked private are always skipped.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Apps")
    }

    private var sortedRules: [AppRule] {
        rules.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order != .orderedSame { return order == .orderedAscending }
            return first.kind == .copiedFrom && second.kind == .pastedInto
        }
    }

    private func action(of id: AppRule.ID) -> Binding<AppRule.Action> {
        Binding(
            get: { rules.first { $0.id == id }?.action ?? .optimize },
            set: { action in
                if let index = rules.firstIndex(where: { $0.id == id }) { rules[index].action = action }
            }
        )
    }

    private func halves(of id: AppRule.ID) -> Binding<Bool> {
        Binding(
            get: { rules.first { $0.id == id }?.halvesRetinaScreenshots ?? false },
            set: { halves in
                if let index = rules.firstIndex(where: { $0.id == id }) { rules[index].halvesRetinaScreenshots = halves }
            }
        )
    }

    /// A new rule of `kind` for an app with no rule of that kind yet; nil when it has one. A new
    /// "Copied from" rule starts as Skip; a new "Pasted into" rule at the preset in Quality.
    private func newRule(bundleID: String, name: String, kind: AppRule.Kind) -> AppRule? {
        guard ClipboardRules(apps: rules).canAdd(bundleID: bundleID, kind: kind) else { return nil }
        return AppRule(bundleID: bundleID, name: name, kind: kind, action: kind.newAction(quality: quality))
    }

    private func add(_ rule: AppRule) {
        var all = ClipboardRules(apps: rules)
        if all.add(rule) { rules = all.apps }
    }

    /// Open apps with a Dock icon that have no rule of `kind` yet.
    private func runningApps(_ kind: AppRule.Kind) -> [AppRule] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app in
                app.bundleIdentifier.flatMap { newRule(bundleID: $0, name: app.localizedName ?? $0, kind: kind) }
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func chooseApp(_ kind: AppRule.Kind) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier else { return }
        // The same name as `localizedName` for a running app, when the bundle has one.
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        if let rule = newRule(bundleID: bundleID, name: name, kind: kind) { add(rule) }
    }
}

/// Settings > About: icon, name and version, with the beta badge (#80). The privacy promise,
/// Acknowledgements and Website from docs/design/README.md come in a later issue.
struct AboutPane: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: AppIcon.image())
                .resizable()
                .frame(width: 92, height: 92)
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                Text("Scrunch").font(.title2.bold())
                BetaBadge()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Text("Version \(BetaBadge.version)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(22)
    }
}

/// Settings > Advanced: Maximum size (#119), the metadata switches (#10), Shrink HDR images (#171),
/// Pure-Rust JPEG encoder (#186), Pure-Rust PNG compression (#183), Own PNG quantizer (#184),
/// Pure-Rust WebP encoder (#185), Keep file dates and tags (#110), Skip files Scrunch already
/// shrank (#115), History limits (#24), the scrunch command (#141) and Export and Import
/// Settings (#148); the other rows come in later issues. Pure-Rust JPEG encoder, Pure-Rust PNG
/// compression and Pure-Rust WebP encoder show only in a Debug build (#211): their encoders do not
/// yet match the default on both size and time, and a Release build gives the engine the default
/// whatever is stored (`Settings.encoderSwitches`). The JPEG and WebP sections go too.
struct AdvancedPane: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    private let showsEncoderTestSwitches = BuildConfiguration.current.showsEncoderTestSwitches

    var body: some View {
        Form {
            Section {
                Picker(selection: $model.maximumSize) {
                    Text("Off").tag(MaximumSize?.none)
                    Divider()
                    ForEach(MaximumSize.allCases, id: \.self) { Text($0.title).tag(MaximumSize?.some($0)) }
                } label: {
                    Text("Maximum size")
                    Text("Resizes larger images so their longest side fits, keeping their shape.")
                }
            } header: {
                Text("Size")
            }
            Section {
                Toggle("Remove location", isOn: $model.removeLocation)
                Toggle("Keep other metadata", isOn: $model.keepOtherMetadata)
            } header: {
                Text("Metadata")
            }
            Section {
                Toggle(isOn: $model.shrinkHDRImages) {
                    Text("Shrink HDR images")
                    Text("Keeps them HDR. Off, only their metadata is removed.")
                }
            } header: {
                Text("HDR")
            }
            if showsEncoderTestSwitches {
                Section {
                    Toggle(isOn: $model.pureRustJPEG) {
                        Text("Pure-Rust JPEG encoder")
                        Text("Encodes JPEGs with zenjpeg instead of jpegli and mozjpeg.")
                    }
                } header: {
                    Text("JPEG")
                }
            }
            Section {
                if showsEncoderTestSwitches {
                    Toggle(isOn: $model.pureRustPNGCompression) {
                        Text("Pure-Rust PNG compression")
                        Text("The same PNGs, compressed by code written in Rust. A little slower.")
                    }
                }
                Toggle(isOn: $model.ownPNGQuantizer) {
                    Text("Own PNG quantizer")
                    Text("Picks the colors of a smaller PNG with Scrunch's own code.")
                }
            } header: {
                Text("PNG")
            }
            if showsEncoderTestSwitches {
                Section {
                    Toggle(isOn: $model.pureRustWebP) {
                        Text("Pure-Rust WebP encoder")
                        Text("Encodes photos converted to WebP with zenwebp instead of libwebp.")
                    }
                } header: {
                    Text("WebP")
                }
            }
            Section {
                Toggle(isOn: $model.keepFileDatesAndTags) {
                    Text("Keep file dates and tags")
                    Text("A shrunk file keeps its Finder tags and its created, modified and added dates.")
                }
                Toggle(isOn: $model.skipShrunkFiles) {
                    Text("Skip files Scrunch already shrank")
                    Text("Off, a file Scrunch shrank before is shrunk again.")
                }
            } header: {
                Text("Files")
            }
            Section {
                Picker(selection: $model.historyRetention) {
                    ForEach(HistoryRetention.allCases.filter { $0 != .off }, id: \.self) { Text($0.title).tag($0) }
                    Divider()
                    Text(HistoryRetention.off.title).tag(HistoryRetention.off)
                } label: {
                    Text("Keep history")
                    Text("Also how long Restore can bring an original back from History.")
                }
                Picker(selection: $model.historyMaximumSize) {
                    ForEach(HistoryMaximumSize.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text("Maximum stored")
                    Text("When History is full, the oldest images go first.")
                }
                .disabled(model.historyRetention == .off)
                LabeledContent {
                    Button("Show History…") { openWindow.history() }
                } label: {
                    Text("History")
                    Text("Stays on this Mac. Never the app, file name or text in an image.")
                }
            } header: {
                Text("History")
            }
            Section {
                Toggle(isOn: Binding { model.commandLine.isOn } set: { model.setCommandLine($0) }) {
                    Text("Allow the scrunch command")
                    if model.commandLine.refused {
                        Text("macOS didn't allow it. Try again, or check System Settings > General > Login Items.")
                    } else if model.commandLine.needsApproval {
                        Text("Allow Scrunch in System Settings > General > Login Items, so the command can reach it.")
                    } else {
                        Text("Shrinks files from Terminal with Scrunch. While on, Scrunch shows in Login Items.")
                    }
                }
                // A new switch after each refusal, so it shows the real status again, also when a
                // second refusal in a row changes nothing else.
                .id(model.commandLine.refusals)
                Toggle(isOn: $model.allowAgents) {
                    Text("Allow AI agents (MCP)")
                    Text("Lets AI agents shrink, convert and resize files and read these settings, through scrunch mcp. Needs the scrunch command. No network.")
                }
                .disabled(!model.commandLine.isOn)
                LabeledContent {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Self.commandLineTool])
                    }
                } label: {
                    Text("scrunch command")
                    Text(Self.commandLineTool.path(percentEncoded: false))
                        .textSelection(.enabled)
                }
            } header: {
                Text("Command line")
            }
            Section {
                Toggle(isOn: Binding { model.updates.isOn } set: { model.updates.set($0) }) {
                    Text("Check for updates")
                    Text("About once a day, from scrunch.pedrosousa.me. Sends nothing about you or your images.")
                }
            } header: {
                Text("Updates")
            }
            Section {
                LabeledContent {
                    HStack {
                        Button("Export Settings…") { model.exportSettings() }
                        Button("Import Settings…") { model.importSettings() }
                    }
                } label: {
                    Text("All settings")
                    Text("One file, to move your settings to another Mac. History, backups and totals stay here.")
                }
            } header: {
                Text("Export and Import")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Advanced")
    }

    /// The scrunch command in this app's bundle (#141), for a terminal: Homebrew links it onto
    /// the PATH, and a user who installed the DMG links it themselves.
    private static let commandLineTool = Bundle.main.bundleURL.appending(path: "Contents/Helpers/scrunch")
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
                isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear),
                in: .rect(cornerRadius: 12)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(nsColor: .separatorColor)),
                                  lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

extension QualityPreset {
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
        case .balanced: return "Looks nearly the same as the original. Recommended."
        case .smallest: return "You may see small changes if you zoom in."
        }
    }
}
