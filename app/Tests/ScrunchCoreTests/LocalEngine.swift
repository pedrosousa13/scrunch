import Foundation
import ScrunchCore
import ScrunchEngine

/// Calls the engine in the test process, for tests about what the optimizer does with results.
/// The app never does this: it uses `XPCEngine`.
struct LocalEngine: Engine {
    func optimizePNG(_ png: Data, level: UInt8) async throws(EngineFailure) -> Data? {
        do {
            let result = try optimize(input: png, options: OptimizeOptions(level: level))
            return result.report.changed ? result.bytes : nil
        } catch {
            throw .rejected("\(error)")
        }
    }

    func decode(_ image: Data) async throws(EngineFailure) -> ScrunchCore.DecodedImage {
        fatalError("not used")
    }
}
