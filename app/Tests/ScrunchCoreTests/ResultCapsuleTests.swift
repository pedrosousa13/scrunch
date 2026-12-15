import Foundation
import ScrunchCore
import Testing

@Suite struct ResultCapsuleTests {
    @Test func aShrunkImageShowsBothSizesAndThePercentChange() {
        let capsule = ResultCapsule(.replaced(before: 2_400_000, after: 380_000))

        #expect(capsule == .shrunk(before: "2.4 MB", after: "380 KB", change: "−84%"))
    }

    @Test func aTinySavingStillShowsAsSmaller() {
        let capsule = ResultCapsule(.replaced(before: 1_000_000, after: 999_000))

        #expect(capsule == .shrunk(before: "1 MB", after: "999 KB", change: "−1%"))
    }

    /// After a press of the minus button (#116): the new size against the original's, and the
    /// new pixel dimensions.
    @Test func aDownscaledResultShowsItsSizeAndPixelDimensions() {
        let pressed = ResultDownscaler.Pressed(originalSize: 2_400_000, size: 120_000, width: 1512, height: 982, canDownscale: true)

        let capsule = ResultCapsule(pressed)

        #expect(capsule == .shrunk(before: "2.4 MB", after: "120 KB", change: "−95%", dimensions: PixelSize(width: 1512, height: 982)))
        #expect(
            capsule.accessibilityLabel
                == "Shrunk from 2.4 megabytes to 120 kilobytes, 95 percent smaller, 1512 by 982 pixels"
        )
    }

    /// The capsule shows the pixel dimensions as "1512 × 982".
    @Test func pixelDimensionsShowWithATimesSign() {
        #expect(PixelSize(width: 1512, height: 982).label == "1512 × 982")
    }

    /// Several copied files (#73): how many were shrunk, of how many, and the bytes saved.
    @Test func severalShrunkFilesShowTheTotal() {
        let capsule = ResultCapsule(.filesReplaced(shrunk: 3, files: 5, before: 4_800_000, after: 1_100_000))

        #expect(capsule == .shrunkFiles(shrunk: 3, of: 5, saved: "3.7 MB"))
        #expect(capsule?.hasButtons == true)
        #expect(capsule?.isCompact == false)
        #expect(capsule?.accessibilityLabel == "Shrunk 3 of 5 files, 3.7 megabytes saved")
    }

    /// A multi-page TIFF (#164) and an animated image are left as they are, and the capsule says
    /// why.
    @Test func aMultiPageOrAnimatedImageShowsWhyItWasSkipped() {
        let multiPage = ResultCapsule(.unchanged(size: 1_000, reason: .multiPage))
        let animated = ResultCapsule(.unchanged(size: 1_000, reason: .animated))

        #expect(multiPage == .skipped(reason: "multi-page image"))
        #expect(multiPage?.accessibilityLabel == "Skipped: multi-page image")
        #expect(animated == .skipped(reason: "animated image"))
    }

    /// A PDF with an attachment, left as it is because Remove location is on (#134), does not
    /// say "Already optimal": the capsule and the status line say why, and how to shrink it.
    @Test func aPDFLeftAsItIsForItsAttachmentsSaysWhy() {
        let outcome = ClipboardOutcome.unchanged(size: 1_000, reason: .hasAttachment)
        let capsule = ResultCapsule(outcome)

        #expect(capsule == .skipped(reason: "has attachments; turn off Remove location to shrink"))
        #expect(capsule?.accessibilityLabel == "Skipped: has attachments; turn off Remove location to shrink")
        #expect(outcome.summary == "Has attachments; turn off Remove location to shrink")
    }

    /// Restore Original (#79): a quiet confirmation, or a message when the original is gone.
    @Test func aRestoreSaysTheOriginalIsOnTheClipboardOrIsGone() {
        let restored = ResultCapsule(HistoryStore.RestoreResult.restored)
        let missing = ResultCapsule(HistoryStore.RestoreResult.originalMissing)

        #expect(restored == .restored)
        #expect(restored?.accessibilityLabel == "Original on the clipboard")
        #expect(missing == .originalMissing)
        #expect(missing?.accessibilityLabel == "Original is gone: nothing copied")
        #expect(restored?.isCompact == true && missing?.isCompact == true)
        #expect(restored?.hasButtons == false && missing?.hasButtons == false)
        // A new copy while Restore wrote: the clipboard holds that copy; nothing to say.
        #expect(ResultCapsule(HistoryStore.RestoreResult.clipboardChanged) == nil)
    }

    /// Restore of a user file Scrunch wrote over (#105): back in the file, or, when the file is
    /// moved or gone, on the clipboard as a new file. Both in the Restored form.
    @Test func aRestoreOfAUserFileSaysWhereTheOriginalWent() {
        let inFile = ResultCapsule(HistoryStore.RestoreResult.restoredInFile)
        let newFile = ResultCapsule(HistoryStore.RestoreResult.restoredAsNewFile)

        #expect(inFile?.accessibilityLabel == "Original restored")
        #expect(newFile?.accessibilityLabel == "Original on the clipboard as a new file")
        #expect(inFile?.isCompact == true && newFile?.isCompact == true)
        #expect(inFile?.hasButtons == false && newFile?.hasButtons == false)
    }

    /// Restore of a shrunk file in the output folder (#109): an edited or moved copy is kept, and
    /// a copy that could not be deleted is a warning, with how many over several files.
    @Test func aRestoreOfACopyInTheOutputFolderSaysWhatHappenedToIt() {
        let kept = ResultCapsule(HistoryStore.RestoreResult.restoredCopyKept)
        let notDeleted = ResultCapsule(HistoryStore.RestoreResult.copyNotDeleted)
        let one = ResultCapsule(HistoryStore.RestoreResult.copiesNotDeleted(count: 1))
        let two = ResultCapsule(HistoryStore.RestoreResult.copiesNotDeleted(count: 2))

        #expect(kept?.accessibilityLabel == "Original restored: the shrunk file was kept")
        #expect(notDeleted?.accessibilityLabel == "Could not delete the shrunk file")
        #expect(one?.accessibilityLabel == "Original restored; 1 shrunk file could not be deleted")
        #expect(two?.accessibilityLabel == "Original restored; 2 shrunk files could not be deleted")
        #expect(kept?.isCompact == true && notDeleted?.isCompact == true && one?.isCompact == true)
        #expect(kept?.hasButtons == false && notDeleted?.hasButtons == false && one?.hasButtons == false)
    }

    /// Undo of a drop (#103) where some files could not get their original back: how many did,
    /// how many originals went on the clipboard instead, and how many could not be put back
    /// (#169). A count of 0 is left out.
    @Test(arguments: [
        (3, 2, 0, "3 restored, 2 on the clipboard"),
        (2, 0, 1, "2 restored, 1 could not be restored"),
        (3, 2, 1, "3 restored, 2 on the clipboard, 1 could not be restored"),
        (0, 2, 1, "2 on the clipboard, 1 could not be restored"),
        (0, 2, 0, "2 originals on the clipboard as new files"),
        (0, 1, 0, "1 original on the clipboard as a new file"),
        (2, 0, 3, "2 restored, 3 could not be restored"),
    ])
    func anUndoOfSeveralFilesSaysHowManyWentEachWay(_ inFile: Int, _ onClipboard: Int, _ lost: Int, _ text: String) {
        let capsule = ResultCapsule(HistoryStore.RestoreResult.restoredFiles(inFile: inFile, onClipboard: onClipboard, lost: lost))

        #expect(capsule == .restoredFiles(inFile: inFile, onClipboard: onClipboard, lost: lost))
        #expect(capsule?.accessibilityLabel == text)
        #expect(ResultCapsule.restoredFilesText(inFile: inFile, onClipboard: onClipboard, lost: lost) == text)
        #expect(capsule?.isCompact == true && capsule?.hasButtons == false)
    }

    /// The user file changed since Scrunch wrote it: Restore left it as it is.
    @Test func aRestoreOfAChangedFileSaysSo() {
        let changed = ResultCapsule(HistoryStore.RestoreResult.fileChanged)

        #expect(changed == .fileChanged)
        #expect(changed?.accessibilityLabel == "File changed since: original on the clipboard")
        #expect(changed?.isCompact == true && changed?.hasButtons == false)
    }

    /// The backup is gone, not the file: the capsule does not say the file is gone.
    @Test func aRestoreWithTheBackupGoneSaysSo() {
        let missing = ResultCapsule(HistoryStore.RestoreResult.backupMissing)

        #expect(missing == .backupMissing)
        #expect(missing?.accessibilityLabel == "Backup is gone: original on the clipboard")
        #expect(missing?.isCompact == true && missing?.hasButtons == false)
    }

    /// Writing into the user file failed: not the same as a file that is gone.
    @Test func aRestoreThatCouldNotWriteTheFileSaysSo() {
        let notWritten = ResultCapsule(HistoryStore.RestoreResult.fileNotWritten)

        #expect(notWritten == .fileNotWritten)
        #expect(notWritten?.accessibilityLabel == "Could not restore the file: original on the clipboard")
        #expect(notWritten?.isCompact == true && notWritten?.hasButtons == false)
    }

    @Test func anAlreadyOptimalImageShowsItsSizeAndNoChange() {
        let capsule = ResultCapsule(.unchanged(size: 512_000, reason: .alreadyOptimal))

        #expect(capsule == .alreadyOptimal(size: "512 KB"))
    }

    @Test func otherOutcomesShowNoCapsule() {
        let outcomes: [ClipboardOutcome] = [
            .unchanged(size: 1, reason: .outOfTime),
            .unchanged(size: 1, reason: .encodeFailed),
            // Same size: there is no size change to show; the status line says what changed.
            .replaced(before: 1_000, after: 1_000), .hdrMetadataRemoved(size: 1_000),
            .noImage, .cancelled, .clipboardChanged, .failed(reason: "bad"), .accessDenied,
        ]
        for outcome in outcomes {
            #expect(ResultCapsule(outcome) == nil, "\(outcome)")
        }
    }

    /// An HDR JPEG is left as it is so its gain map survives: shown as a skip.
    @Test func anHDRImageShowsAsSkipped() {
        #expect(ResultCapsule(.unchanged(size: 1, reason: .hdr)) == .skipped(reason: "HDR image"))
    }

    /// Removing the metadata took the HDR with it: the capsule says so.
    @Test func anHDRImageThatLostItsHDRShowsIt() {
        let capsule = ResultCapsule(.hdrFlattened(size: 1_000))

        #expect(capsule == .hdrLost)
        #expect(capsule?.accessibilityLabel == "HDR image: metadata removed, HDR lost")
    }

    /// Undo puts the original, with its HDR, back on the clipboard: the HDR lost capsule has a
    /// button, like Shrunk. Already optimal and Skipped have none.
    @Test func theHDRLostCapsuleHasButtonsLikeShrunk() {
        #expect(ResultCapsule.hdrLost.hasButtons)
        #expect(ResultCapsule.shrunk(before: "2 MB", after: "1 MB", change: "−50%").hasButtons)
        #expect(!ResultCapsule.skipped(reason: "Figma rule").hasButtons)
        #expect(!ResultCapsule.alreadyOptimal(size: "512 KB").hasButtons)
    }

    /// It stays the smaller, quieter form: a symbol and one line.
    @Test func theHDRLostCapsuleStaysCompact() {
        #expect(ResultCapsule.hdrLost.isCompact)
        #expect(!ResultCapsule.shrunk(before: "2 MB", after: "1 MB", change: "−50%").isCompact)
    }

    @Test func aSkippedCopyShowsTheReason() {
        #expect(ResultCapsule(.skipped(.ignoredSourceApp("Figma"))) == .skipped(reason: "Figma rule"))
    }

    /// Short labels from docs/design/README.md, not the status line's longer summary.
    @Test func eachSkipReasonHasAShortLabel() {
        let labels: [(SkipReason, String)] = [
            (.concealed, "private content"), (.transient, "temporary content"), (.autoGenerated, "generated content"),
            (.fileURL, "copied file"), (.multipleItems, "multiple items"), (.unsupportedImage, "unsupported format"),
            (.noImageFiles, "no PNG or JPEG files"), (.folder, "folder"), (.notImageFile, "not an image"),
            (.fileNotAvailable, "file not available"),
        ]
        for (reason, label) in labels {
            #expect(ResultCapsule(.skipped(reason)) == .skipped(reason: label))
        }
    }

    @Test func aQuietSkipShowsNoCapsule() {
        #expect(ResultCapsule(.skipped(.optimizedByScrunch)) == nil)
        #expect(ResultCapsule(.skipped(.noImage)) == nil)
    }

    @Test func voiceOverReadsTheSizesInWords() {
        let capsule = ResultCapsule(.replaced(before: 2_400_000, after: 380_000))

        #expect(capsule?.accessibilityLabel == "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller")
    }

    @Test func voiceOverReadsTheSkipReason() {
        let capsule = ResultCapsule(.skipped(.ignoredSourceApp("Figma")))

        #expect(capsule?.accessibilityLabel == "Skipped: Figma rule")
    }

    /// A file Scrunch already shrank (#115) is a skip the capsule shows.
    @Test func aFileScrunchAlreadyShrankShowsAsSkipped() {
        let capsule = ResultCapsule(.skipped(.alreadyShrunk))

        #expect(capsule?.accessibilityLabel == "Skipped: already shrunk")
    }

    /// Compare (#51) opens the History entry of the run the capsule shows, never another one.
    @Test func aShrunkCapsuleOffersCompareForItsRunsEntryOnly() async throws {
        try await withHistory { history in
            let run = try #require(recordRun(history))
            let later = try #require(recordRun(history))

            #expect(await ResultCapsule.compare(shrunk(run), in: history) == run)
            #expect(await ResultCapsule.compare(shrunk(later), in: history) == later)
        }
    }

    /// Deleted, cleared or pruned, or never written.
    @Test func aShrunkCapsuleWhoseEntryIsGoneOffersNoCompare() async throws {
        try await withHistory { history in
            let run = try #require(recordRun(history))
            await history.delete(try #require(await history.entry(run)))

            #expect(await ResultCapsule.compare(shrunk(run), in: history) == nil)
            #expect(await ResultCapsule.compare(shrunk(UUID()), in: history) == nil)
        }
    }

    /// With History Off the run records no entry.
    @Test func aShrunkCapsuleWithoutAnEntryOffersNoCompare() async throws {
        try await withHistory { history in
            _ = recordRun(history)

            #expect(await ResultCapsule.compare(.replaced(before: 2_400_000, after: 380_000), in: history) == nil)
        }
    }

    /// An HDR image that got smaller and stayed HDR (#171) shows Shrunk with its sizes, with no
    /// Compare, which cannot show HDR: none, and no room kept for one.
    @Test func aSmallerHDRImageShowsShrunkWithNoCompare() async throws {
        try await withHistory { history in
            let run = try #require(recordRun(history))
            let outcome = ClipboardOutcome.replaced(before: 2_400_000, after: 380_000, historyEntry: run, hdr: .kept)

            #expect(ResultCapsule(outcome) == .shrunk(before: "2.4 MB", after: "380 KB", change: "−84%"))
            #expect(!outcome.offersCompare)
            #expect(shrunk(run).offersCompare)
            #expect(await ResultCapsule.compare(outcome, in: history) == nil)
        }
    }

    @Test func otherCapsulesOfferNoCompare() async throws {
        try await withHistory { history in
            let run = try #require(recordRun(history))
            // Same size: no capsule shows.
            let outcome = ClipboardOutcome.replaced(before: 1_000, after: 1_000, historyEntry: run)

            #expect(await ResultCapsule.compare(outcome, in: history) == nil)
            for outcome: ClipboardOutcome in [
                .unchanged(size: 512_000, reason: .alreadyOptimal), .skipped(.noImage), .hdrFlattened(size: 1),
                .filesReplaced(shrunk: 2, files: 2, before: 2_000, after: 1_000),
            ] {
                #expect(await ResultCapsule.compare(outcome, in: history) == nil, "\(outcome)")
            }
        }
    }

    /// A file saved in another format (#159): the Shrunk capsule shows both formats, and says
    /// them to VoiceOver. No Compare for WebP, which the engine does not decode.
    @Test func aConvertedFileShowsBothFormats() {
        let formats = FormatChange(from: .png, to: .webp)
        let outcome = ClipboardOutcome.replaced(
            before: 2_400_000, after: 380_000, historyEntry: UUID(), formats: formats
        )
        let capsule = ResultCapsule(outcome)

        #expect(capsule == .shrunk(before: "2.4 MB", after: "380 KB", change: "−84%", formats: formats))
        #expect(capsule?.accessibilityLabel == "Shrunk from 2.4 megabytes to 380 kilobytes, 84 percent smaller, PNG to WebP")
        #expect(!outcome.offersCompare)
        #expect(ClipboardOutcome.replaced(
            before: 2, after: 1, historyEntry: UUID(), formats: FormatChange(from: .jpeg, to: .png)
        ).offersCompare)
    }
}

private func shrunk(_ run: HistoryEntry.ID) -> ClipboardOutcome {
    .replaced(before: 2_400_000, after: 380_000, historyEntry: run)
}

private func withHistory(_ body: (HistoryStore) async throws -> Void) async rethrows {
    let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000)))
}

private func recordRun(_ history: HistoryStore) -> HistoryEntry.ID? {
    history.recordLater(original: Data(count: 1_000), originalType: .png, optimized: Data(count: 200), optimizedType: .png, preset: .balanced)
}
