import Foundation
import ScrunchServiceProtocol
import Testing

/// Runs inside Scrunch.app: the scrunch command and its broker are in the bundle where the cask,
/// Settings and the launch agent look for them, and every part names the same application group
/// and Mach services (#141).
@Suite struct LocalInterfaceIntegrationTests {
    private let contents = Bundle.main.bundleURL.appending(path: "Contents")

    @Test func theCommandAndTheBrokerAreInHelpers() {
        for name in ["scrunch", "ScrunchBroker"] {
            let path = contents.appending(path: "Helpers/\(name)").path(percentEncoded: false)
            #expect(FileManager.default.isExecutableFile(atPath: path), "\(name) is missing")
        }
    }

    @Test func theLaunchAgentPublishesTheMachServicesTheAppAndTheCommandUse() throws {
        let group = try #require(LocalInterface.appGroup(), "the app's Info.plist names no application group")
        let agent = contents.appending(path: "Library/LaunchAgents/ScrunchBroker.plist")
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: agent), format: nil) as? [String: Any]
        )

        #expect(plist["BundleProgram"] as? String == "Contents/Helpers/ScrunchBroker")
        #expect(plist["AssociatedBundleIdentifiers"] as? [String] == [Bundle.main.bundleIdentifier ?? ""])
        let services = try #require(plist["MachServices"] as? [String: Bool])
        #expect(services == [
            LocalInterface.callerServiceName(appGroup: group): true, LocalInterface.appServiceName(appGroup: group): true,
        ])
        #expect(group.hasSuffix(".\(Bundle.main.bundleIdentifier ?? "")"))
    }
}
