import Foundation
import ScrunchCore
import Testing

/// URL actions (#147): `scrunch://shrink-clipboard`, `pause`, `resume` and `settings`, with no
/// path, query or fragment. Anything else is no action.
@Suite struct URLActionTests {
    private func action(_ string: String, scheme: String = "scrunch") -> URLAction? {
        URLAction(url: URL(string: string)!, scheme: scheme)
    }

    @Test func eachActionIsRead() {
        #expect(action("scrunch://shrink-clipboard") == .shrinkClipboard)
        #expect(action("scrunch://pause") == .pause)
        #expect(action("scrunch://resume") == .resume)
        #expect(action("scrunch://settings") == .settings)
    }

    @Test func theSchemeAndTheActionAreReadInAnyCase() {
        #expect(action("SCRUNCH://Pause") == .pause)
        #expect(action("scrunch://SHRINK-CLIPBOARD") == .shrinkClipboard)
    }

    @Test func theDebugBuildReadsItsOwnScheme() {
        #expect(action("scrunch-debug://pause", scheme: "scrunch-debug") == .pause)
        #expect(action("scrunch://pause", scheme: "scrunch-debug") == nil)
    }

    @Test func anotherSchemeIsNoAction() {
        #expect(action("https://pause") == nil)
        #expect(action("scrunchy://pause") == nil)
    }

    @Test func anUnknownActionIsNoAction() {
        #expect(action("scrunch://shrink") == nil)
        #expect(action("scrunch://") == nil)
        #expect(action("scrunch:pause") == nil)
    }

    @Test(arguments: [
        "scrunch://shrink-clipboard?path=/x",
        "scrunch://shrink-clipboard/Users/x/a.png",
        "scrunch://shrink-clipboard/",
        "scrunch://pause?",
        "scrunch://settings#a",
        "scrunch://user@pause",
        "scrunch://resume:80",
    ])
    func anythingPastTheActionIsNoAction(_ url: String) {
        #expect(action(url) == nil)
    }
}
