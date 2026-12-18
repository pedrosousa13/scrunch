import Foundation
import ScrunchCore
import Testing

@Suite struct SettingsTests {
    private func withPrivateDefaults(_ body: (UserDefaults) -> Void) {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test func automaticModeIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).automaticMode)
        }
    }

    @Test func locationIsRemovedAndOtherMetadataDroppedByDefault() {
        withPrivateDefaults { defaults in
            let settings = Settings(defaults: defaults)

            #expect(settings.removeLocation)
            #expect(!settings.keepOtherMetadata)
            #expect(settings.metadata == MetadataPolicy(removeLocation: true, keepOther: false))
        }
    }

    @Test func theMetadataSettingsAreRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).removeLocation = false
            Settings(defaults: defaults).keepOtherMetadata = true

            #expect(Settings(defaults: defaults).metadata == MetadataPolicy(removeLocation: false, keepOther: true))
        }
    }

    @Test func qualityIsBalancedByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).quality == .balanced)
        }
    }

    @Test func theChosenQualityIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).quality = .smallest

            #expect(Settings(defaults: defaults).quality == .smallest)
        }
    }

    @Test func anUnknownStoredQualityFallsBackToBalanced() {
        withPrivateDefaults { defaults in
            defaults.set("extreme", forKey: "quality")

            #expect(Settings(defaults: defaults).quality == .balanced)
        }
    }

    @Test func pasteTargetFormatsAreOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).pasteTargetFormats)
        }
    }

    @Test func turningPasteTargetFormatsOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).pasteTargetFormats = false

            #expect(!Settings(defaults: defaults).pasteTargetFormats)
        }
    }

    @Test func pausingAutomaticModeIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).automaticMode = false

            #expect(!Settings(defaults: defaults).automaticMode)
        }
    }

    @Test func thereAreNoAppRulesByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).appRules == [])
        }
    }

    @Test func appRulesAreRemembered() {
        withPrivateDefaults { defaults in
            let rules = [
                AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless)),
                AppRule(bundleID: "com.example.Passwords", name: "Passwords", action: .skip),
                AppRule(bundleID: "com.example.Chat", name: "Chat", action: .optimize),
            ]
            Settings(defaults: defaults).appRules = rules

            #expect(Settings(defaults: defaults).appRules == rules)
        }
    }

    @Test func rulesOfBothKindsAreRememberedInOrderOfKind() {
        withPrivateDefaults { defaults in
            let rules = [
                AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless)),
                AppRule(bundleID: "com.example.Design", name: "Design", kind: .pastedInto, action: .preset(.smallest)),
            ]
            Settings(defaults: defaults).appRules = rules

            #expect(Settings(defaults: defaults).appRules == rules)
        }
    }

    /// A build from before #21 reads only "appRules", and would take a paste rule there for a
    /// copy rule: paste rules are stored under a key of their own.
    @Test func aBuildFromBeforePasteRulesNeverSeesAPasteRule() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).appRules = [
                AppRule(bundleID: "com.example.Chat", name: "Chat", action: .skip),
                AppRule(bundleID: "com.example.Design", name: "Design", kind: .pastedInto, action: .preset(.smallest)),
            ]

            let text = defaults.data(forKey: "appRules").map { String(decoding: $0, as: UTF8.self) } ?? ""
            #expect(text.contains("com.example.Chat"))
            #expect(!text.contains("com.example.Design"))
        }
    }

    /// A "Pasted into" rule holds only a preset (#21): a stored one with Optimize or Skip is
    /// dropped, and the other rules stay.
    @Test func aStoredPasteRuleWithOptimizeOrSkipIsDropped() {
        withPrivateDefaults { defaults in
            let kept = AppRule(bundleID: "com.example.Chat", name: "Chat", kind: .pastedInto, action: .preset(.smallest))
            let stored = [
                AppRule(bundleID: "com.example.Design", name: "Design", kind: .pastedInto, action: .skip),
                AppRule(bundleID: "com.example.Mail", name: "Mail", kind: .pastedInto, action: .optimize),
                kept,
            ]
            defaults.set(try? JSONEncoder().encode(stored), forKey: "pasteRules")

            #expect(Settings(defaults: defaults).appRules == [kept])
        }
    }

    /// "Halve Retina screenshots" (#120) is remembered with its paste rule; a paste rule stored
    /// before it does not halve.
    @Test func aPasteRulesHalvingIsRememberedAndOffWhenStoredWithoutIt() {
        withPrivateDefaults { defaults in
            let halving = AppRule(
                bundleID: "com.example.Chat", name: "Chat", kind: .pastedInto, action: .preset(.smallest),
                halvesRetinaScreenshots: true
            )
            Settings(defaults: defaults).appRules = [halving]
            #expect(Settings(defaults: defaults).appRules == [halving])

            let old = #"[{"bundleID":"com.example.Mail","name":"Mail","kind":"pastedInto","action":{"preset":{"_0":"smallest"}}}]"#
            defaults.set(Data(old.utf8), forKey: "pasteRules")
            #expect(Settings(defaults: defaults).appRules.map(\.halvesRetinaScreenshots) == [false])
        }
    }

    @Test func unreadableAppRulesFallBackToNone() {
        withPrivateDefaults { defaults in
            defaults.set(Data("not json".utf8), forKey: "appRules")

            #expect(Settings(defaults: defaults).appRules == [])
        }
    }

    @Test func theResultCapsuleIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).showResultCapsule)
        }
    }

    @Test func turningTheResultCapsuleOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).showResultCapsule = false

            #expect(!Settings(defaults: defaults).showResultCapsule)
        }
    }

    @Test func shrinkingCopiedFilesIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).shrinkCopiedFiles)
        }
    }

    @Test func turningShrinkingCopiedFilesOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).shrinkCopiedFiles = false

            #expect(!Settings(defaults: defaults).shrinkCopiedFiles)
        }
    }

    @Test func shrinkWithScrunchServiceIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).shrinkWithScrunchService)
        }
    }

    @Test func turningShrinkWithScrunchServiceOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).shrinkWithScrunchService = false

            #expect(!Settings(defaults: defaults).shrinkWithScrunchService)
        }
    }

    @Test func keepingFileDatesAndTagsIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).keepFileDatesAndTags)
        }
    }

    @Test func turningKeepingFileDatesAndTagsOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).keepFileDatesAndTags = false

            #expect(!Settings(defaults: defaults).keepFileDatesAndTags)
        }
    }

    @Test func skippingFilesScrunchAlreadyShrankIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).skipShrunkFiles)
        }
    }

    @Test func turningSkippingFilesScrunchAlreadyShrankOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).skipShrunkFiles = false

            #expect(!Settings(defaults: defaults).skipShrunkFiles)
        }
    }

    @Test func shakingToShowTheDropZoneIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).shakeToShowDropZone)
        }
    }

    @Test func turningShakeToShowTheDropZoneOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).shakeToShowDropZone = false

            #expect(!Settings(defaults: defaults).shakeToShowDropZone)
        }
    }

    @Test func shrinkingFilesDroppedOnTheIconIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).shrinkFilesDroppedOnIcon)
        }
    }

    @Test func turningShrinkingFilesDroppedOnTheIconOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).shrinkFilesDroppedOnIcon = false

            #expect(!Settings(defaults: defaults).shrinkFilesDroppedOnIcon)
        }
    }

    @Test func optionShowingTheDropZoneIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).optionShowsDropZone)
        }
    }

    @Test func turningOptionShowingTheDropZoneOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).optionShowsDropZone = false

            #expect(!Settings(defaults: defaults).optionShowsDropZone)
        }
    }

    @Test func shrinkingHDRImagesIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).shrinkHDRImages)
        }
    }

    @Test func turningShrinkingHDRImagesOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).shrinkHDRImages = false

            #expect(!Settings(defaults: defaults).shrinkHDRImages)
        }
    }

    @Test func pureRustPNGCompressionIsOffByDefault() {
        withPrivateDefaults { defaults in
            #expect(!Settings(defaults: defaults).pureRustPNGCompression)
        }
    }

    @Test func turningPureRustPNGCompressionOnIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).pureRustPNGCompression = true

            #expect(Settings(defaults: defaults).pureRustPNGCompression)
        }
    }

    @Test func ownPNGQuantizerIsOffByDefault() {
        withPrivateDefaults { defaults in
            #expect(!Settings(defaults: defaults).ownPNGQuantizer)
        }
    }

    @Test func turningOwnPNGQuantizerOnIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).ownPNGQuantizer = true

            #expect(Settings(defaults: defaults).ownPNGQuantizer)
        }
    }

    @Test func thePureRustWebPEncoderIsOffByDefault() {
        withPrivateDefaults { defaults in
            #expect(!Settings(defaults: defaults).pureRustWebP)
        }
    }

    @Test func turningThePureRustWebPEncoderOnIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).pureRustWebP = true

            #expect(Settings(defaults: defaults).pureRustWebP)
        }
    }

    @Test func thePureRustJPEGEncoderIsOffByDefault() {
        withPrivateDefaults { defaults in
            #expect(!Settings(defaults: defaults).pureRustJPEG)
        }
    }

    @Test func turningThePureRustJPEGEncoderOnIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).pureRustJPEG = true

            #expect(Settings(defaults: defaults).pureRustJPEG)
        }
    }

    @Test func theHotkeyIsControlShiftCByDefault() {
        withPrivateDefaults { defaults in
            // ⌃⇧C as Carbon stores it: key code 8 is C; 0x1000 is ⌃ and 0x200 is ⇧.
            #expect(Settings(defaults: defaults).hotkey == Shortcut(keyCode: 8, modifiers: 0x1200))
        }
    }

    @Test func theChosenHotkeyIsRemembered() {
        withPrivateDefaults { defaults in
            let shortcut = Shortcut(keyCode: 40, modifiers: 0x0900)  // ⌥⌘K: 0x800 is ⌥, 0x100 is ⌘
            Settings(defaults: defaults).hotkey = shortcut

            #expect(Settings(defaults: defaults).hotkey == shortcut)
        }
    }

    @Test func anUnreadableStoredHotkeyFallsBackToTheDefault() {
        withPrivateDefaults { defaults in
            defaults.set(Data("not json".utf8), forKey: "hotkey")

            #expect(Settings(defaults: defaults).hotkey == .optimizeClipboard)
        }
    }

    @Test func theMenuBarIconIsShownByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).showInMenuBar)
        }
    }

    @Test func hidingTheMenuBarIconIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).showInMenuBar = false

            #expect(!Settings(defaults: defaults).showInMenuBar)
        }
    }

    @Test func theDockIconIsHiddenByDefault() {
        withPrivateDefaults { defaults in
            #expect(!Settings(defaults: defaults).showInDock)
        }
    }

    @Test func showingTheDockIconIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).showInDock = true

            #expect(Settings(defaults: defaults).showInDock)
        }
    }

    @Test func historyIsKeptForSevenDaysUpTo500MBByDefault() {
        withPrivateDefaults { defaults in
            let settings = Settings(defaults: defaults)

            #expect(settings.historyRetention == .sevenDays)
            #expect(settings.historyMaximumSize == .megabytes500)
            #expect(settings.historyMaximumSize.bytes == 500_000_000)
        }
    }

    @Test func theChosenHistoryLimitsAreRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).historyRetention = .off
            Settings(defaults: defaults).historyMaximumSize = .gigabytes5

            #expect(Settings(defaults: defaults).historyRetention == .off)
            #expect(Settings(defaults: defaults).historyMaximumSize == .gigabytes5)
        }
    }

    @Test func unknownStoredHistoryLimitsFallBackToTheDefaults() {
        withPrivateDefaults { defaults in
            defaults.set("forever and ever", forKey: "historyRetention")
            defaults.set(42, forKey: "historyMaximumSize")

            #expect(Settings(defaults: defaults).historyRetention == .sevenDays)
            #expect(Settings(defaults: defaults).historyMaximumSize == .megabytes500)
        }
    }

    @Test func theMaximumSizeIsOffByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).maximumSize == nil)
        }
    }

    @Test func theChosenMaximumSizeIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).maximumSize = .pixels2560

            #expect(Settings(defaults: defaults).maximumSize == .pixels2560)
            #expect(Settings(defaults: defaults).maximumSize?.longestSide == 2560)

            Settings(defaults: defaults).maximumSize = nil

            #expect(Settings(defaults: defaults).maximumSize == nil)
        }
    }

    /// The choices Settings offers besides Off (#119).
    @Test func theMaximumSizesAre1280To3840Pixels() {
        #expect(MaximumSize.allCases.map(\.longestSide) == [1280, 1920, 2560, 3840])
        #expect(MaximumSize.pixels1920.title == "1920 px")
    }

    @Test func anUnknownStoredMaximumSizeFallsBackToOff() {
        withPrivateDefaults { defaults in
            defaults.set(1000, forKey: "maximumSize")

            #expect(Settings(defaults: defaults).maximumSize == nil)
        }
    }

    @Test func shrunkFilesAreSavedInPlaceByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).destination == .inPlace)
        }
    }

    @Test func theChosenOutputFolderIsRemembered() {
        withPrivateDefaults { defaults in
            let bookmark = Data([1, 2, 3])
            Settings(defaults: defaults).destination = .folder(bookmark: bookmark)

            #expect(Settings(defaults: defaults).destination == .folder(bookmark: bookmark))

            Settings(defaults: defaults).destination = .inPlace

            #expect(Settings(defaults: defaults).destination == .inPlace)
        }
    }

    /// ⌘ while dropping (#209) needs the output folder while files are saved in place: the last
    /// chosen folder stays after Save shrunk files goes back to in place.
    @Test func theOutputFolderStaysAfterSwitchingToInPlace() {
        withPrivateDefaults { defaults in
            let bookmark = Data([1, 2, 3])
            #expect(Settings(defaults: defaults).outputFolder == nil)

            Settings(defaults: defaults).destination = .folder(bookmark: bookmark)
            Settings(defaults: defaults).destination = .inPlace

            #expect(Settings(defaults: defaults).destination == .inPlace)
            #expect(Settings(defaults: defaults).outputFolder == bookmark)
        }
    }

    @Test func aFolderChosenWhileInPlaceKeepsFilesInPlace() {
        withPrivateDefaults { defaults in
            let bookmark = Data([4, 5])
            Settings(defaults: defaults).outputFolder = bookmark

            #expect(Settings(defaults: defaults).destination == .inPlace)
            #expect(Settings(defaults: defaults).outputFolder == bookmark)
        }
    }

    /// A folder saved before #209, as Save shrunk files' bookmark alone, is both the setting and
    /// the remembered folder, and stays remembered after switching to in place.
    @Test func aFolderSavedBefore209IsTheOutputFolder() {
        withPrivateDefaults { defaults in
            let bookmark = Data([7, 8, 9])
            defaults.set(bookmark, forKey: "destination")

            #expect(Settings(defaults: defaults).destination == .folder(bookmark: bookmark))
            #expect(Settings(defaults: defaults).outputFolder == bookmark)

            Settings(defaults: defaults).destination = .inPlace

            #expect(Settings(defaults: defaults).outputFolder == bookmark)
        }
    }

    @Test func noFolderIsWatchedByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).watchedFolders.isEmpty)
        }
    }

    @Test func theWatchedFoldersAreRememberedInOrder() {
        withPrivateDefaults { defaults in
            let first = Data([1, 2, 3])
            let second = Data([4, 5])
            Settings(defaults: defaults).watchedFolders = [WatchedFolder(bookmark: first), WatchedFolder(bookmark: second)]

            #expect(Settings(defaults: defaults).watchedFolders.map(\.bookmark) == [first, second])

            Settings(defaults: defaults).watchedFolders = []

            #expect(Settings(defaults: defaults).watchedFolders.isEmpty)
        }
    }

    /// A folder watched before #144 was stored as its bookmark alone: it follows Settings, both
    /// choices Default.
    @Test func aWatchedFolderStoredBeforeItHadChoicesFollowsSettings() {
        withPrivateDefaults { defaults in
            defaults.set([Data([1, 2, 3]), Data([4, 5])], forKey: "watchedFolders")

            #expect(Settings(defaults: defaults).watchedFolders == [
                WatchedFolder(bookmark: Data([1, 2, 3]), preset: nil, format: nil),
                WatchedFolder(bookmark: Data([4, 5]), preset: nil, format: nil),
            ])
        }
    }

    /// Each watched folder's preset and output format (#144) are kept with its bookmark, and
    /// read back after a relaunch.
    @Test func aWatchedFoldersPresetAndFormatAreRemembered() {
        withPrivateDefaults { defaults in
            let folders = [
                WatchedFolder(bookmark: Data([1]), preset: .smallest, format: .webp),
                WatchedFolder(bookmark: Data([2])),
                WatchedFolder(bookmark: Data([3]), preset: .lossless, format: nil),
                WatchedFolder(bookmark: Data([4]), preset: nil, format: .sameAsOriginal),
            ]
            Settings(defaults: defaults).watchedFolders = folders

            #expect(Settings(defaults: defaults).watchedFolders == folders)
        }
    }

    /// The choices belong to the folder's entry: removed and added again, a folder is at Default.
    @Test func aWatchedFolderRemovedAndAddedAgainIsAtDefault() {
        withPrivateDefaults { defaults in
            let bookmark = Data([7, 8])
            Settings(defaults: defaults).watchedFolders = [WatchedFolder(bookmark: bookmark, preset: .smallest, format: .avif)]

            Settings(defaults: defaults).watchedFolders = []
            Settings(defaults: defaults).watchedFolders = [WatchedFolder(bookmark: bookmark)]

            #expect(Settings(defaults: defaults).watchedFolders == [WatchedFolder(bookmark: bookmark, preset: nil, format: nil)])
        }
    }

    // MARK: Output format of shrunk files (#159)

    @Test func everyPresetKeepsTheFormatOfShrunkFilesByDefault() {
        withPrivateDefaults { defaults in
            for preset in QualityPreset.allCases {
                #expect(Settings(defaults: defaults).outputFormat(for: preset) == .sameAsOriginal)
            }
        }
    }

    @Test func eachPresetRemembersItsOwnOutputFormat() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).setOutputFormat(.webp, for: .balanced)
            Settings(defaults: defaults).setOutputFormat(.avif, for: .smallest)

            #expect(Settings(defaults: defaults).outputFormat(for: .lossless) == .sameAsOriginal)
            #expect(Settings(defaults: defaults).outputFormat(for: .balanced) == .webp)
            #expect(Settings(defaults: defaults).outputFormat(for: .smallest) == .avif)

            Settings(defaults: defaults).setOutputFormat(.sameAsOriginal, for: .balanced)

            #expect(Settings(defaults: defaults).outputFormat(for: .balanced) == .sameAsOriginal)
        }
    }

    @Test func anUnknownStoredOutputFormatFallsBackToSameAsOriginal() {
        withPrivateDefaults { defaults in
            defaults.set("jpeg-xl", forKey: "outputFormat.balanced")

            #expect(Settings(defaults: defaults).outputFormat(for: .balanced) == .sameAsOriginal)
        }
    }

    /// "Same as original" keeps each file's format; any other choice is the format of every file.
    @Test func theOutputFormatGivesTheTypeOfEachShrunkFile() {
        #expect(OutputFormat.sameAsOriginal.type(for: .png) == .png)
        #expect(OutputFormat.sameAsOriginal.type(for: .jpeg) == .jpeg)
        #expect(OutputFormat.webp.type(for: .png) == .webp)
        #expect(OutputFormat.avif.type(for: .jpeg) == .avif)
        #expect(OutputFormat.jpeg.type(for: .png) == .jpeg)
        #expect(OutputFormat.png.type(for: .jpeg) == .png)
    }
}
