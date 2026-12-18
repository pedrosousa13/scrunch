import ScrunchDecoderProtocol
import UniformTypeIdentifiers

/// What the user configured about automatic mode: a rule per source app (#8), and a rule per
/// paste target (#21).
public struct ClipboardRules: Equatable, Sendable {
    /// At most one rule per bundle ID and kind; the first one wins.
    public var apps: [AppRule]

    public init(apps: [AppRule] = []) {
        self.apps = apps
    }

    /// The "Copied from" rule for `sourceApp`. Paste rules never match a copy.
    public func rule(for sourceApp: String?) -> AppRule? {
        guard let sourceApp else { return nil }
        return apps.first { $0.bundleID == sourceApp && $0.kind == .copiedFrom }
    }

    /// The preset for a copy from `sourceApp`: the rule's preset, or `global` for any other app.
    public func preset(for sourceApp: String?, global: QualityPreset) -> QualityPreset {
        if case let .preset(preset) = rule(for: sourceApp)?.action { return preset }
        return global
    }

    /// The "Pasted into" rule for the paste target `target`; nil when it has none.
    public func pasteRule(for target: String?) -> AppRule? {
        guard let target else { return nil }
        return apps.first { $0.bundleID == target && $0.kind == .pastedInto }
    }

    /// The preset of the "Pasted into" rule for the paste target `target`; nil when it has none.
    public func pastePreset(for target: String?) -> QualityPreset? {
        if case let .preset(preset) = pasteRule(for: target)?.action { return preset }
        return nil
    }

    /// True when the app has no rule of this kind yet.
    public func canAdd(bundleID: String, kind: AppRule.Kind) -> Bool {
        !apps.contains { $0.bundleID == bundleID && $0.kind == kind }
    }

    /// Adds `rule`, unless its app has a rule of its kind already. Returns whether it added it.
    public mutating func add(_ rule: AppRule) -> Bool {
        guard canAdd(bundleID: rule.bundleID, kind: rule.kind) else { return false }
        apps.append(rule)
        return true
    }
}

/// What Scrunch does for one app, found by its bundle ID. A "Copied from" rule matches the
/// frontmost app at copy time: Optimize, Skip or a preset. A "Pasted into" rule matches the
/// paste target (#21) and holds a preset only. An app has at most one rule of each kind.
public struct AppRule: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Action: Codable, Equatable, Hashable, Sendable {
        /// Optimize with the global preset.
        case optimize
        case skip
        /// Optimize with this preset instead of the global one.
        case preset(QualityPreset)
    }

    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        /// Matches the frontmost app at copy time.
        case copiedFrom
        /// Matches the paste target: the frontmost app when an app reads Scrunch's promise.
        case pastedInto

        /// What Settings > Apps shows.
        public var title: String {
            switch self {
            case .copiedFrom: return "Copied from"
            case .pastedInto: return "Pasted into"
            }
        }

        /// Whether a rule of this kind can Optimize or Skip; a "Pasted into" rule holds a preset
        /// only.
        public var takesOptimizeAndSkip: Bool { self == .copiedFrom }

        /// A new rule's action: Skip for "Copied from", `quality` for "Pasted into".
        public func newAction(quality: QualityPreset) -> Action {
            takesOptimizeAndSkip ? .skip : .preset(quality)
        }
    }

    /// One rule per app and kind.
    public struct ID: Hashable, Sendable {
        public let bundleID: String
        public let kind: Kind
    }

    public var bundleID: String
    /// The app's name, shown in Settings.
    public var name: String
    /// Rules stored before #21 have none: they are "Copied from".
    public var kind: Kind
    public var action: Action
    /// "Halve Retina screenshots" (#120): a 2x screenshot pasted into the app goes out at half
    /// its width and height. A "Pasted into" rule's only, and off unless turned on; a
    /// "Copied from" rule never halves, even when set to.
    public var halvesRetinaScreenshots: Bool {
        didSet { if kind != .pastedInto { halvesRetinaScreenshots = false } }
    }
    public var id: ID { ID(bundleID: bundleID, kind: kind) }

    public init(
        bundleID: String, name: String, kind: Kind = .copiedFrom, action: Action, halvesRetinaScreenshots: Bool = false
    ) {
        self.bundleID = bundleID
        self.name = name
        self.kind = kind
        self.action = action
        self.halvesRetinaScreenshots = kind == .pastedInto && halvesRetinaScreenshots
    }

    private enum CodingKeys: String, CodingKey {
        case bundleID, name, kind, action, halvesRetinaScreenshots
    }

    /// A rule stored before #120 has no halving: it does not halve.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .copiedFrom
        action = try container.decode(Action.self, forKey: .action)
        let halves = try container.decodeIfPresent(Bool.self, forKey: .halvesRetinaScreenshots) ?? false
        halvesRetinaScreenshots = kind == .pastedInto && halves
    }

    /// Halving is written only when on, so a rule that does not halve is stored as before #120.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bundleID, forKey: .bundleID)
        try container.encode(name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encode(action, forKey: .action)
        if kind == .pastedInto, halvesRetinaScreenshots { try container.encode(true, forKey: .halvesRetinaScreenshots) }
    }

    /// False for a "Pasted into" rule with Optimize or Skip, which only a stored value or a
    /// settings file can hold: such a rule is dropped when read.
    public var fitsItsKind: Bool {
        if kind.takesOptimizeAndSkip { return true }
        if case .preset = action { return true }
        return false
    }
}

extension [AppRule] {
    /// The rules of `kind`, in order.
    public func ofKind(_ kind: AppRule.Kind) -> [AppRule] { filter { $0.kind == kind } }
}

public enum ClipboardDecision: Equatable, Sendable {
    case optimize
    /// Copied files only: each file's type decides next (`ClipboardPolicy.decideFile`), and
    /// together they decide what the run does (`ClipboardPolicy.decideCopiedFiles(_:)`).
    case optimizeFile
    case skip(SkipReason)
}

/// What a run does with the files on the clipboard (#73).
public enum CopiedFilesDecision: Equatable, Sendable {
    /// For each file, in order: `.optimize` shrinks it into a new copy, `.skip` keeps it as it is.
    case shrink([ClipboardDecision])
    /// No file is a PNG or a JPEG.
    case skip(SkipReason)
}

public enum SkipReason: Equatable, Sendable {
    case noImage
    /// The clipboard has an image, but not in a format the clipboard path takes (PNG, JPEG, HEIC
    /// and AVIF).
    case unsupportedImage
    case multipleItems
    /// A copied file, with "Shrink copied image files" off: its image is only the file icon.
    case fileURL
    /// Several copied files, none of them a PNG or a JPEG, for different reasons (#73).
    case noImageFiles
    /// A copied folder (#65).
    case folder
    /// A copied file that is not an image (#65).
    case notImageFile
    /// A copied file that cannot be read: an iCloud file that is not downloaded, no
    /// permission, a symbolic link, or a file too large to be an image the engine takes (#65).
    case fileNotAvailable
    /// Marked by the source app as a password or other secret (nspasteboard.org).
    case concealed
    /// Marked by the source app as short-lived (nspasteboard.org).
    case transient
    /// Made by an app, not copied by the user (nspasteboard.org).
    case autoGenerated
    /// Scrunch wrote this clipboard itself.
    case optimizedByScrunch
    /// A file Scrunch wrote and marked (`ShrunkMark`, #115), unchanged since, with "Skip files
    /// Scrunch already shrank" on.
    case alreadyShrunk
    /// The output folder chosen in Settings (#109) cannot be found: nothing was written.
    case outputFolderNotFound
    /// A file to save as JPEG (#159) has transparency, which JPEG cannot keep: it is left as it
    /// is, never flattened.
    case hasTransparency
    /// The file in the new format (#159) could not be written beside its original: the name is
    /// taken, or the sandbox refused it. The original is left as it is.
    case convertedFileNotWritten
    /// The Lossless preset's output format (#159) is JPEG or AVIF, which lose detail: the file is
    /// left as it is, never written lossy at Lossless.
    case lossyFormatAtLossless
    /// A sound file (#139) at the Lossless preset: MP3 and AAC lose detail, so it is left as it
    /// is.
    case losslessPreset
    /// A digitally signed PDF (#135): a shrink would make its signature invalid. The capsule
    /// offers Shrink anyway.
    case signedPDF
    /// A skip rule for the source app; carries the app name from the rule.
    case ignoredSourceApp(String)

    /// Too common to report: every text copy, and every clipboard Scrunch writes itself.
    public var isQuiet: Bool {
        switch self {
        case .noImage, .optimizedByScrunch: return true
        default: return false
        }
    }
}

/// Decides whether automatic mode optimizes the clipboard. Pure: it sees only type identifiers.
public enum ClipboardPolicy {
    /// Scrunch adds this type to every clipboard it writes.
    public static let markerType = "me.pedrosousa.scrunch.optimized"

    /// The image types the clipboard path shrinks (#114). An item with several of them is read
    /// as the first in this order (`Pasteboard.readImage()`).
    static let imageTypes: [ImageType] = [.png, .jpeg, .heic, .avif]
    static let fileURL = UTType.fileURL.identifier
    static let concealed = "org.nspasteboard.ConcealedType"
    static let transient = "org.nspasteboard.TransientType"
    static let autoGenerated = "org.nspasteboard.AutoGeneratedType"

    /// - Parameters:
    ///   - items: the type identifiers of each pasteboard item.
    ///   - sourceApp: bundle ID of the app that copied, when known.
    ///   - shrinksFiles: "Shrink copied image files" is on (#65).
    public static func decide(
        items: [[String]], sourceApp: String?, rules: ClipboardRules, shrinksFiles: Bool = false
    ) -> ClipboardDecision {
        // The checks that win over everything else look at every item.
        let all = Set(items.joined())
        if all.contains(markerType) { return .skip(.optimizedByScrunch) }
        if all.contains(concealed) { return .skip(.concealed) }
        if all.contains(transient) { return .skip(.transient) }
        if all.contains(autoGenerated) { return .skip(.autoGenerated) }
        if let rule = rules.rule(for: sourceApp), rule.action == .skip {
            return .skip(.ignoredSourceApp(rule.name))
        }
        if shrinksFiles, let files = decideFiles(items: items) { return files }
        guard items.count <= 1 else { return .skip(.multipleItems) }
        if all.contains(fileURL) { return .skip(.fileURL) }
        if imageTypes.contains(where: { all.contains($0.rawValue) }) { return .optimize }
        if all.contains(where: isImage) { return .skip(.unsupportedImage) }
        return .skip(.noImage)
    }

    /// For a clipboard of copied files only, with "Shrink copied image files" on: one or more
    /// files are `.optimizeFile`, and a file Scrunch wrote is not shrunk again. Nil for any other
    /// clipboard. The hotkey uses this on its own, without `decide`'s other skips.
    public static func decideFiles(items: [[String]]) -> ClipboardDecision? {
        guard !items.isEmpty, items.allSatisfy({ $0.contains(fileURL) }) else { return nil }
        if items.contains(where: { $0.contains(markerType) }) { return .skip(.optimizedByScrunch) }
        return .optimizeFile
    }

    /// For `.optimizeFile`: `files` holds the decision for each copied file, in order, from
    /// `decideFile`. With at least one PNG or JPEG, each of those is shrunk and every other file
    /// is kept as it is, in its place (#73). With none, the copy is skipped: for the reason all
    /// the files share, or `.noImageFiles` when their reasons differ.
    public static func decideCopiedFiles(_ files: [ClipboardDecision]) -> CopiedFilesDecision {
        if files.contains(.optimize) { return .shrink(files) }
        let reasons = files.compactMap { decision -> SkipReason? in
            if case let .skip(reason) = decision { return reason }
            return nil
        }
        guard let first = reasons.first else { return .skip(.fileNotAvailable) }
        return .skip(reasons.allSatisfy { $0 == first } ? first : .noImageFiles)
    }

    /// For `.optimizeFile`, and for a dropped file: decides from the type of the file, or nil
    /// when it cannot be read. `.optimize` means a PNG, a JPEG, a HEIC (#161), a WebP (#162), an
    /// AVIF (#163), a TIFF (#164), a GIF (#131), an MP4 or a MOV (#125) file, a WAV, AIFF or
    /// FLAC sound (#139), or a PDF (#134); reading the file then decides its format from its bytes
    /// (`CopiedFile.read`). A file of these types that `isMarked` (`ShrunkMark`, #115) is skipped.
    /// The caller reads the mark only while "Skip files Scrunch already shrank" is on, so with it
    /// off `isMarked` is false.
    public static func decideFile(contentType: String?, isMarked: Bool = false) -> ClipboardDecision {
        guard let identifier = contentType, let type = UTType(identifier) else { return .skip(.fileNotAvailable) }
        // A package, such as an app, shows as one file in Finder.
        if type.conforms(to: .directory) && !type.conforms(to: .package) { return .skip(.folder) }
        // UniformTypeIdentifiers names no AVIF type.
        if [.png, .jpeg, .heic, .heif, .webP, UTType(ImageType.avif.rawValue), .tiff, .gif, .mpeg4Movie, .quickTimeMovie, .pdf]
            .contains(type) {
            return isMarked ? .skip(.alreadyShrunk) : .optimize
        }
        // A WAV, AIFF or FLAC sound (#139).
        if [.wav, .aiff, UTType("public.aifc-audio"), UTType(ImageType.flac.rawValue)].contains(type) {
            return isMarked ? .skip(.alreadyShrunk) : .optimize
        }
        if type.conforms(to: .image) { return .skip(.unsupportedImage) }
        return .skip(.notImageFile)
    }

    static func isImage(_ identifier: String) -> Bool {
        UTType(identifier)?.conforms(to: .image) ?? false
    }
}
