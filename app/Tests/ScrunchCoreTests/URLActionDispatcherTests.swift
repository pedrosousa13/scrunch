import Foundation
import ScrunchCore
import Testing

/// Opening a `scrunch://` URL (#147) runs the menu's command for its action, with no prompt, and
/// a URL that names no action runs nothing and is logged.
@MainActor @Suite struct URLActionDispatcherTests {
    /// What the app was asked to do, in order.
    @MainActor private final class App {
        var calls: [String] = []
        var ignored: [URL] = []

        func dispatcher() -> URLActionDispatcher {
            URLActionDispatcher(
                scheme: "scrunch",
                shrinkClipboard: { self.calls.append("shrink clipboard") },
                setAutomaticMode: { self.calls.append($0 ? "resume" : "pause") },
                showSettings: { self.calls.append("settings") },
                ignored: { self.ignored.append($0) }
            )
        }
    }

    @Test func eachActionRunsItsCommand() {
        let app = App()
        let dispatcher = app.dispatcher()

        for url in ["scrunch://shrink-clipboard", "scrunch://pause", "scrunch://resume", "scrunch://settings"] {
            dispatcher.open(URL(string: url)!)
        }

        #expect(app.calls == ["shrink clipboard", "pause", "resume", "settings"])
        #expect(app.ignored.isEmpty)
    }

    @Test func aURLWithAPathOrAnUnknownActionRunsNothingAndIsIgnored() {
        let app = App()
        let dispatcher = app.dispatcher()
        let urls = ["scrunch://shrink-clipboard?path=/Users/x/a.png", "scrunch://shrink-clipboard/Users/x/a.png", "scrunch://shrink"]

        for url in urls {
            dispatcher.open(URL(string: url)!)
        }

        #expect(app.calls.isEmpty)
        #expect(app.ignored.map(\.absoluteString) == urls)
    }
}
