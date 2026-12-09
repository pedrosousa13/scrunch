import AppKit
import ScrunchCore
import Synchronization
import Testing

/// Supplies its type lazily, and copies something else while doing so: what a source app's
/// data provider might do while Scrunch reads the items.
final class CopyWhileProviding: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        item.setData(Data([9]), forType: type)
        pasteboard?.clearContents()
        pasteboard?.setString("copied meanwhile", forType: .string)
    }
}

/// Promises a type and then supplies nothing for it.
final class ProvidesNothing: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
}

/// Runs against private named pasteboards, never the general one.
@MainActor
@Suite(.serialized) struct SystemPasteboardTests {
    static let appType = NSPasteboard.PasteboardType("com.example.app-specific")
    static let unreadableType = NSPasteboard.PasteboardType("com.example.unreadable")

    private func withPrivatePasteboard(_ body: (NSPasteboard) async throws -> Void) async rethrows {
        let pasteboard = NSPasteboard(name: .init("scrunch-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        try await body(pasteboard)
    }

    private func imageWithText() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Fixture.compressible, forType: .png)
        item.setData(Data("stale tiff".utf8), forType: .tiff)
        item.setString("caption", forType: .string)
        item.setString("<b>caption</b>", forType: .html)
        item.setData(Data([1, 2, 3]), forType: Self.appType)
        return item
    }

    private func copy(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }

    @Test func listsTheTypesOfEachItem() async {
        await withPrivatePasteboard { nsPasteboard in
            let first = NSPasteboardItem()
            first.setString("a", forType: .string)
            let second = NSPasteboardItem()
            second.setData(Fixture.minimal, forType: .png)
            copy([first, second], to: nsPasteboard)

            let read = await SystemPasteboard(name: nsPasteboard.name).itemTypes()

            #expect(read.changeCount == nsPasteboard.changeCount)
            #expect(read.types.count == 2)
            #expect(read.types[0].contains(NSPasteboard.PasteboardType.string.rawValue))
            #expect(read.types[1].contains(NSPasteboard.PasteboardType.png.rawValue))
        }
    }

    /// The drop zone's check (#104): a file URL counts, text does not.
    @Test func tellsWhetherItHoldsAFileURL() async {
        await withPrivatePasteboard { nsPasteboard in
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let text = NSPasteboardItem()
            text.setString("caption", forType: .string)
            copy([text], to: nsPasteboard)
            #expect(await !pasteboard.hasFileURLs())

            let file = NSPasteboardItem()
            file.setString(URL(filePath: "/tmp/dragged.png").absoluteString, forType: .fileURL)
            copy([file], to: nsPasteboard)
            #expect(await pasteboard.hasFileURLs())
        }
    }

    /// A shrunk copy of a copied file (#65): one item with the file URL, the image and the marker.
    @Test func writesAFileAsOneItemWithItsURLImageAndMarker() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let original = NSPasteboardItem()
            original.setString(URL(filePath: "/tmp/original.png").absoluteString, forType: .fileURL)
            copy([original], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let (urls, changeCount) = await pasteboard.fileURLs()
            #expect(urls == [URL(filePath: "/tmp/original.png")])
            let copied = URL(filePath: "/tmp/Shrunk Copies/1/original.png")

            let written = await pasteboard.writeFiles(
                [0: ShrunkFile(url: copied, image: Fixture.compressible, type: .png)], ifChangeCountIs: changeCount
            )

            #expect(written == nsPasteboard.changeCount)
            let items = try #require(nsPasteboard.pasteboardItems)
            #expect(items.count == 1)
            #expect(items[0].string(forType: .fileURL) == copied.absoluteString)
            #expect(items[0].data(forType: .png) == Fixture.compressible)
            #expect(items[0].types.contains(.init(ClipboardPolicy.markerType)))
            #expect(await pasteboard.fileURLs().urls == [copied])
        }
    }

    /// Several copied files (#73): each shrunk file's item holds its copy, and every other item
    /// stays as it was, in its place.
    @Test func writesSeveralFilesInTheirOrderAndKeepsTheOtherItemsAsTheyWere() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let files = ["/tmp/a.png", "/tmp/report.pdf", "/tmp/b.jpg"].map { URL(filePath: $0) }
            let items = files.map { file in
                let item = NSPasteboardItem()
                item.setString(file.absoluteString, forType: .fileURL)
                item.setData(Data([1, 2, 3]), forType: Self.appType)
                return item
            }
            copy(items, to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let (_, changeCount) = await pasteboard.fileURLs()
            let copyA = URL(filePath: "/tmp/Shrunk Copies/1/a.png")
            let copyB = URL(filePath: "/tmp/Shrunk Copies/2/b.jpg")

            let written = await pasteboard.writeFiles(
                [0: ShrunkFile(url: copyA, image: Fixture.compressible, type: .png),
                 2: ShrunkFile(url: copyB, image: Fixture.photoJPEG, type: .jpeg)],
                ifChangeCountIs: changeCount
            )

            #expect(written == nsPasteboard.changeCount)
            let after = try #require(nsPasteboard.pasteboardItems)
            #expect(after.count == 3)
            #expect(after[0].string(forType: .fileURL) == copyA.absoluteString)
            #expect(after[0].data(forType: .png) == Fixture.compressible)
            #expect(after[0].types.contains(.init(ClipboardPolicy.markerType)))
            #expect(after[1].string(forType: .fileURL) == files[1].absoluteString)
            #expect(after[1].data(forType: Self.appType) == Data([1, 2, 3]))
            #expect(!after[1].types.contains(.init(ClipboardPolicy.markerType)))
            #expect(after[2].string(forType: .fileURL) == copyB.absoluteString)
            #expect(after[2].data(forType: .init(ImageType.jpeg.rawValue)) == Fixture.photoJPEG)
            #expect(after[2].types.contains(.init(ClipboardPolicy.markerType)))
            #expect(await pasteboard.fileURLs().urls == [copyA, files[1], copyB])
        }
    }

    @Test func writingAFileRefusesANewerCopy() async {
        await withPrivatePasteboard { nsPasteboard in
            nsPasteboard.clearContents()
            let stale = nsPasteboard.changeCount
            nsPasteboard.clearContents()
            nsPasteboard.setString("newer", forType: .string)

            let written = await SystemPasteboard(name: nsPasteboard.name)
                .writeFiles([0: ShrunkFile(url: URL(filePath: "/tmp/a.png"), image: Data([1]), type: .png)], ifChangeCountIs: stale)

            #expect(written == nil)
            #expect(nsPasteboard.string(forType: .string) == "newer")
        }
    }

    @Test func readsThePNG() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)

            let read = try #require(await SystemPasteboard(name: nsPasteboard.name).readImage())

            #expect(read.data == Fixture.compressible)
            #expect(read.type == .png)
            #expect(read.changeCount == nsPasteboard.changeCount)
        }
    }

    @Test func readsAJPEGAndReplacesItWithAJPEG() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let item = NSPasteboardItem()
            item.setData(Fixture.photoJPEG, forType: .init("public.jpeg"))
            item.setData(Data("stale tiff".utf8), forType: .tiff)
            item.setString("caption", forType: .string)
            copy([item], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)

            let read = try #require(await pasteboard.readImage())
            #expect(read.type == .jpeg)
            #expect(read.data == Fixture.photoJPEG)
            let written = await pasteboard.replaceImage(Data([1, 2]), type: .jpeg, ifChangeCountIs: read.changeCount)

            #expect(written == nsPasteboard.changeCount)
            let replaced = try #require(nsPasteboard.pasteboardItems?.first)
            #expect(replaced.data(forType: .init("public.jpeg")) == Data([1, 2]))
            #expect(replaced.data(forType: .tiff) == nil)
            #expect(replaced.data(forType: .png) == nil)
            #expect(replaced.string(forType: .string) == "caption")
        }
    }

    /// A HEIC or AVIF copy with no PNG or JPEG of it (#114) is read as itself, and replaced with
    /// the same type.
    @Test(arguments: [(ImageType.heic, Fixture.photoHEIC), (.avif, Fixture.photoAVIF)])
    func readsAHEICOrAVIFAndReplacesItWithTheSameType(_ type: ImageType, _ image: Data) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let item = NSPasteboardItem()
            item.setData(image, forType: .init(type.rawValue))
            item.setData(Data("stale tiff".utf8), forType: .tiff)
            item.setString("caption", forType: .string)
            copy([item], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)

            let read = try #require(await pasteboard.readImage())
            #expect(read.type == type)
            #expect(read.data == image)
            let written = await pasteboard.replaceImage(Data([1, 2]), type: type, ifChangeCountIs: read.changeCount)

            #expect(written == nsPasteboard.changeCount)
            let replaced = try #require(nsPasteboard.pasteboardItems?.first)
            #expect(replaced.data(forType: .init(type.rawValue)) == Data([1, 2]))
            #expect(replaced.data(forType: .tiff) == nil)
            #expect(replaced.string(forType: .string) == "caption")
        }
    }

    /// Some apps write a HEIC with a PNG or JPEG of the same image: the PNG or JPEG is read, as
    /// before #114.
    @Test(arguments: [ImageType.png, .jpeg])
    func aPNGOrJPEGBesideAHEICIsRead(_ type: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let image = type == .png ? Fixture.compressible : Fixture.photoJPEG
            let item = NSPasteboardItem()
            item.setData(Fixture.photoHEIC, forType: .init(ImageType.heic.rawValue))
            item.setData(image, forType: .init(type.rawValue))
            copy([item], to: nsPasteboard)

            let read = try #require(await SystemPasteboard(name: nsPasteboard.name).readImage())

            #expect(read.type == type)
            #expect(read.data == image)
        }
    }

    @Test func replacingThePNGKeepsOtherTypesDropsStaleImagesAndAddsTheMarker() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)

            let written = await pasteboard.replaceImage(Fixture.minimal, type: .png, ifChangeCountIs: nsPasteboard.changeCount)

            #expect(written == nsPasteboard.changeCount)
            let items = try #require(nsPasteboard.pasteboardItems)
            #expect(items.count == 1)
            let item = items[0]
            #expect(item.data(forType: .png) == Fixture.minimal)
            #expect(item.data(forType: .tiff) == nil)
            #expect(item.string(forType: .string) == "caption")
            #expect(item.string(forType: .html) == "<b>caption</b>")
            #expect(item.data(forType: Self.appType) == Data([1, 2, 3]))
            #expect(item.types.contains(.init(ClipboardPolicy.markerType)))
        }
    }

    @Test func restoreOriginalPutsBackEveryTypeAsCopied() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)
            let copied = nsPasteboard.pasteboardItems![0].types.map { ($0, nsPasteboard.pasteboardItems![0].data(forType: $0)) }
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let original = OriginalKeeper(pasteboard: pasteboard)
            let shrinks = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(Fixture.minimal, transparent: false))
            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

            #expect(await original.restore())

            let item = try #require(nsPasteboard.pasteboardItems?.first)
            for (type, data) in copied {
                #expect(item.data(forType: type) == data, "\(type.rawValue)")
            }
            #expect(item.types.contains(.init(ClipboardPolicy.markerType)))
        }
    }

        @Test func anOriginalWithATypeThatCannotBeReadIsNotKept() async {
        await withPrivatePasteboard { nsPasteboard in
            let item = imageWithText()
            let provider = ProvidesNothing()
            item.setDataProvider(provider, forTypes: [Self.unreadableType])
            copy([item], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let original = OriginalKeeper(pasteboard: pasteboard)
            let shrinks = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(Fixture.minimal, transparent: false))

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

            #expect(outcome == .replaced(before: Fixture.compressible.count, after: Fixture.minimal.count))
            #expect(await !original.canRestore)
            withExtendedLifetime(provider) {}
        }
    }

    @Test func aClipboardThatChangedIsNotOverwritten() async {
        await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)
            let seen = nsPasteboard.changeCount
            nsPasteboard.clearContents()
            nsPasteboard.setString("copied meanwhile", forType: .string)

            let written = await SystemPasteboard(name: nsPasteboard.name)
                .replaceImage(Fixture.minimal, type: .png, ifChangeCountIs: seen)

            #expect(written == nil)
            #expect(nsPasteboard.string(forType: .string) == "copied meanwhile")
            #expect(nsPasteboard.data(forType: .png) == nil)
        }
    }

    @Test func aClipboardThatChangesWhileItsItemsAreReadIsNotOverwritten() async {
        await withPrivatePasteboard { nsPasteboard in
            let provider = CopyWhileProviding()
            let item = imageWithText()
            item.setDataProvider(provider, forTypes: [Self.appType.rawValue + ".lazy"].map { .init($0) })
            copy([item], to: nsPasteboard)
            let seen = nsPasteboard.changeCount

            let written = await SystemPasteboard(name: nsPasteboard.name)
                .replaceImage(Fixture.minimal, type: .png, ifChangeCountIs: seen)

            #expect(written == nil)
            #expect(nsPasteboard.string(forType: .string) == "copied meanwhile")
            #expect(nsPasteboard.data(forType: .png) == nil)
            withExtendedLifetime(provider) {}
        }
    }

    @Test func theHotkeyOptimizesAPNGThatIsNotTheFirstItem() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let text = NSPasteboardItem()
            text.setString("first item", forType: .string)
            copy([text, imageWithText()], to: nsPasteboard)

            let outcome = await ClipboardOptimizer(pasteboard: SystemPasteboard(name: nsPasteboard.name), engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .lossless)

            let items = try #require(nsPasteboard.pasteboardItems)
            #expect(items.count == 2)
            #expect(items[0].string(forType: .string) == "first item")
            #expect(items[0].data(forType: .png) == nil)
            let png = try #require(items[1].data(forType: .png))
            #expect(png.count < Fixture.compressible.count)
            #expect(items[1].string(forType: .string) == "caption")
            #expect(items[1].types.contains(.init(ClipboardPolicy.markerType)))
            #expect(outcome == .replaced(before: Fixture.compressible.count, after: png.count))
        }
    }

    /// `NSPasteboard` is not documented as thread-safe: a poll of the change count or the access
    /// behavior during a write waits on the pasteboard's queue instead of reading from a second thread.
    @Test func readsDuringAWriteWaitForItOnThePasteboardsQueue() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let writing = Mutex(false)
            let release = DispatchSemaphore(value: 0)
            await pasteboard.afterClearingForTesting {
                writing.withLock { $0 = true }
                release.wait()
            }
            let before = nsPasteboard.changeCount
            let write = Task { await pasteboard.replaceImage(Fixture.minimal, type: .png, ifChangeCountIs: before) }
            while !writing.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }

            let done = Mutex((changeCount: false, accessBehavior: false))
            let changeCount = Task {
                let value = await pasteboard.changeCount
                done.withLock { $0.changeCount = true }
                return value
            }
            let accessBehavior = Task {
                let value = await pasteboard.accessBehavior
                done.withLock { $0.accessBehavior = true }
                return value
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(!done.withLock { $0.changeCount })
            #expect(!done.withLock { $0.accessBehavior })

            release.signal()
            let written = try #require(await write.value)
            #expect(await changeCount.value == written)
            #expect(await accessBehavior.value == nsPasteboard.accessBehavior)
        }
    }

    /// What automatic mode's poll does: a timer on the pasteboard's queue reads the count there.
    @Test func aTimerOnThePasteboardsQueueReadsTheChangeCountThere() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            copy([imageWithText()], to: nsPasteboard)
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let timer = DispatchPollTimer(interval: .milliseconds(10), leeway: .milliseconds(0), queue: pasteboard.queue)
            let read = Mutex<Int?>(nil)

            timer.start { read.withLock { $0 = pasteboard.changeCountOnQueue() } }
            while read.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(5)) }
            timer.stop()

            #expect(read.withLock { $0 } == nsPasteboard.changeCount)
        }
    }
}
