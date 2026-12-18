import Carbon.HIToolbox
import Foundation
import ScrunchCore
import Testing

/// Export Settings… and Import Settings… (#148): one file with every user-visible setting.
@Suite struct SettingsFileTests {
    private func withPrivateDefaults(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults, name)
    }

    /// The bookmarks of the Mac that exports, and the folders they point to.
    private static let exportPaths: [Data: String] = [
        Data("out-bookmark".utf8): "/Users/someone/Shrunk",
        Data("watch-a".utf8): "/Users/someone/Desktop",
        Data("watch-b".utf8): "/Users/someone/Downloads",
    ]

    /// The bookmarks the importing Mac makes once the user grants each folder.
    private static let grantedBookmarks: [String: Data] = [
        "/Users/someone/Shrunk": Data("new-out".utf8),
        "/Users/someone/Desktop": Data("new-a".utf8),
        "/Users/someone/Downloads": Data("new-b".utf8),
    ]

    /// Every setting away from its default.
    private func setEverySettingAwayFromItsDefault(_ settings: Settings) {
        settings.automaticMode = false
        settings.quality = .smallest
        settings.pasteTargetFormats = false
        settings.appRules = [
            AppRule(bundleID: "com.example.chat", name: "Chat", action: .skip),
            AppRule(bundleID: "com.example.design", name: "Design", action: .preset(.lossless)),
            AppRule(
                bundleID: "com.example.design", name: "Design", kind: .pastedInto, action: .preset(.smallest),
                halvesRetinaScreenshots: true
            ),
        ]
        settings.showResultCapsule = false
        settings.shrinkCopiedFiles = false
        settings.shrinkWithScrunchService = false
        settings.destination = .folder(bookmark: Data("out-bookmark".utf8))
        settings.watchedFolders = [
            WatchedFolder(bookmark: Data("watch-a".utf8), preset: .smallest, format: .webp),
            WatchedFolder(bookmark: Data("watch-b".utf8)),
        ]
        settings.setOutputFormat(.webp, for: .lossless)
        settings.setOutputFormat(.avif, for: .balanced)
        settings.setOutputFormat(.jpeg, for: .smallest)
        settings.shakeToShowDropZone = false
        settings.optionShowsDropZone = false
        settings.shrinkFilesDroppedOnIcon = false
        settings.removeLocation = false
        settings.keepOtherMetadata = true
        settings.shrinkHDRImages = false
        settings.pureRustPNGCompression = true
        settings.ownPNGQuantizer = true
        settings.keepFileDatesAndTags = false
        settings.skipShrunkFiles = false
        settings.pureRustWebP = true
        settings.pureRustJPEG = true
        settings.hotkey = Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))
        settings.showInMenuBar = false
        settings.showInDock = true
        settings.historyRetention = .thirtyDays
        settings.historyMaximumSize = .gigabytes5
        settings.maximumSize = .pixels1920
    }

    private func exportFile(_ settings: Settings) -> Data {
        SettingsFile(settings, folderPath: { Self.exportPaths[$0] }).fileData()
    }

    @discardableResult
    private func importFile(_ file: Data, into settings: Settings) throws -> [SkippedFolder] {
        let imported = try SettingsFile(fileData: file)
        return imported.apply(to: settings, folderExists: { _ in true }, grantAccess: { Self.grantedBookmarks[$0] })
    }

    @Test func exportThenImportIntoEmptyDefaultsGivesTheSameValueForEverySetting() throws {
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, _ in
                let exported = Settings(defaults: source)
                setEverySettingAwayFromItsDefault(exported)

                try importFile(exportFile(exported), into: Settings(defaults: target))

                let imported = Settings(defaults: target)
                #expect(imported.automaticMode == false)
                #expect(imported.quality == .smallest)
                #expect(imported.pasteTargetFormats == false)
                #expect(imported.appRules == exported.appRules)
                #expect(imported.showResultCapsule == false)
                #expect(imported.shrinkCopiedFiles == false)
                #expect(imported.shrinkWithScrunchService == false)
                #expect(imported.destination == .folder(bookmark: Data("new-out".utf8)))
                #expect(imported.watchedFolders == [
                    WatchedFolder(bookmark: Data("new-a".utf8), preset: .smallest, format: .webp),
                    WatchedFolder(bookmark: Data("new-b".utf8)),
                ])
                #expect(imported.outputFormat(for: .lossless) == .webp)
                #expect(imported.outputFormat(for: .balanced) == .avif)
                #expect(imported.outputFormat(for: .smallest) == .jpeg)
                #expect(imported.shakeToShowDropZone == false)
                #expect(imported.optionShowsDropZone == false)
                #expect(imported.shrinkFilesDroppedOnIcon == false)
                #expect(imported.removeLocation == false)
                #expect(imported.keepOtherMetadata == true)
                #expect(imported.shrinkHDRImages == false)
                #expect(imported.pureRustPNGCompression == true)
                #expect(imported.ownPNGQuantizer == true)
                #expect(imported.keepFileDatesAndTags == false)
                #expect(imported.skipShrunkFiles == false)
                #expect(imported.pureRustWebP == true)
                #expect(imported.pureRustJPEG == true)
                #expect(imported.hotkey == Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey)))
                #expect(imported.showInMenuBar == false)
                #expect(imported.showInDock == true)
                #expect(imported.historyRetention == .thirtyDays)
                #expect(imported.historyMaximumSize == .gigabytes5)
                #expect(imported.maximumSize == .pixels1920)
            }
        }
    }

    /// The `UserDefaults` keys `Settings` declares, read from its source: a new setting added
    /// there and not to the file fails `importWritesEveryKeySettingsDeclares`.
    private static func keysSettingsDeclares() throws -> Set<String> {
        let source = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/ScrunchCore/Settings.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let declared = text.matches(of: /Key = "([A-Za-z]+)"/).map { String($0.1) }
        // `outputFormatKey(_:)` makes one key per preset.
        let perPreset = text.contains(#"outputFormat.\(preset.rawValue)"#)
            ? QualityPreset.allCases.map { "outputFormat.\($0.rawValue)" } : []
        return Set(declared + perPreset)
    }

    @Test func importWritesEveryKeySettingsDeclares() throws {
        let declared = try Self.keysSettingsDeclares()
        #expect(declared.count > 20, "the pattern no longer finds the keys in Settings.swift")
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, targetName in
                setEverySettingAwayFromItsDefault(Settings(defaults: source))

                try importFile(exportFile(Settings(defaults: source)), into: Settings(defaults: target))

                let written = Set(target.persistentDomain(forName: targetName)?.keys.map { $0 } ?? [])
                #expect(declared.subtracting(written).isEmpty, "not exported: \(declared.subtracting(written).sorted())")
            }
        }
    }

    /// A file exported before #144 has no choices for its watched folders: each is at Default.
    @Test func aFileWithoutWatchedFolderChoicesImportsEachFolderAtDefault() throws {
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, _ in
                setEverySettingAwayFromItsDefault(Settings(defaults: source))
                var json = try #require(
                    JSONSerialization.jsonObject(with: exportFile(Settings(defaults: source))) as? [String: Any]
                )
                #expect(json.removeValue(forKey: "watchedFolderChoices") != nil)
                let file = try JSONSerialization.data(withJSONObject: json)

                try importFile(file, into: Settings(defaults: target))

                #expect(Settings(defaults: target).watchedFolders == [
                    WatchedFolder(bookmark: Data("new-a".utf8)), WatchedFolder(bookmark: Data("new-b".utf8)),
                ])
            }
        }
    }

    /// A folder at Default for both is not written in the file: with none chosen, the file is as
    /// before #144.
    @Test func watchedFoldersAtDefaultAddNothingToTheFile() throws {
        try withPrivateDefaults { source, _ in
            Settings(defaults: source).watchedFolders = [WatchedFolder(bookmark: Data("watch-a".utf8))]
            let json = try #require(
                JSONSerialization.jsonObject(with: exportFile(Settings(defaults: source))) as? [String: Any]
            )

            #expect(json["watchedFolderChoices"] == nil)
            #expect(json["watchedFolders"] as? [String] == ["/Users/someone/Desktop"])
        }
    }

    @Test func aFileFromANewerVersionIsRefusedAndNothingChanges() throws {
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, targetName in
                setEverySettingAwayFromItsDefault(Settings(defaults: source))
                var json = try #require(
                    JSONSerialization.jsonObject(with: exportFile(Settings(defaults: source))) as? [String: Any]
                )
                json["version"] = SettingsFile.currentVersion + 1
                let newer = try JSONSerialization.data(withJSONObject: json)
                Settings(defaults: target).quality = .lossless
                let before = target.persistentDomain(forName: targetName) as NSDictionary?

                #expect(throws: SettingsFileError.newerVersion) {
                    try importFile(newer, into: Settings(defaults: target))
                }
                #expect(target.persistentDomain(forName: targetName) as NSDictionary? == before)
            }
        }
    }

    @Test(arguments: [
        Data(),
        Data("not json".utf8),
        Data(#"{"version": 1}"#.utf8),
        Data(#"{"version": "1"}"#.utf8),
        Data(#"{"version": 0}"#.utf8),
        Data("[1, 2]".utf8),
    ])
    func aBrokenFileIsRefusedAndNothingChanges(file: Data) throws {
        try withPrivateDefaults { target, targetName in
            Settings(defaults: target).quality = .lossless
            let before = target.persistentDomain(forName: targetName) as NSDictionary?

            #expect(throws: SettingsFileError.unreadable) {
                try importFile(file, into: Settings(defaults: target))
            }
            #expect(target.persistentDomain(forName: targetName) as NSDictionary? == before)
        }
    }

    @Test func aFileWithAnUnknownValueIsRefused() throws {
        try withPrivateDefaults { source, _ in
            let text = try #require(String(data: exportFile(Settings(defaults: source)), encoding: .utf8))
            let broken = text.replacingOccurrences(of: #""quality" : "balanced""#, with: #""quality" : "extreme""#)
            #expect(broken != text)

            #expect(throws: SettingsFileError.unreadable) { try SettingsFile(fileData: Data(broken.utf8)) }
        }
    }

    @Test func foldersAreStoredByPathNeverAsBookmarks() throws {
        try withPrivateDefaults { source, _ in
            setEverySettingAwayFromItsDefault(Settings(defaults: source))

            let text = try #require(String(data: exportFile(Settings(defaults: source)), encoding: .utf8))

            #expect(text.contains("/Users/someone/Shrunk"))
            #expect(text.contains("/Users/someone/Desktop"))
            #expect(text.contains("/Users/someone/Downloads"))
            for bookmark in Self.exportPaths.keys {
                #expect(!text.contains(bookmark.base64EncodedString()))
            }
        }
    }

    @Test func theFolderPlanAsksForFoldersThatExistAndSkipsTheOthers() throws {
        try withPrivateDefaults { source, _ in
            setEverySettingAwayFromItsDefault(Settings(defaults: source))
            let imported = try SettingsFile(fileData: exportFile(Settings(defaults: source)))

            let plan = imported.folderPlan(folderExists: { $0 != "/Users/someone/Desktop" })

            #expect(plan == FolderPlan(toGrant: ["/Users/someone/Shrunk", "/Users/someone/Downloads"],
                                       missing: ["/Users/someone/Desktop"]))
        }
    }

    @Test func importAsksOnlyForFoldersThatExistAndReportsTheSkippedOnes() throws {
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, _ in
                setEverySettingAwayFromItsDefault(Settings(defaults: source))
                let imported = try SettingsFile(fileData: exportFile(Settings(defaults: source)))
                var asked: [String] = []

                let skipped = imported.apply(
                    to: Settings(defaults: target),
                    folderExists: { $0 != "/Users/someone/Desktop" },
                    grantAccess: { path in
                        asked.append(path)
                        // The user cancels the open panel for the output folder.
                        return path == "/Users/someone/Shrunk" ? nil : Self.grantedBookmarks[path]
                    }
                )

                #expect(asked == ["/Users/someone/Shrunk", "/Users/someone/Downloads"])
                #expect(skipped == [
                    SkippedFolder(path: "/Users/someone/Desktop", reason: .notFound),
                    SkippedFolder(path: "/Users/someone/Shrunk", reason: .notGranted),
                ])
                let result = Settings(defaults: target)
                #expect(result.destination == .inPlace)
                #expect(result.watchedFolders == [WatchedFolder(bookmark: Data("new-b".utf8))])
            }
        }
    }

    @Test func aBookmarkInTheFileIsNeverUsed() throws {
        try withPrivateDefaults { source, _ in
            try withPrivateDefaults { target, _ in
                setEverySettingAwayFromItsDefault(Settings(defaults: source))
                var json = try #require(
                    JSONSerialization.jsonObject(with: exportFile(Settings(defaults: source))) as? [String: Any]
                )
                // A file made by hand, with the other Mac's bookmarks under the keys Settings uses.
                let foreign = Data("other-mac-bookmark".utf8)
                json["destination"] = foreign.base64EncodedString()
                json["watchedFolders"] = [foreign.base64EncodedString()]
                json["outputFolder"] = foreign.base64EncodedString()
                let file = try JSONSerialization.data(withJSONObject: json)

                let skipped = try importFile(file, into: Settings(defaults: target))

                let imported = Settings(defaults: target)
                #expect(imported.destination == .inPlace)
                #expect(imported.watchedFolders.isEmpty)
                #expect(!imported.watchedFolders.map(\.bookmark).contains(foreign))
                // Taken as a path, asked for once, and not granted: no folder has that path.
                #expect(skipped == [SkippedFolder(path: foreign.base64EncodedString(), reason: .notGranted)])
            }
        }
    }

    /// The file's keys, as written: every exported setting, and nothing else.
    @Test func theFileHoldsTheSettingsAndNothingElse() throws {
        try withPrivateDefaults { source, _ in
            setEverySettingAwayFromItsDefault(Settings(defaults: source))
            let json = try #require(
                JSONSerialization.jsonObject(with: exportFile(Settings(defaults: source))) as? [String: Any]
            )

            #expect(Set(json.keys) == [
                "version", "automaticMode", "hotkey", "shrinkCopiedFiles", "shrinkFilesDroppedOnIcon",
                "shakeToShowDropZone", "optionShowsDropZone", "shrinkWithScrunchService", "outputFolder",
                "watchedFolders", "showResultCapsule", "showInMenuBar", "showInDock", "quality",
                "outputFormats", "pasteTargetFormats", "appRules", "removeLocation", "keepOtherMetadata",
                "shrinkHDRImages", "pureRustJPEG", "pureRustPNGCompression", "ownPNGQuantizer",
                "pureRustWebP", "keepFileDatesAndTags", "skipShrunkFiles", "historyRetention",
                "historyMaximumSize", "maximumSize", "watchedFolderChoices",
            ])
        }
    }

    /// History and backups are files, never in `UserDefaults`; the totals, onboarding, the
    /// update check and the command line switch (#141) are, and stay on this Mac.
    @MainActor @Test func statisticsOnboardingUpdateChecksAndTheCommandLineAreNotExported() throws {
        try withPrivateDefaults { source, sourceName in
            try withPrivateDefaults { target, targetName in
                Statistics(defaults: source).record(.replaced(before: 2_400_000, after: 380_000))
                Onboarding(defaults: source, launchAtLogin: FakeLaunchAtLogin()).finish(openAtLogin: false)
                UpdateCheckSetting(defaults: source, updater: FakeUpdater()).set(true)
                CommandLineSetting(defaults: source, agent: FakeBrokerAgent()).set(true)
                let stateKeys = Set(source.persistentDomain(forName: sourceName)?.keys.map { $0 } ?? [])
                #expect(stateKeys.count == 6)

                let file = exportFile(Settings(defaults: source))
                try importFile(file, into: Settings(defaults: target))

                let text = try #require(String(data: file, encoding: .utf8))
                let imported = Set(target.persistentDomain(forName: targetName)?.keys.map { $0 } ?? [])
                for key in stateKeys {
                    #expect(!text.contains(key))
                    #expect(!imported.contains(key))
                }
                #expect(Statistics(defaults: target).imagesOptimized == 0)
                #expect(Onboarding(defaults: target, launchAtLogin: FakeLaunchAtLogin()).shouldShow)
                #expect(!UpdateCheckSetting(defaults: target, updater: FakeUpdater()).isOn)
                #expect(!CommandLineSetting(defaults: target, agent: FakeBrokerAgent()).isOn)
            }
        }
    }

    @Test func theConfirmationNamesWhatChanges() throws {
        try withPrivateDefaults { defaults, _ in
            let current = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] })
            var imported = current
            imported.quality = .smallest
            imported.hotkey = Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey))
            imported.outputFolder = "/Users/someone/Shrunk"
            imported.outputFormats[.balanced] = .webp
            imported.appRules = [AppRule(bundleID: "com.example.chat", name: "Chat", action: .skip)]
            imported.keepOtherMetadata = true
            imported.watchedFolderChoices = ["/Users/someone/Desktop": WatchedFolderChoice(preset: .smallest)]

            #expect(imported.changes(from: current) == [
                "Optimize Clipboard hotkey", "Save shrunk files", "Watched folder presets and formats", "Quality preset",
                "Output formats", "App rules", "Keep other metadata",
            ])
        }
    }

    @Test func theConfirmationNamesAChangedPasteRuleOnItsOwn() throws {
        try withPrivateDefaults { defaults, _ in
            Settings(defaults: defaults).appRules = [AppRule(bundleID: "com.example.chat", name: "Chat", action: .skip)]
            let current = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] })
            var imported = current
            imported.appRules.append(
                AppRule(bundleID: "com.example.chat", name: "Chat", kind: .pastedInto, action: .preset(.smallest))
            )

            #expect(imported.changes(from: current) == ["App rules (Pasted into)"])
        }
    }

    /// "Halve Retina screenshots" (#120) is part of a paste rule: turning it on is a change to
    /// the paste rules.
    @Test func theConfirmationNamesAPasteRuleWhoseHalvingChanged() throws {
        try withPrivateDefaults { defaults, _ in
            let rule = AppRule(bundleID: "com.example.chat", name: "Chat", kind: .pastedInto, action: .preset(.smallest))
            Settings(defaults: defaults).appRules = [rule]
            let current = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] })
            var imported = current
            imported.appRules[0].halvesRetinaScreenshots = true

            #expect(imported.changes(from: current) == ["App rules (Pasted into)"])
        }
    }

    @Test func aPasteRuleInAFileFromBeforeHalvingDoesNotHalve() throws {
        try withPrivateDefaults { defaults, _ in
            let file = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] }).fileData()
            var json = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
            json["appRules"] = [
                ["bundleID": "com.example.chat", "name": "Chat", "kind": "pastedInto", "action": ["preset": ["_0": "smallest"]]],
            ]

            let imported = try SettingsFile(fileData: JSONSerialization.data(withJSONObject: json))

            #expect(imported.appRules.map(\.halvesRetinaScreenshots) == [false])
        }
    }

    @Test func aFileFromBeforePasteRulesReadsEveryRuleAsCopiedFrom() throws {
        try withPrivateDefaults { defaults, _ in
            let file = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] }).fileData()
            var json = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
            json["appRules"] = [["bundleID": "com.example.chat", "name": "Chat", "action": ["preset": ["_0": "smallest"]]]]

            let imported = try SettingsFile(fileData: JSONSerialization.data(withJSONObject: json))

            #expect(imported.appRules == [AppRule(bundleID: "com.example.chat", name: "Chat", action: .preset(.smallest))])
        }
    }

    /// A "Pasted into" rule holds only a preset (#21): an imported one with Optimize or Skip is
    /// dropped, and the other rules stay.
    @Test func anImportedPasteRuleWithOptimizeOrSkipIsDropped() throws {
        try withPrivateDefaults { defaults, _ in
            let file = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] }).fileData()
            var json = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
            json["appRules"] = [
                ["bundleID": "com.example.chat", "name": "Chat", "kind": "pastedInto", "action": ["skip": [:]]],
                ["bundleID": "com.example.mail", "name": "Mail", "kind": "pastedInto", "action": ["optimize": [:]]],
                ["bundleID": "com.example.chat", "name": "Chat", "action": ["skip": [:]]],
            ]

            let imported = try SettingsFile(fileData: JSONSerialization.data(withJSONObject: json))

            #expect(imported.appRules == [AppRule(bundleID: "com.example.chat", name: "Chat", action: .skip)])
        }
    }

    @Test func theSameSettingsChangeNothing() throws {
        try withPrivateDefaults { defaults, _ in
            setEverySettingAwayFromItsDefault(Settings(defaults: defaults))
            let current = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] })
            let imported = try SettingsFile(fileData: current.fileData())

            #expect(imported.changes(from: current).isEmpty)
        }
    }

    /// Every setting in the file has a name in the confirmation.
    @Test func everyExportedSettingIsNamedWhenItChanges() throws {
        try withPrivateDefaults { changed, _ in
            try withPrivateDefaults { defaults, _ in
                setEverySettingAwayFromItsDefault(Settings(defaults: changed))
                let current = SettingsFile(Settings(defaults: defaults), folderPath: { Self.exportPaths[$0] })
                let imported = SettingsFile(Settings(defaults: changed), folderPath: { Self.exportPaths[$0] })
                // Less the version; app rules are named once for each kind (#21).
                let settingsInTheFile = Mirror(reflecting: imported).children.count - 1 + 1

                let names = imported.changes(from: current)

                #expect(names.count == settingsInTheFile)
                #expect(Set(names).count == names.count)
            }
        }
    }

    @Test func theConfirmationSaysFoldersAreAskedForWhenTheFileHasFoldersToGrant() {
        let message = SettingsFile.confirmationMessage(
            changes: ["Quality preset", "Watched folders"], folderPlan: FolderPlan(toGrant: ["/Users/someone/Downloads"])
        )

        #expect(message == "They replace these settings: Quality preset, Watched folders. Scrunch asks for each folder again.")
    }

    @Test func theConfirmationSaysNothingAboutFoldersWhenTheFileHasNone() {
        let message = SettingsFile.confirmationMessage(changes: ["Quality preset"], folderPlan: FolderPlan())

        #expect(message == "They replace these settings: Quality preset.")
    }

    /// A folder that is not on this Mac is skipped, not asked for.
    @Test func theConfirmationSaysNothingAboutFoldersWhenNoneIsOnThisMac() {
        let message = SettingsFile.confirmationMessage(
            changes: ["Watched folders"], folderPlan: FolderPlan(missing: ["/Users/someone/Desktop"])
        )

        #expect(message == "They replace these settings: Watched folders.")
    }
}
