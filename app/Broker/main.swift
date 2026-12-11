import Foundation
import ScrunchServiceProtocol

// The broker (#141, ADR-0001 amendment 2026-12-11): a launch agent in Scrunch.app/Contents/Helpers
// that the app registers with SMAppService. launchd starts it on the first message to one of its
// Mach services, which a sandboxed app cannot publish itself. It holds the running app's endpoint
// and hands it to callers. It is sandboxed, and its only other entitlement is the application
// group its Mach services are named under; it never sees a file.

/// Serves the broker on its two Mach services: callers on one, the app on the other.
final class Listeners: NSObject, NSXPCListenerDelegate {
    let broker = ServiceBroker()
    let callers: NSXPCListener
    let apps: NSXPCListener

    init(group: String, appRequirement: String) {
        callers = NSXPCListener(machServiceName: LocalInterface.callerServiceName(appGroup: group))
        apps = NSXPCListener(machServiceName: LocalInterface.appServiceName(appGroup: group))
        // Only Scrunch itself may register: another process of the user's could otherwise pose as
        // the app and get the files callers send.
        apps.setConnectionCodeSigningRequirement(appRequirement)
        super.init()
        for listener in [callers, apps] {
            listener.delegate = self
            listener.resume()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        broker.accept(connection, fromApp: listener === apps)
        return true
    }
}

guard let group = LocalInterface.appGroup(),
    let requirement = Bundle.main.object(forInfoDictionaryKey: LocalInterface.appRequirementKey) as? String
else {
    FileHandle.standardError.write(Data("ScrunchBroker: no application group or app requirement in Info.plist\n".utf8))
    exit(1)
}
let listeners = Listeners(group: group, appRequirement: requirement)
withExtendedLifetime(listeners) { dispatchMain() }
