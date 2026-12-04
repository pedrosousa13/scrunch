import ScrunchCore
import Testing

/// Scrunch is in beta while its version is below 1.0 (#80). The badge reads this.
@Suite struct BetaTests {
    @Test func aVersionBelowOneIsBeta() {
        #expect(Beta.isBeta(version: "0.1.1"))
    }

    @Test(arguments: ["1.0", "1.0.0", "2.3"])
    func versionOneAndAboveIsNotBeta(version: String) {
        #expect(!Beta.isBeta(version: version))
    }

    @Test(arguments: ["", "beta", "x.1", "-1.0", "0..1"])
    func anUnreadableVersionIsNotBeta(version: String) {
        #expect(!Beta.isBeta(version: version))
    }
}
