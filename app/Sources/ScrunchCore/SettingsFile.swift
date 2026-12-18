import Foundation
import ScrunchDecoderProtocol

/// Settings > Advanced > Export Settings… and Import Settings… (#148): every user-visible
/// setting in `Settings`, as one JSON file with a format version, to move to another Mac.
/// History, backups, the totals, onboarding, update checks and the command line switch stay on
/// this Mac.
///
/// A folder (the output folder, watched folders) is kept by its path: a security-scoped bookmark
/// works only on the Mac that made it. On import, the user grants each folder again.
///
/// To add a setting: a property here, a line in `init(_:folderPath:)`, in `apply` and in
/// `changes(from:)`; in the app, a line in `AppModel.init` and in `AppModel.reloadSettings`, so
/// an import applies it at once. Version 1 files lack it, so it is optional, or the version
/// goes up.
public struct SettingsFile: Codable, Equatable, Sendable {
    /// The format version this build writes, and the newest it reads.
    public static let currentVersion = 1
    /// The file name extension of an exported file.
    public static let fileExtension = "scrunchsettings"

    public var version: Int
    // Settings > General.
    public var automaticMode: Bool
    public var hotkey: Shortcut
    public var shrinkCopiedFiles: Bool
    public var shrinkFilesDroppedOnIcon: Bool
    public var shakeToShowDropZone: Bool
    public var optionShowsDropZone: Bool
    public var shrinkWithScrunchService: Bool
    /// Save shrunk files: the output folder's path; nil saves in place.
    public var outputFolder: String?
    /// The watched folders' paths, in the order the user added them.
    public var watchedFolders: [String]
    /// The preset and output format of each watched folder not at Default for both (#144), by
    /// path; nil when every folder is at Default. Files from before #144 lack it: Default.
    public var watchedFolderChoices: [String: WatchedFolderChoice]?
    public var showResultCapsule: Bool
    public var showInMenuBar: Bool
    public var showInDock: Bool
    // Settings > Quality, Formats and Apps.
    public var quality: QualityPreset
    public var outputFormats: [QualityPreset: OutputFormat]
    public var pasteTargetFormats: Bool
    /// Every app rule, with its kind (#21). A rule in a file from before #21 has none, and reads
    /// as "Copied from". No released build reads this file format (v0.2.0 predates it), so the
    /// version stays 1.
    public var appRules: [AppRule]
    // Settings > Advanced.
    /// Maximum size (#119); nil is Off. Version 1 files from before it lack it: Off.
    public var maximumSize: MaximumSize?
    public var removeLocation: Bool
    public var keepOtherMetadata: Bool
    public var shrinkHDRImages: Bool
    public var pureRustJPEG: Bool
    public var pureRustPNGCompression: Bool
    public var ownPNGQuantizer: Bool
    public var pureRustWebP: Bool
    public var keepFileDatesAndTags: Bool
    public var skipShrunkFiles: Bool
    public var historyRetention: HistoryRetention
    public var historyMaximumSize: HistoryMaximumSize

    /// The current settings. `folderPath` gives the path of the folder a bookmark points to;
    /// a folder it cannot find is left out, and an output folder it cannot find saves in place.
    public init(_ settings: Settings, folderPath: (Data) -> String?) {
        version = Self.currentVersion
        automaticMode = settings.automaticMode
        hotkey = settings.hotkey
        shrinkCopiedFiles = settings.shrinkCopiedFiles
        shrinkFilesDroppedOnIcon = settings.shrinkFilesDroppedOnIcon
        shakeToShowDropZone = settings.shakeToShowDropZone
        optionShowsDropZone = settings.optionShowsDropZone
        shrinkWithScrunchService = settings.shrinkWithScrunchService
        if case let .folder(bookmark) = settings.destination {
            outputFolder = folderPath(bookmark)
        }
        var paths: [String] = []
        var choices: [String: WatchedFolderChoice] = [:]
        for folder in settings.watchedFolders {
            guard let path = folderPath(folder.bookmark) else { continue }
            paths.append(path)
            if folder.preset != nil || folder.format != nil {
                choices[path] = WatchedFolderChoice(preset: folder.preset, format: folder.format)
            }
        }
        watchedFolders = paths
        watchedFolderChoices = choices.isEmpty ? nil : choices
        showResultCapsule = settings.showResultCapsule
        showInMenuBar = settings.showInMenuBar
        showInDock = settings.showInDock
        quality = settings.quality
        maximumSize = settings.maximumSize
        outputFormats = settings.outputFormats
        pasteTargetFormats = settings.pasteTargetFormats
        appRules = settings.appRules
        removeLocation = settings.removeLocation
        keepOtherMetadata = settings.keepOtherMetadata
        shrinkHDRImages = settings.shrinkHDRImages
        pureRustJPEG = settings.pureRustJPEG
        pureRustPNGCompression = settings.pureRustPNGCompression
        ownPNGQuantizer = settings.ownPNGQuantizer
        pureRustWebP = settings.pureRustWebP
        keepFileDatesAndTags = settings.keepFileDatesAndTags
        skipShrunkFiles = settings.skipShrunkFiles
        historyRetention = settings.historyRetention
        historyMaximumSize = settings.historyMaximumSize
    }

    /// The file's contents: JSON, keys sorted, so two exports of the same settings are the same.
    public func fileData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Encoding plain values and enums with raw values cannot fail.
        return (try? encoder.encode(self)) ?? Data()
    }

    /// Reads an exported file. Throws for a file from a newer Scrunch, and for any file that is
    /// not a settings file this build can read.
    public init(fileData: Data) throws(SettingsFileError) {
        struct Header: Decodable { let version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: fileData) else { throw .unreadable }
        guard header.version <= Self.currentVersion else { throw .newerVersion }
        guard header.version >= 1, let file = try? JSONDecoder().decode(Self.self, from: fileData) else {
            throw .unreadable
        }
        self = file
        // A "Pasted into" rule holds a preset only (#21): one with Optimize or Skip is dropped.
        appRules = appRules.filter(\.fitsItsKind)
    }

    /// Replaces the settings with these. Each folder that exists (`folderExists`) is granted
    /// again through `grantAccess`, which stands for the open panel: it gives the new bookmark,
    /// or nil when the user does not grant it. Returns the folders that were skipped. A skipped
    /// output folder saves in place.
    @discardableResult
    public func apply(
        to settings: Settings, folderExists: (String) -> Bool, grantAccess: (String) -> Data?
    ) -> [SkippedFolder] {
        let plan = folderPlan(folderExists: folderExists)
        var granted: [String: Data] = [:]
        var skipped = plan.missing.map { SkippedFolder(path: $0, reason: .notFound) }
        for path in plan.toGrant {
            if let bookmark = grantAccess(path) {
                granted[path] = bookmark
            } else {
                skipped.append(SkippedFolder(path: path, reason: .notGranted))
            }
        }
        settings.automaticMode = automaticMode
        settings.hotkey = hotkey
        settings.shrinkCopiedFiles = shrinkCopiedFiles
        settings.shrinkFilesDroppedOnIcon = shrinkFilesDroppedOnIcon
        settings.shakeToShowDropZone = shakeToShowDropZone
        settings.optionShowsDropZone = optionShowsDropZone
        settings.shrinkWithScrunchService = shrinkWithScrunchService
        settings.destination = outputFolder.flatMap { granted[$0] }.map { .folder(bookmark: $0) } ?? .inPlace
        settings.watchedFolders = watchedFolders.compactMap { path in
            granted[path].map { bookmark in
                let choice = watchedFolderChoices?[path]
                return WatchedFolder(bookmark: bookmark, preset: choice?.preset, format: choice?.format)
            }
        }
        settings.showResultCapsule = showResultCapsule
        settings.showInMenuBar = showInMenuBar
        settings.showInDock = showInDock
        settings.quality = quality
        settings.maximumSize = maximumSize
        for preset in QualityPreset.allCases {
            settings.setOutputFormat(outputFormats[preset] ?? .sameAsOriginal, for: preset)
        }
        settings.pasteTargetFormats = pasteTargetFormats
        settings.appRules = appRules
        settings.removeLocation = removeLocation
        settings.keepOtherMetadata = keepOtherMetadata
        settings.shrinkHDRImages = shrinkHDRImages
        settings.pureRustJPEG = pureRustJPEG
        settings.pureRustPNGCompression = pureRustPNGCompression
        settings.ownPNGQuantizer = ownPNGQuantizer
        settings.pureRustWebP = pureRustWebP
        settings.keepFileDatesAndTags = keepFileDatesAndTags
        settings.skipShrunkFiles = skipShrunkFiles
        settings.historyRetention = historyRetention
        settings.historyMaximumSize = historyMaximumSize
        return skipped
    }

    /// What the confirmation names: each setting these settings would change in `current`,
    /// in the order Settings shows them.
    public func changes(from current: SettingsFile) -> [String] {
        var names: [String] = []
        func name<Value: Equatable>(_ setting: KeyPath<Self, Value>, _ label: String) {
            if self[keyPath: setting] != current[keyPath: setting] { names.append(label) }
        }
        name(\.automaticMode, "Automatic mode")
        name(\.hotkey, "Optimize Clipboard hotkey")
        name(\.shrinkCopiedFiles, "Shrink copied image files")
        name(\.shrinkFilesDroppedOnIcon, "Shrink files dropped on the menu bar icon")
        name(\.shakeToShowDropZone, "Shake while dragging to show drop zone")
        name(\.optionShowsDropZone, "Option shows the drop zone while dragging")
        name(\.shrinkWithScrunchService, "Shrink with Scrunch in Finder")
        name(\.outputFolder, "Save shrunk files")
        name(\.watchedFolders, "Watched folders")
        name(\.watchedFolderChoices, "Watched folder presets and formats")
        name(\.showResultCapsule, "Show result capsule")
        name(\.showInMenuBar, "Show in menu bar")
        name(\.showInDock, "Show in Dock")
        name(\.quality, "Quality preset")
        name(\.maximumSize, "Maximum size")
        name(\.outputFormats, "Output formats")
        name(\.pasteTargetFormats, "Give each app the best format it accepts")
        // Each kind of app rule is named on its own (#21).
        name(\.copyRules, "App rules")
        name(\.pasteRules, "App rules (Pasted into)")
        name(\.removeLocation, "Remove location")
        name(\.keepOtherMetadata, "Keep other metadata")
        name(\.shrinkHDRImages, "Shrink HDR images")
        name(\.pureRustJPEG, "Pure-Rust JPEG encoder")
        name(\.pureRustPNGCompression, "Pure-Rust PNG compression")
        name(\.ownPNGQuantizer, "Own PNG quantizer")
        name(\.pureRustWebP, "Pure-Rust WebP encoder")
        name(\.keepFileDatesAndTags, "Keep file dates and tags")
        name(\.skipShrunkFiles, "Skip files Scrunch already shrank")
        name(\.historyRetention, "Keep history")
        name(\.historyMaximumSize, "Maximum stored")
        return names
    }

    private var copyRules: [AppRule] { appRules.ofKind(.copiedFrom) }
    private var pasteRules: [AppRule] { appRules.ofKind(.pastedInto) }

    /// What the confirmation says: the settings that change, and, when the file has a folder on
    /// this Mac, that Scrunch asks for each folder again.
    public static func confirmationMessage(changes: [String], folderPlan: FolderPlan) -> String {
        let message = "They replace these settings: \(changes.joined(separator: ", "))."
        return folderPlan.toGrant.isEmpty ? message : message + " Scrunch asks for each folder again."
    }

    /// Which folders to ask the user for again, and which are not on this Mac, each once, in
    /// the order the file lists them: the output folder first.
    public func folderPlan(folderExists: (String) -> Bool) -> FolderPlan {
        var plan = FolderPlan()
        for path in ([outputFolder].compactMap { $0 } + watchedFolders)
        where !plan.toGrant.contains(path) && !plan.missing.contains(path) {
            if folderExists(path) { plan.toGrant.append(path) } else { plan.missing.append(path) }
        }
        return plan
    }
}

/// A watched folder's own preset and output format in an exported file (#144); nil is Default.
public struct WatchedFolderChoice: Codable, Equatable, Sendable {
    public var preset: QualityPreset?
    public var format: OutputFormat?

    public init(preset: QualityPreset? = nil, format: OutputFormat? = nil) {
        self.preset = preset
        self.format = format
    }
}

/// Import's folders (#148): the ones to grant again through an open panel, and the ones that
/// do not exist on this Mac, which are skipped.
public struct FolderPlan: Equatable, Sendable {
    public var toGrant: [String] = []
    public var missing: [String] = []

    public init(toGrant: [String] = [], missing: [String] = []) {
        self.toGrant = toGrant
        self.missing = missing
    }
}

/// A folder in an imported file that Import left out.
public struct SkippedFolder: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// No folder at that path on this Mac.
        case notFound
        /// The user cancelled the open panel for it.
        case notGranted
    }

    public let path: String
    public let reason: Reason

    public init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}

/// Why Import refused a file. Nothing changes.
public enum SettingsFileError: Error, Equatable {
    /// The file is from a newer Scrunch, with settings this version does not know.
    case newerVersion
    /// The file is not a Scrunch settings file, or it is damaged.
    case unreadable

    /// What the alert says.
    public var message: String {
        switch self {
        case .newerVersion: return "These settings are from a newer version of Scrunch. Update Scrunch, then import them again."
        case .unreadable: return "This file is not a Scrunch settings file, or it is damaged."
        }
    }
}

extension OutputFormat: Codable {}
extension HistoryRetention: Codable {}
extension HistoryMaximumSize: Codable {}
extension MaximumSize: Codable {}
extension QualityPreset: CodingKeyRepresentable {}
