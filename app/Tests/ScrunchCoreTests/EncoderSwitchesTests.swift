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
