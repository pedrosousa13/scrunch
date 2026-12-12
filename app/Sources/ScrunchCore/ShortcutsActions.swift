import AppIntents
import Foundation
import UniformTypeIdentifiers

/// The Shortcuts actions in this package (#142), for the app's `AppIntentsPackage` to include.
public struct ScrunchCoreAppIntents: AppIntentsPackage {}

/// Runs the **Shortcuts actions** (#142) in the app: the files an action gets go through the
/// drop's shrink (`DroppedFileShrinker.enqueue(_:options:)`), queued behind any drop, at Settings'
/// options and the **Metadata policy**. Each action gets new files back; nothing is written over
/// the files it was given. The app registers one with `AppDependencyManager` at launch.
public struct ShortcutsRunner: Sendable {
    private let shrinker: DroppedFileShrinker
    private let options: @Sendable () -> DroppedFileShrinker.Options
    private let afterRun: @Sendable () async -> Void

    /// - Parameters:
    ///   - options: the options of a drop, read for each run;
    ///     `DroppedFileShrinker.Options(settings:)` in the app.
    ///   - afterRun: runs once each action's files are done; the app refreshes History.
    public init(
        shrinker: DroppedFileShrinker, options: @escaping @Sendable () -> DroppedFileShrinker.Options,
        afterRun: @escaping @Sendable () async -> Void = {}
    ) {
        self.shrinker = shrinker
        self.options = options
        self.afterRun = afterRun
    }

    /// What one action did: a file for each file it got, in order, and the text Shortcuts shows.
    struct Run {
        let files: [IntentFile]
        let summary: String
    }

    /// Shrinks `files` at Settings' options, each in its own format, changed by `change`. A file
    /// that is not an image, or is not made smaller, resized or converted, comes back as it was,
    /// and the summary lists it as skipped, with the reason. `done` is the summary's verb:
    /// "Shrank".
    func run(
        _ files: [IntentFile], done: String, change: (inout DroppedFileShrinker.Options) -> Void = { _ in }
    ) async -> Run {
        var options = options()
        options.outputFormat = .sameAsOriginal
        change(&options)
        let inputs = files.map(\.data)
        let results = await shrinker.enqueue(inputs, options: options).value
        await afterRun()
        var output: [IntentFile] = []
        var skipped: [String] = []
        for (index, (file, result)) in zip(files, results).enumerated() {
            let reason: String
            switch result {
            case let .file(new):
                // A file in its own format keeps its name, whatever its extension.
                let name = ImageType(signatureOf: inputs[index]) == new.type ? file.filename : new.type.renaming(file.filename)
                output.append(IntentFile(data: new.data, filename: name, type: UTType(new.type.rawValue)))
                continue
            case let .unchanged(outcome): reason = Self.reason(outcome)
            case let .refused(refusal): reason = Self.reason(refusal)
            }
            output.append(file)
            skipped.append("\(file.filename) (\(reason))")
        }
        let written = files.count - skipped.count
        var summary = "\(done) \(written) \(written == 1 ? "file" : "files")."
        if !skipped.isEmpty { summary += " Skipped \(skipped.count): \(skipped.joined(separator: ", "))." }
        return Run(files: output, summary: summary)
    }

    /// Why a file came back as it was.
    private static func reason(_ outcome: ClipboardOutcome) -> String {
        switch outcome {
        case let .unchanged(_, reason): reason.text
        // Only a file over `CopiedFile.maximumSize`: the action has its bytes.
        case .skipped(.fileNotAvailable): "too large"
        case let .skipped(reason): reason.summary
        case let .failed(reason): "could not shrink: \(reason)"
        default: outcome.summary
        }
    }

    /// Why an action did not take a file; also why a convert or resize over the local interface
    /// (#146) did not.
    static func reason(_ refusal: DroppedFileShrinker.Refusal) -> String {
        switch refusal {
        case .notAnImage: "not an image"
        case let .notConvertible(format): "cannot be converted to \(format.name)"
        case .withinSize: "already at or under that size"
        case .notResizable: "cannot be resized"
        }
    }
}

/// Shrink Files (#142): shrinks files as a drop does, in their own formats, at Settings' preset
/// or the one given, and returns the shrunk files.
public struct ShrinkFilesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Shrink Files"
    public static let description = IntentDescription(
        "Shrinks images as Scrunch does, and returns the smaller files. The original files are not changed."
    )

    @Parameter(title: "Files")
    public var files: [IntentFile]

    @Parameter(title: "Preset", description: "The preset in Scrunch's settings when not set.")
    public var preset: ShortcutsPreset?

    /// Set by the app with `AppDependencyManager`; a test sets it here.
    @Dependency var runner: ShortcutsRunner

    public static var parameterSummary: some ParameterSummary {
        Summary("Shrink \(\.$files)") { \.$preset }
    }

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let run = await runner.run(files, done: "Shrank") { options in
            if let preset { options.quality = preset.preset }
        }
        return .result(value: run.files, dialog: IntentDialog(stringLiteral: run.summary))
    }
}

/// Convert Files (#142): converts files to a format, at Settings' preset, as a file saved in
/// another format is (#159), and returns the converted files, even when larger.
public struct ConvertFilesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Convert Files"
    public static let description = IntentDescription(
        "Converts images to WebP, AVIF, JPEG or PNG with Scrunch, and returns the new files. The original files are not changed."
    )

    @Parameter(title: "Files")
    public var files: [IntentFile]

    @Parameter(title: "Format")
    public var format: ShortcutsFormat

    /// Set by the app with `AppDependencyManager`; a test sets it here.
    @Dependency var runner: ShortcutsRunner

    public static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$files) to \(\.$format)")
    }

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let run = await runner.run(files, done: "Converted") { options in
            options.outputFormat = format.outputFormat
            options.keepsLargerConversion = true
        }
        return .result(value: run.files, dialog: IntentDialog(stringLiteral: run.summary))
    }
}

/// Resize Images (#142): resizes images so their longest side is a size in pixels, or to a share
/// of their size, optimized at Settings' preset in their own format, as Maximum size does (#119),
/// and returns the resized files. An image is never made larger.
public struct ResizeImagesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Resize Images"
    public static let description = IntentDescription(
        "Resizes images with Scrunch to a longest side in pixels or a percentage of their size, and returns the new files. The original files are not changed."
    )

    @Parameter(title: "Files")
    public var files: [IntentFile]

    @Parameter(title: "Size", inclusiveRange: (1, 100_000))
    public var size: Int

    @Parameter(title: "Unit", default: .pixels)
    public var unit: ShortcutsResizeUnit

    /// Set by the app with `AppDependencyManager`; a test sets it here.
    @Dependency var runner: ShortcutsRunner

    public static var parameterSummary: some ParameterSummary {
        Summary("Resize \(\.$files) to \(\.$size) \(\.$unit)")
    }

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let resize: ResizeSize = switch unit {
        case .pixels: .longestSide(size)
        case .percent: .percent(size)
        }
        let run = await runner.run(files, done: "Resized") { $0.resize = resize }
        return .result(value: run.files, dialog: IntentDialog(stringLiteral: run.summary))
    }
}

/// What Resize Images' size is in (#142).
public enum ShortcutsResizeUnit: String, AppEnum {
    /// The longest side, in pixels.
    case pixels
    /// A share of the width and height.
    case percent

    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "Unit"
    public static let caseDisplayRepresentations: [ShortcutsResizeUnit: DisplayRepresentation] = [
        .pixels: "px (longest side)", .percent: "%",
    ]
}

/// The quality presets, as Shortcuts shows them (#142): one case for each `QualityPreset`.
public enum ShortcutsPreset: String, AppEnum {
    case lossless
    case balanced
    case smallest

    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    public static let caseDisplayRepresentations: [ShortcutsPreset: DisplayRepresentation] = [
        .lossless: "Lossless", .balanced: "Balanced", .smallest: "Smallest",
    ]

    var preset: QualityPreset {
        switch self {
        case .lossless: .lossless
        case .balanced: .balanced
        case .smallest: .smallest
        }
    }
}

/// The formats Convert Files converts to, as Shortcuts shows them (#142): one case for each
/// `OutputFormat` but `sameAsOriginal`.
public enum ShortcutsFormat: String, AppEnum {
    case webp
    case avif
    case jpeg
    case png

    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "Format"
    public static let caseDisplayRepresentations: [ShortcutsFormat: DisplayRepresentation] = [
        .webp: "WebP", .avif: "AVIF", .jpeg: "JPEG", .png: "PNG",
    ]

    var outputFormat: OutputFormat {
        switch self {
        case .webp: .webp
        case .avif: .avif
        case .jpeg: .jpeg
        case .png: .png
        }
    }
}
