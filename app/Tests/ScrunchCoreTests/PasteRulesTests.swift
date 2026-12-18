import Foundation
import ScrunchCore
import Testing

/// "Pasted into" app rules (#21), through the optimizer and Settings, as the app runs them.
@Suite struct PasteRulesTests {
    static let design = "com.example.Design"
    static let chat = "com.example.Chat"
    /// A "Copied from" Lossless rule for Design, and a "Pasted into" Smallest rule for Chat.
    static let rules = [
        AppRule(bundleID: design, name: "Design", action: .preset(.lossless)),
        AppRule(bundleID: chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest)),
    ]

    private func withPrivateDefaults(_ body: (UserDefaults, String) async throws -> Void) async rethrows {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults, name)
    }

    private func withHistory(_ body: (HistoryStore, URL) async throws -> Void) async rethrows {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let limits = HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000)
        try await body(HistoryStore(directory: directory, limits: limits), directory)
    }

    private static func released() -> HeldConversions {
        let engine = HeldConversions(
            fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false)
        )
        engine.release()
        return engine
    }

    @Test func aCopyRulesPresetAppliesToTheCopyAndAPasteRuleWinsAtPaste() async throws {
        let frontmost = Frontmost()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let context = PasteContext(rules: ClipboardRules(apps: Self.rules)) { frontmost() }

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: Self.released(), pasteContext: context, clock: TestClock(),
            metadata: MetadataPolicy()
        ).runAutomatic(sourceApp: Self.design, rules: ClipboardRules(apps: Self.rules), quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        await promise.prepared()

        frontmost.set("com.example.Other")
        #expect(promise.data(for: .jpeg) == FakeConverter.image(.jpeg, .lossless))
        frontmost.set(Self.chat)
        #expect(promise.data(for: .jpeg) == FakeConverter.image(.jpeg, .smallest))
    }

    // MARK: Halve Retina screenshots (#120)

    @Test func aPasteRuleDoesNotHalveUnlessTurnedOn() {
        #expect(!AppRule(bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest)).halvesRetinaScreenshots)
    }

    @Test func aRuleWithNoHalvingKeyDecodesAsNotHalving() throws {
        let json = #"{"bundleID":"com.example.Chat","name":"Chat","kind":"pastedInto","action":{"preset":{"_0":"smallest"}}}"#

        let rule = try JSONDecoder().decode(AppRule.self, from: Data(json.utf8))

        #expect(!rule.halvesRetinaScreenshots)
    }

    @Test func aHalvingPasteRuleKeepsItThroughJSON() throws {
        let rule = AppRule(
            bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest), halvesRetinaScreenshots: true
        )

        #expect(try JSONDecoder().decode(AppRule.self, from: JSONEncoder().encode(rule)) == rule)
    }

    /// Halving is a paste rule's: a "Copied from" rule never halves, whatever it is given or reads.
    @Test func aCopyRuleNeverHalves() throws {
        let made = AppRule(bundleID: Self.design, name: "Design", action: .skip, halvesRetinaScreenshots: true)
        let json = #"{"bundleID":"com.example.Design","name":"Design","action":{"skip":{}},"halvesRetinaScreenshots":true}"#
        let read = try JSONDecoder().decode(AppRule.self, from: Data(json.utf8))
        let encoded = String(decoding: try JSONEncoder().encode(made), as: UTF8.self)

        #expect(!made.halvesRetinaScreenshots)
        #expect(!read.halvesRetinaScreenshots)
        #expect(!encoded.contains("halvesRetinaScreenshots"))
    }

    /// Turning halving on in a "Copied from" rule leaves it off; in a "Pasted into" rule it holds.
    @Test func settingHalvingOnACopyRuleLeavesItOff() {
        var copy = AppRule(bundleID: Self.design, name: "Design", action: .skip)
        var paste = AppRule(bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest))

        copy.halvesRetinaScreenshots = true
        paste.halvesRetinaScreenshots = true

        #expect(!copy.halvesRetinaScreenshots)
        #expect(paste.halvesRetinaScreenshots)
    }

    /// A copy over Maximum size (#119) goes on the clipboard capped; a halving paste rule halves
    /// the copy as it was, not the capped image, and the cap still holds.
    @Test func aCappedCopyIsHalvedFromTheCopyAndStaysCapped() async throws {
        let rules = ClipboardRules(apps: [
            AppRule(bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest), halvesRetinaScreenshots: true),
        ])
        let pasteboard = FakePasteboard(png: try RetinaFixture.png(width: 2600, height: 10, density: (5669, 5669)))
        // A wait long enough for any machine: the result, not the wait, is tested.
        let context = PasteContext(waitBudget: .seconds(60), rules: rules, maximumSize: .pixels1280) { Self.chat }

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), pasteContext: context, clock: TestClock(),
            metadata: MetadataPolicy(), encoders: EncoderSwitches(), maximumSize: .pixels1280
        ).runAutomatic(sourceApp: nil, rules: rules, quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        let png = try #require(promise.data(for: .png))

        #expect(RetinaFixture.size(of: png).map { [$0.0, $0.1] } == [1280, 5])
    }

    @Test func thePasteRuleForAnAppIsFoundByItsTarget() {
        let rules = ClipboardRules(apps: Self.rules)

        #expect(rules.pasteRule(for: Self.chat)?.name == "Chat")
        #expect(rules.pasteRule(for: Self.design) == nil)
        #expect(rules.pasteRule(for: nil) == nil)
    }

    @Test func theAppsPasteContextCarriesThePasteRules() async {
        await withPrivateDefaults { defaults, _ in
            let settings = Settings(defaults: defaults)
            settings.appRules = Self.rules

            let context = PasteContext(settings: settings) { Self.chat }

            #expect(context?.rules.pastePreset(for: Self.chat) == .smallest)
        }
    }

    /// With "Give each app the best format it accepts" off, nothing is promised, so a paste rule
    /// has nothing to act on: the clipboard gets the same bytes as with no rule.
    @Test func withPasteTargetFormatsOffAPasteRuleChangesNothing() async throws {
        try await withPrivateDefaults { defaults, _ in
            let settings = Settings(defaults: defaults)
            settings.pasteTargetFormats = false
            func run() async -> (Data?, PromisedFormats?) {
                let pasteboard = FakePasteboard(png: Fixture.compressible)
                _ = await ClipboardOptimizer(
                    pasteboard: pasteboard, engine: LocalEngine(), pasteContext: PasteContext(settings: settings) { Self.chat },
                    clock: TestClock(), metadata: MetadataPolicy()
                ).runAutomatic(sourceApp: nil, rules: ClipboardRules(apps: settings.appRules), quality: .balanced)
                return (await pasteboard.png, await pasteboard.promise)
            }

            let withoutRule = await run()
            settings.appRules = Self.rules
            let withRule = await run()

            #expect(PasteContext(settings: settings) { Self.chat } == nil)
            #expect(withRule.1 == nil)
            #expect(withRule.0 == withoutRule.0)
        }
    }

    /// The paste target is used in memory only: after a ruled paste, History and the settings
    /// hold nothing they did not hold before it.
    @Test func aRuledPasteLeavesNoTraceOfItsTargetInHistoryOrTheSettings() async throws {
        let target = "com.example.PasteTarget"
        try await withPrivateDefaults { defaults, name in
            try await withHistory { history, directory in
                let settings = Settings(defaults: defaults)
                settings.appRules = [AppRule(bundleID: target, name: "Target", kind: .pastedInto, action: .preset(.smallest))]
                let pasteboard = FakePasteboard(png: Fixture.compressible)
                let optimizer = ClipboardOptimizer(
                    pasteboard: pasteboard, engine: Self.released(), pasteContext: PasteContext(settings: settings) { target },
                    clock: TestClock(), metadata: MetadataPolicy(), history: history
                )
                _ = await optimizer.runAutomatic(sourceApp: nil, rules: ClipboardRules(apps: settings.appRules), quality: .balanced)
                let promise = try #require(await pasteboard.promise)
                let domainBefore = defaults.persistentDomain(forName: name) as NSDictionary?
                let fileBefore = SettingsFile(settings, folderPath: { _ in nil }).fileData()

                #expect(promise.data(for: .jpeg) == FakeConverter.image(.jpeg, .smallest))
                await history.finishWrites()

                #expect(defaults.persistentDomain(forName: name) as NSDictionary? == domainBefore)
                #expect(SettingsFile(settings, folderPath: { _ in nil }).fileData() == fileBefore)
                let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
                    .compactMap { $0 as? URL } ?? []
                #expect(!files.isEmpty)
                for file in files {
                    #expect(!file.path.contains(target))
                    let bytes = (try? Data(contentsOf: file)) ?? Data()
                    #expect(bytes.range(of: Data(target.utf8)) == nil)
                }
            }
        }
    }
}
