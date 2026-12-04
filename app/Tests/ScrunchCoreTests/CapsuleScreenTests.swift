import CoreGraphics
import ScrunchCore
import Testing

/// #97: with several displays, each menu bar has its own Scrunch icon, and the capsule shows
/// under the one on the screen the user is working on.
@Suite struct CapsuleScreenTests {
    /// The built-in display, left of an external 3440×1440 display, as in #97. The built-in
    /// display is the main screen.
    private let builtIn = CGRect(x: -1512, y: 0, width: 1512, height: 982)
    private let external = CGRect(x: 0, y: 0, width: 3440, height: 1440)

    /// The status item window in the menu bar of `screen`.
    private func icon(on screen: CGRect) -> StatusItemWindow {
        StatusItemWindow(frame: CGRect(x: screen.maxX - 300, y: screen.maxY - 24, width: 30, height: 24), screenFrame: screen)
    }

    @Test func theIconOnTheScreenWithThePointerIsUsed() {
        let icons = [icon(on: builtIn), icon(on: external)]
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: 1700, y: 600), mainScreen: builtIn) == 1)
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: -700, y: 400), mainScreen: builtIn) == 0)
    }

    /// The pointer can be off every screen, for example in a gap between displays of different
    /// heights.
    @Test func withThePointerOnNoScreenTheIconOnTheMainScreenIsUsed() {
        let icons = [icon(on: external), icon(on: builtIn)]
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: -700, y: 1200), mainScreen: builtIn) == 1)
    }

    /// At the very top of a screen, in its menu bar, the pointer's y is the screen's maxY.
    @Test func thePointerAtTheTopOfAScreenIsOnThatScreen() {
        let icons = [icon(on: builtIn), icon(on: external)]
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: 1700, y: 1440), mainScreen: builtIn) == 1)
    }

    @Test func withNoIconOnTheScreenWithThePointerOrTheMainScreenAnyIconIsUsed() {
        let icons = [StatusItemWindow(frame: CGRect(x: 5000, y: 5000, width: 30, height: 24), screenFrame: nil)]
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: 1700, y: 600), mainScreen: builtIn) == 0)
        #expect(CapsuleScreen.statusItem(in: [icon(on: external)], mouse: CGPoint(x: -700, y: 400), mainScreen: nil) == 0)
    }

    @Test func withOneScreenItsIconIsUsed() {
        let icons = [icon(on: external)]
        #expect(CapsuleScreen.statusItem(in: icons, mouse: CGPoint(x: 1700, y: 600), mainScreen: external) == 0)
    }

    @Test func withNoStatusItemWindowThereIsNoIcon() {
        #expect(CapsuleScreen.statusItem(in: [], mouse: CGPoint(x: 1700, y: 600), mainScreen: external) == nil)
    }
}
