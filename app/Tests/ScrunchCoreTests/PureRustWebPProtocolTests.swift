import Foundation
import ScrunchCore
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The "Pure-Rust WebP encoder" flag (#185) on its way from the app to the engine's conversion,
/// with the engine's conversion stood in for.
@Suite struct PureRustWebPProtocolTests {
    /// The flag reaches the engine's options as the app sent it, on or off.
    @Test(arguments: [true, false])
    func thePureRustWebPFlagReachesTheEngine(pureRustWebP: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, _, options in
            seen.withLock { $0.append(options.pureRustWebp) }
            return input
        })

        _ = try await InProcessHelper(service).engine().convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: false, pureRustWebP: pureRustWebP, pureRustJPEG: false
        )

        #expect(seen.withLock { $0 } == [pureRustWebP])
    }
}
