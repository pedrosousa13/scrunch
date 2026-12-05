import AppKit
import Foundation
import ScrunchCore
import Testing

/// Shrink with Scrunch (#107): what the Service does with its pasteboard, on a private pasteboard
/// in place of the one macOS sends.
@MainActor @Suite struct ShrinkServiceTests {
    /// The setting the Service reads, and its calls to `shrinkFiles`.
    final class Recorder {
        var shrunk: [[URL]] = []
        var isOn = true
    }

    private func service(_ recorder: Recorder) -> ShrinkService {
        ShrinkService(
            title: "Shrink with Scrunch Debug",
            isOn: { recorder.isOn },
            shrinkFiles: { recorder.shrunk.append($0) }
        )
    }

    /// A private pasteboard holding `objects`, released when `body` returns.
    private func withPasteboard(_ objects: [any NSPasteboardWriting], _ body: (NSPasteboard) throws -> Void) rethrows {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ScrunchTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects(objects)
        try body(pasteboard)
    }

    @Test func imageFilesGoToShrinkFilesInSelectionOrder() {
        let recorder = Recorder()
        let files = [URL(filePath: "/tmp/Photo.jpg"), URL(filePath: "/tmp/Shot.png")]
        withPasteboard(files as [NSURL]) { pasteboard in
            var error: NSString?
            service(recorder).shrinkWithScrunch(pasteboard, userData: nil, error: &error)

            #expect(error == nil)
            #expect(recorder.shrunk == [files])
        }
    }

    @Test func withTheSettingOffNothingShrinksAndMacOSGetsTheReason() {
        let recorder = Recorder()
        recorder.isOn = false
        withPasteboard([URL(filePath: "/tmp/Shot.png") as NSURL]) { pasteboard in
            var error: NSString?
            service(recorder).shrinkWithScrunch(pasteboard, userData: nil, error: &error)

            #expect(error == "Shrink with Scrunch Debug is off in Settings.")
            #expect(recorder.shrunk.isEmpty)
        }
    }

    @Test func aPasteboardWithNoFilesShrinksNothingAndMacOSGetsTheReason() {
        let recorder = Recorder()
        let objects: [any NSPasteboardWriting] = ["Shot.png" as NSString, URL(string: "https://example.com/a.png")! as NSURL]
        withPasteboard(objects) { pasteboard in
            var error: NSString?
            service(recorder).shrinkWithScrunch(pasteboard, userData: nil, error: &error)

            #expect(error == "No files to shrink.")
            #expect(recorder.shrunk.isEmpty)
        }
    }
}
