import Foundation
import ScrunchCore
import Testing

/// ⌘ while dropping (#209): a drop goes to the other destination of Save shrunk files.
@Suite struct ShrunkFileDestinationTests {
    private static let chosen = Data([1, 2, 3])

    @Test(arguments: [
        // Setting, ⌘ held, output folder, the drop's destination.
        (ShrunkFileDestination.inPlace, false, nil, ShrunkFileDestination.inPlace),
        (.inPlace, false, chosen, .inPlace),
        (.inPlace, true, chosen, .folder(bookmark: chosen)),
        // No output folder chosen, or not found: ⌘ changes nothing, and nothing is asked.
        (.inPlace, true, nil, .inPlace),
        (.folder(bookmark: chosen), false, chosen, .folder(bookmark: chosen)),
        (.folder(bookmark: chosen), false, nil, .folder(bookmark: chosen)),
        (.folder(bookmark: chosen), true, chosen, .inPlace),
        (.folder(bookmark: chosen), true, nil, .inPlace),
    ] as [(ShrunkFileDestination, Bool, Data?, ShrunkFileDestination)])
    func aDropWithCommandGoesToTheOtherDestination(
        setting: ShrunkFileDestination, commandHeld: Bool, outputFolder: Data?, expected: ShrunkFileDestination
    ) {
        #expect(ShrunkFileDestination.ofDrop(setting: setting, commandHeld: commandHeld, outputFolder: outputFolder) == expected)
    }
}
