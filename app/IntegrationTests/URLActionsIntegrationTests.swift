import AppKit
import Foundation
import ScrunchCore
import Testing

/// Runs inside Scrunch.app: the app declares its URL scheme, `scrunch`, or `scrunch-debug` in the
/// Debug build (#7), and the open-URL event macOS sends for `scrunch://pause` and
/// `scrunch://resume` pauses and resumes automatic mode (#147).
@MainActor @Suite(.serialized) struct URLActionsIntegrationTests {
    private func scheme() throws -> String {
        let types = try #require(Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]])
        return try #require(types.first?["CFBundleURLSchemes"] as? [String]).joined()
    }

    /// Hands `url` to the app as macOS does on `open <url>`: a get-URL Apple event, to whichever
    /// handler the app registered for it.
    private func open(_ url: String) {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: getpid()),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(NSAppleEventDescriptor(string: url), forKeyword: keyDirectObject)
        var reply = AEDesc(descriptorType: DescType(typeNull), dataHandle: nil)
        var refCon = 0
        withUnsafeMutablePointer(to: &refCon) { refCon in
            _ = NSAppleEventManager.shared().dispatchRawAppleEvent(event.aeDesc!, withRawReply: &reply, handlerRefCon: refCon)
        }
    }

    @Test func theAppDeclaresItsURLScheme() throws {
        let debug = Bundle.main.bundleIdentifier?.hasSuffix(".debug") == true
        #expect(try scheme() == (debug ? "scrunch-debug" : "scrunch"))
    }

    @Test func pauseAndResumeURLsChangeAutomaticMode() throws {
        let scheme = try scheme()
        let settings = ScrunchCore.Settings()
        let before = settings.automaticMode
        defer { open("\(scheme)://\(before ? "resume" : "pause")") }

        open("\(scheme)://pause")
        #expect(!settings.automaticMode)

        open("\(scheme)://pause?path=/tmp")
        open("\(scheme)://resume/tmp")
        #expect(!settings.automaticMode, "a URL with a path changed automatic mode")

        open("\(scheme)://resume")
        #expect(settings.automaticMode)
    }
}
