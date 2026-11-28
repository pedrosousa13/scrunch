import ScrunchCore
import Testing

@Suite struct PasteTargetFormatsTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let target: String?
        let copied: ImageType
        let requested: ImageType
        let expected: PasteFormat
        var testDescription: String { "\(target ?? "unknown") asks \(requested) of a \(copied) copy" }
    }

    @Test(arguments: [
        // Unknown apps get the copied format, optimized, and the other format converted.
        Case(target: nil, copied: .png, requested: .png, expected: .png),
        Case(target: nil, copied: .png, requested: .jpeg, expected: .jpeg),
        Case(target: "com.example.unknown", copied: .jpeg, requested: .jpeg, expected: .jpeg),
        Case(target: "com.example.unknown", copied: .jpeg, requested: .png, expected: .png),
        // Sharing apps take the optimized image in either format.
        Case(target: "com.tinyspeck.slackmacgap", copied: .png, requested: .jpeg, expected: .jpeg),
        Case(target: "com.apple.mail", copied: .png, requested: .png, expected: .png),
        Case(target: "com.google.Chrome", copied: .jpeg, requested: .png, expected: .png),
        // Figma gets every pixel.
        Case(target: "com.figma.Desktop", copied: .png, requested: .png, expected: .losslessPNG),
        Case(target: "com.figma.Desktop", copied: .jpeg, requested: .png, expected: .losslessPNG),
        Case(target: "com.figma.Desktop", copied: .png, requested: .jpeg, expected: .jpeg),
        // So do image editors.
        Case(target: "com.adobe.Photoshop", copied: .jpeg, requested: .png, expected: .losslessPNG),
        Case(target: "com.pixelmatorteam.pixelmator.x", copied: .jpeg, requested: .png, expected: .losslessPNG),
    ])
    func theRequestedTypeIsServedInTheTargetsPreferredFormat(_ c: Case) {
        #expect(PasteTargetFormats.standard.format(for: c.requested, copied: c.copied, target: c.target) == c.expected)
    }

    @Test func unknownAppsPreferTheCopiedFormatFirst() {
        let table = PasteTargetFormats.standard

        #expect(table.preferred(by: nil, copied: .png) == [.png, .jpeg])
        #expect(table.preferred(by: "com.example.unknown", copied: .jpeg) == [.jpeg, .png])
    }

    @Test func theTableIsDataThatCanBeChanged() {
        var table = PasteTargetFormats.standard
        table.preferences["com.example.editor"] = [.losslessPNG]

        #expect(table.format(for: .png, copied: .jpeg, target: "com.example.editor") == .losslessPNG)
    }
}
