import Foundation
import ScrunchCore
import Testing

/// The encoder test switches (#211): what the engine gets for each, in a Debug and a Release build.
@Suite struct EncoderSwitchesTests {
    private func withAllSwitchesOn(_ body: (Settings) -> Void) {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        settings.pureRustJPEG = true
        settings.pureRustPNGCompression = true
        settings.ownPNGQuantizer = true
        settings.pureRustWebP = true
        body(settings)
    }

    @Test func aReleaseBuildGivesTheEngineTheDefaultForEveryHiddenSwitchTurnedOn() {
        withAllSwitchesOn { settings in
            let switches = settings.encoderSwitches(in: .release)

            #expect(!switches.pureRustJPEG)
            #expect(!switches.pureRustPNG)
            #expect(!switches.pureRustWebP)
        }
    }

    @Test func aReleaseBuildGivesTheEngineTheStoredOwnPNGQuantizer() {
        withAllSwitchesOn { settings in
            #expect(settings.encoderSwitches(in: .release).ownPNGQuantizer)
        }
    }

    @Test func aDebugBuildGivesTheEngineEveryStoredSwitch() {
        withAllSwitchesOn { settings in
            #expect(settings.encoderSwitches(in: .debug) == EncoderSwitches(
                pureRustJPEG: true, pureRustPNG: true, ownPNGQuantizer: true, pureRustWebP: true
            ))
        }
    }

    @Test func onlyADebugBuildShowsTheHiddenSwitches() {
        #expect(BuildConfiguration.debug.showsEncoderTestSwitches)
        #expect(!BuildConfiguration.release.showsEncoderTestSwitches)
    }
}

/// The encoder switches travel to the decoder helper as one bitmask (#198): every field must
/// come back as it went.
@Suite struct EncoderSwitchesBitmaskTests {
    static let allOff = EncoderSwitches(
        shrinkHDR: false, pureRustJPEG: false, pureRustPNG: false, ownPNGQuantizer: false, pureRustWebP: false
    )
    static let allOn = EncoderSwitches(
        shrinkHDR: true, pureRustJPEG: true, pureRustPNG: true, ownPNGQuantizer: true, pureRustWebP: true
    )

    /// All off, all on, and each field on alone.
    static let cases: [EncoderSwitches] = {
        let fields: [WritableKeyPath<EncoderSwitches, Bool>] = [
            \.shrinkHDR, \.pureRustJPEG, \.pureRustPNG, \.ownPNGQuantizer, \.pureRustWebP,
        ]
        return [allOff, allOn] + fields.map { field in
            var switches = allOff
            switches[keyPath: field] = true
            return switches
        }
    }()

    @Test(arguments: cases)
    func everyFieldSurvivesTheBitmask(_ switches: EncoderSwitches) {
        #expect(EncoderSwitches(bitmask: switches.bitmask) == switches)
    }

    @Test func eachFieldHasItsOwnBit() {
        #expect(Set(Self.cases.map(\.bitmask)).count == Self.cases.count)
    }
}
