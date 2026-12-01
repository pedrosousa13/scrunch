import ScrunchDecoderProtocol
import Testing

/// The decoder helper's XPC service name follows the app's bundle ID, so a Debug build talks to
/// its own helper and never to the installed Release app's (#7).
@Suite struct DecoderServiceNameTests {
    @Test func releaseAppUsesTheReleaseHelper() {
        #expect(DecoderHelper.serviceName(appBundleID: "me.pedrosousa.scrunch") == "me.pedrosousa.scrunch.decoder")
    }

    @Test func debugAppUsesTheDebugHelper() {
        #expect(
            DecoderHelper.serviceName(appBundleID: "me.pedrosousa.scrunch.debug") == "me.pedrosousa.scrunch.debug.decoder"
        )
    }
}
