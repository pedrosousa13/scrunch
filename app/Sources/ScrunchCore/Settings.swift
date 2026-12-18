import Foundation

/// User preferences, stored in `UserDefaults`. Sendable because `UserDefaults` is thread-safe,
/// so a run off the main actor can read the current preset.
public struct Settings: @unchecked Sendable {
    private static let automaticModeKey = "automaticMode"
    private static let qualityKey = "quality"
    private static let pasteTargetFormatsKey = "pasteTargetFormats"
    private static let appRulesKey = "appRules"
    private static let pasteRulesKey = "pasteRules"
    private static let showResultCapsuleKey = "showResultCapsule"
    private static let removeLocationKey = "removeLocation"
    private static let keepOtherMetadataKey = "keepOtherMetadata"
    private static let shrinkHDRImagesKey = "shrinkHDRImages"
    private static let pureRustPNGCompressionKey = "pureRustPNGCompression"
    private static let ownPNGQuantizerKey = "ownPNGQuantizer"
    private static let keepFileDatesAndTagsKey = "keepFileDatesAndTags"
    private static let skipShrunkFilesKey = "skipShrunkFiles"
    private static let pureRustWebPKey = "pureRustWebP"
    private static let pureRustJPEGKey = "pureRustJPEG"
    private static let hotkeyKey = "hotkey"
    private static let showInMenuBarKey = "showInMenuBar"
    private static let showInDockKey = "showInDock"
    private static let historyRetentionKey = "historyRetention"
    private static let historyMaximumSizeKey = "historyMaximumSize"
    private static let maximumSizeKey = "maximumSize"
    private static let shrinkCopiedFilesKey = "shrinkCopiedFiles"
    private static let shrinkWithScrunchServiceKey = "shrinkWithScrunchService"
    private static let destinationKey = "destination"
    private static let outputFolderKey = "outputFolder"
    private static let watchedFoldersKey = "watchedFolders"
    private static let shakeToShowDropZoneKey = "shakeToShowDropZone"
    private static let optionShowsDropZoneKey = "optionShowsDropZone"
    private static let shrinkFilesDroppedOnIconKey = "shrinkFilesDroppedOnIcon"
    private static func outputFormatKey(_ preset: QualityPreset) -> String { "outputFormat.\(preset.rawValue)" }
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether new clipboard images are optimized without the hotkey. On unless the user paused it.
    public var automaticMode: Bool {
        get { defaults.object(forKey: Self.automaticModeKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.automaticModeKey) }
    }

    /// The quality preset every optimization uses. Balanced unless the user chose another.
    public var quality: QualityPreset {
        get { defaults.string(forKey: Self.qualityKey).flatMap(QualityPreset.init) ?? .balanced }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.qualityKey) }
    }

    /// Settings > Advanced: Maximum size (#119), the longest side of every image Scrunch shrinks.
    /// Off (nil) unless the user chose one, and Off when the stored value is not one of the
    /// choices.
    public var maximumSize: MaximumSize? {
        get { (defaults.object(forKey: Self.maximumSizeKey) as? Int).flatMap(MaximumSize.init) }
        nonmutating set {
            if let newValue {
                defaults.set(newValue.rawValue, forKey: Self.maximumSizeKey)
            } else {
                defaults.removeObject(forKey: Self.maximumSizeKey)
            }
        }
    }

    /// "Give each app the best format it accepts": promise every format, made for the app
    /// that pastes. On unless the user turned it off.
    public var pasteTargetFormats: Bool {
        get { defaults.object(forKey: Self.pasteTargetFormatsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.pasteTargetFormatsKey) }
    }

    /// Settings > Apps: the app rules, as JSON, copy rules first. None unless the user added
    /// some, and none of a kind when its stored data cannot be read. A paste rule with Optimize
    /// or Skip is dropped. Paste rules (#21) have a key
    /// of their own, so a build from before them, which reads only "appRules", never takes one
    /// for a copy rule.
    public var appRules: [AppRule] {
        get {
            func rules(_ key: String) -> [AppRule] {
                guard let data = defaults.data(forKey: key) else { return [] }
                return (try? JSONDecoder().decode([AppRule].self, from: data)) ?? []
            }
            return rules(Self.appRulesKey).ofKind(.copiedFrom)
                + rules(Self.pasteRulesKey).ofKind(.pastedInto).filter(\.fitsItsKind)
        }
        nonmutating set {
            let copy = newValue.ofKind(.copiedFrom)
            let paste = newValue.ofKind(.pastedInto)
            defaults.set(try? JSONEncoder().encode(copy), forKey: Self.appRulesKey)
            if paste.isEmpty {
                defaults.removeObject(forKey: Self.pasteRulesKey)
            } else {
                defaults.set(try? JSONEncoder().encode(paste), forKey: Self.pasteRulesKey)
            }
        }
    }

    /// Settings > General: show the result capsule after a run. On unless the user turned it off.
    public var showResultCapsule: Bool {
        get { defaults.object(forKey: Self.showResultCapsuleKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.showResultCapsuleKey) }
    }

    /// Settings > General: shrink a copied PNG or JPEG file into a new copy on the clipboard (#65).
    /// On unless the user turned it off.
    public var shrinkCopiedFiles: Bool {
        get { defaults.object(forKey: Self.shrinkCopiedFilesKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.shrinkCopiedFilesKey) }
    }

    /// Settings > General: "Shrink with Scrunch" in Finder's right-click menu and the Services
    /// menu shrinks the selected files, saved where Save shrunk files says (#107). On unless the
    /// user turned it off.
    public var shrinkWithScrunchService: Bool {
        get { defaults.object(forKey: Self.shrinkWithScrunchServiceKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.shrinkWithScrunchServiceKey) }
    }

    /// Settings > General: Save shrunk files (#109). In place unless the user chose a folder; the
    /// folder is kept as its bookmark, and as `outputFolder`.
    public var destination: ShrunkFileDestination {
        get { defaults.data(forKey: Self.destinationKey).map { .folder(bookmark: $0) } ?? .inPlace }
        nonmutating set {
            switch newValue {
            case .inPlace:
                keepLegacyFolder()
                defaults.removeObject(forKey: Self.destinationKey)
            case let .folder(bookmark):
                outputFolder = bookmark
                defaults.set(bookmark, forKey: Self.destinationKey)
            }
        }
    }

    /// A folder saved before #209 is only under the destination key, which `.inPlace` removes:
    /// copies it to `outputFolder`'s own key first, so ⌘ while dropping still finds it. Does
    /// nothing when that key holds a folder already, or there is none.
    private func keepLegacyFolder() {
        guard defaults.data(forKey: Self.outputFolderKey) == nil,
              let legacy = defaults.data(forKey: Self.destinationKey) else { return }
        defaults.set(legacy, forKey: Self.outputFolderKey)
    }

    /// The last output folder the user chose, as its bookmark, also while Save shrunk files is in
    /// place: ⌘ while dropping saves there (#209). Nil until the user chooses one. A folder saved
    /// before #209 is Save shrunk files' own.
    public var outputFolder: Data? {
        get { defaults.data(forKey: Self.outputFolderKey) ?? defaults.data(forKey: Self.destinationKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.outputFolderKey) }
    }

    /// Settings > General: Watched folders (#108), in the order the user added them, each with
    /// its preset and output format (#144). None unless the user added some. A folder stored
    /// before #144, as its bookmark alone, is at Default for both.
    public var watchedFolders: [WatchedFolder] {
        get {
            defaults.array(forKey: Self.watchedFoldersKey)?.compactMap { item in
                if let bookmark = item as? Data { return WatchedFolder(bookmark: bookmark) }
                guard let record = item as? [String: Any], let bookmark = record["bookmark"] as? Data else { return nil }
                return WatchedFolder(
                    bookmark: bookmark,
                    preset: (record["preset"] as? String).flatMap(QualityPreset.init),
                    format: (record["format"] as? String).flatMap(OutputFormat.init)
                )
            } ?? []
        }
        nonmutating set {
            let records = newValue.map { folder -> [String: Any] in
                var record: [String: Any] = ["bookmark": folder.bookmark]
                record["preset"] = folder.preset?.rawValue
                record["format"] = folder.format?.rawValue
                return record
            }
            defaults.set(records, forKey: Self.watchedFoldersKey)
        }
    }

    /// Settings > Formats > "When you shrink files" (#159): the format files shrunk at `preset`
    /// are saved in. Same as original unless the user chose another, and when the stored value
    /// cannot be read.
    public func outputFormat(for preset: QualityPreset) -> OutputFormat {
        defaults.string(forKey: Self.outputFormatKey(preset)).flatMap(OutputFormat.init) ?? .sameAsOriginal
    }

    /// `outputFormat(for:)` for every preset.
    public var outputFormats: [QualityPreset: OutputFormat] {
        Dictionary(uniqueKeysWithValues: QualityPreset.allCases.map { ($0, outputFormat(for: $0)) })
    }

    public func setOutputFormat(_ format: OutputFormat, for preset: QualityPreset) {
        defaults.set(format.rawValue, forKey: Self.outputFormatKey(preset))
    }

    /// Settings > General: "Shake while dragging to show drop zone" (#104). On unless the user
    /// turned it off; off, a shake does nothing.
    public var shakeToShowDropZone: Bool {
        get { defaults.object(forKey: Self.shakeToShowDropZoneKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.shakeToShowDropZoneKey) }
    }

    /// Settings > General: "Option shows the drop zone while dragging" (#104). On unless the user
    /// turned it off; off, Option does nothing during a drag.
    public var optionShowsDropZone: Bool {
        get { defaults.object(forKey: Self.optionShowsDropZoneKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.optionShowsDropZoneKey) }
    }

    /// Settings > General: "Shrink files dropped on the menu bar icon" (#103, #104). On unless the
    /// user turned it off; off, the icon takes no drop and shows no highlight.
    public var shrinkFilesDroppedOnIcon: Bool {
        get { defaults.object(forKey: Self.shrinkFilesDroppedOnIconKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.shrinkFilesDroppedOnIconKey) }
    }

    /// Settings > Advanced: remove where a photo was taken (GPS data). On unless the user turned it off.
    public var removeLocation: Bool {
        get { defaults.object(forKey: Self.removeLocationKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.removeLocationKey) }
    }

    /// Settings > Advanced: keep the rest of the metadata, such as the camera and the date. Off
    /// unless the user turned it on.
    public var keepOtherMetadata: Bool {
        get { defaults.object(forKey: Self.keepOtherMetadataKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.keepOtherMetadataKey) }
    }

    /// Settings > Advanced: shrink an HDR image and keep it HDR (#171). Off, an HDR image only
    /// has its metadata blanked in place, as before #171. On unless the user turned it off.
    public var shrinkHDRImages: Bool {
        get { defaults.object(forKey: Self.shrinkHDRImagesKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.shrinkHDRImagesKey) }
    }

    /// Settings > Advanced: compress PNGs with zenflate, in Rust, in place of C libdeflate
    /// (#183). The PNG is byte-identical; the final search takes a little longer. Off unless the
    /// user turned it on.
    public var pureRustPNGCompression: Bool {
        get { defaults.object(forKey: Self.pureRustPNGCompressionKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.pureRustPNGCompressionKey) }
    }

    /// Settings > Advanced: lossy PNG palettes come from Scrunch's own quantizer instead of
    /// libimagequant (#184). Off unless the user turned it on.
    public var ownPNGQuantizer: Bool {
        get { defaults.object(forKey: Self.ownPNGQuantizerKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.ownPNGQuantizerKey) }
    }
    /// Settings > Advanced: a file Scrunch writes keeps its Finder **Tags**, creation date,
    /// modification date and Date Added (#110). On unless the user turned it off.
    public var keepFileDatesAndTags: Bool {
        get { defaults.object(forKey: Self.keepFileDatesAndTagsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.keepFileDatesAndTagsKey) }
    }
    /// Settings > Advanced: "Skip files Scrunch already shrank" (#115). A dropped or copied file
    /// with Scrunch's mark that still matches (`ShrunkMark`) is skipped. Off, it shrinks again.
    /// On unless the user turned it off.
    public var skipShrunkFiles: Bool {
        get { defaults.object(forKey: Self.skipShrunkFilesKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.skipShrunkFilesKey) }
    }
    /// Settings > Advanced: encode lossy WebP with zenwebp, a pure-Rust encoder, instead of
    /// libwebp (#185). Lossless WebP stays with libwebp either way. Off unless the user turned
    /// it on.
    public var pureRustWebP: Bool {
        get { defaults.object(forKey: Self.pureRustWebPKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.pureRustWebPKey) }
    }
    /// Settings > Advanced: encode JPEG with zenjpeg, a pure-Rust encoder, instead of jpegli and
    /// mozjpeg (#186): the quality search, an HDR JPEG's images and conversions to JPEG. The
    /// lossless rewrite stays with mozjpeg either way. Off unless the user turned it on.
    public var pureRustJPEG: Bool {
        get { defaults.object(forKey: Self.pureRustJPEGKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.pureRustJPEGKey) }
    }

    /// The two metadata settings, as every engine request takes them.
    public var metadata: MetadataPolicy {
        MetadataPolicy(removeLocation: removeLocation, keepOther: keepOtherMetadata)
    }

    /// Settings > General: the Optimize Clipboard hotkey, as JSON. ⌃⇧C unless the user recorded
    /// another, and ⌃⇧C when the stored data cannot be read.
    public var hotkey: Shortcut {
        get {
            guard let data = defaults.data(forKey: Self.hotkeyKey) else { return .optimizeClipboard }
            return (try? JSONDecoder().decode(Shortcut.self, from: data)) ?? .optimizeClipboard
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.hotkeyKey) }
    }

    /// Settings > General: show the menu bar icon. On unless the user hid it.
    public var showInMenuBar: Bool {
        get { defaults.object(forKey: Self.showInMenuBarKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.showInMenuBarKey) }
    }

    /// Settings > General: show a Dock icon. Off unless the user turned it on: Scrunch is a
    /// menu bar app.
    public var showInDock: Bool {
        get { defaults.object(forKey: Self.showInDockKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.showInDockKey) }
    }

    /// Settings > Advanced: how long History keeps an entry. 7 days unless the user chose another.
    public var historyRetention: HistoryRetention {
        get { defaults.string(forKey: Self.historyRetentionKey).flatMap(HistoryRetention.init) ?? .sevenDays }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.historyRetentionKey) }
    }

    /// Settings > Advanced: how much image data History may keep. 500 MB unless the user chose another.
    public var historyMaximumSize: HistoryMaximumSize {
        get { (defaults.object(forKey: Self.historyMaximumSizeKey) as? Int).flatMap(HistoryMaximumSize.init) ?? .megabytes500 }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.historyMaximumSizeKey) }
    }
}
