import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// Answers a `ShrinkRequest` that came over the local interface (#141), whatever carried it: the
/// XPC service (`LocalInterface`) in the app, a test without it.
public protocol ShrinkRequestHandling: Sendable {
    /// Shrinks each file of `request`, whose handles are in `handles`, and says what happened to
    /// each, in order.
    func handle(_ request: ShrinkRequest, handles: [FileHandle]) async -> ShrinkResponse
    /// The settings, for the MCP server (#146), or why they are not given.
    func settings() async -> SettingsResponse
    /// The ids of the scrunch command's backups that History still uses (#256), for the command
    /// to prune the others.
    func backupsInUse() async -> Set<UUID>
}

/// Shrinks the files of a request with the drop's shrink (`DroppedFileShrinker`), queued behind
/// any drop, at Settings' options but for the request's preset. A request that accepts a format
/// change, the scrunch command's, takes the preset's output format, as a drop does (#256), and the
/// answer says each result's format, for the command to name the file; any other keeps each
/// file's format.
/// Settings' output folder does not apply: the caller chose where each file goes when it opened
/// the handles. A request from an AI agent (#146), and a request for the settings, is answered
/// only while "Allow AI agents (MCP)" is on (`AgentsSetting`); a convert or resize only when it
/// is also from an agent.
public struct ShrinkRequestHandler: ShrinkRequestHandling {
    private let shrinker: DroppedFileShrinker
    private let allowsAgents: @Sendable () -> Bool
    private let options: @Sendable () -> DroppedFileShrinker.Options
    private let outputFormat: (@Sendable (QualityPreset) -> OutputFormat)?
    private let commandLineBackups: @Sendable () async -> Set<UUID>

    /// - Parameters:
    ///   - allowsAgents: whether "Allow AI agents (MCP)" is on, read for each request;
    ///     `AgentsSetting.isOn` in the app.
    ///   - outputFormat: the output format of a preset (#159), for a request with a preset of its
    ///     own; `Settings.outputFormat(for:)` in the app. Nil: the options' format, for any
    ///     preset.
    ///   - commandLineBackups: the scrunch command's backups that History still uses (#256);
    ///     `HistoryStore.commandLineBackups()` in the app.
    ///   - options: the options of a drop, read for each request;
    ///     `DroppedFileShrinker.Options(settings:alwaysInPlace:)` in the app.
    public init(
        shrinker: DroppedFileShrinker, allowsAgents: @escaping @Sendable () -> Bool,
        outputFormat: (@Sendable (QualityPreset) -> OutputFormat)? = nil,
        commandLineBackups: @escaping @Sendable () async -> Set<UUID> = { [] },
        options: @escaping @Sendable () -> DroppedFileShrinker.Options
    ) {
        self.shrinker = shrinker
        self.allowsAgents = allowsAgents
        self.outputFormat = outputFormat
        self.commandLineBackups = commandLineBackups
        self.options = options
    }

    public func backupsInUse() async -> Set<UUID> {
        await commandLineBackups()
    }

    /// The options' preset, metadata policy, Maximum size and "Shrink HDR images": what applies
    /// to a file sent over the local interface.
    public func settings() async -> SettingsResponse {
        guard allowsAgents() else { return SettingsResponse(error: LocalInterface.agentsOff) }
        let options = options()
        return SettingsResponse(settings: SettingsResponse.Settings(
            preset: options.quality, maximumSize: options.maximumSize?.longestSide,
            removeLocation: options.metadata.removeLocation, keepOtherMetadata: options.metadata.keepOther,
            shrinkHDRImages: options.encoders.shrinkHDR
        ))
    }

    public func handle(_ request: ShrinkRequest, handles: [FileHandle]) async -> ShrinkResponse {
        // Convert and resize are for the MCP server only (#146), so the switch gates them too.
        let convertsOrResizes = request.format != nil || request.resize != nil
        if convertsOrResizes, request.client != .agent { return ShrinkResponse(error: LocalInterface.agentsOnly) }
        if request.client == .agent, !allowsAgents() { return ShrinkResponse(error: LocalInterface.agentsOff) }
        var options = options()
        if let preset = request.preset {
            options.quality = preset
            if let outputFormat { options.outputFormat = outputFormat(preset) }
        }
        // Only a caller that names the new file from its format, the scrunch command, gets
        // another format (#256).
        let takesNewFormat = request.client == nil && request.acceptsFormatChange == true
        if !takesNewFormat { options.outputFormat = .sameAsOriginal }
        // A handle takes no dates or tags from the app (`DroppedFileShrinker.write`): the command
        // copies them itself, when the setting is on.
        let keepsFileDatesAndTags = options.keepFileAttributes
        options.keepFileAttributes = false
        var results = [ShrinkFileResult](repeating: .failed("no file handle for this file"), count: request.files.count)
        let open = request.files.enumerated().compactMap { index, file -> (Int, DroppedFileShrinker.OpenFile)? in
            guard handles.indices.contains(file.input), handles.indices.contains(file.output) else { return nil }
            // Writing into the file being read would damage it when a run fails partway.
            guard file.input != file.output else {
                results[index] = .failed("the output is the input; give a new file for the result")
                return nil
            }
            var commandLine: HistoryEntry.CommandLineBackup?
            if request.client == nil, let backup = file.backup, let path = file.path {
                commandLine = HistoryEntry.CommandLineBackup(id: backup, path: path)
            }
            return (
                index, DroppedFileShrinker.OpenFile(
                    input: handles[file.input], output: handles[file.output], takesNewFormat: takesNewFormat,
                    commandLine: commandLine
                )
            )
        }
        if request.format != nil || request.resize != nil {
            for (index, result) in await convertOrResize(open.map(\.1), request, options) {
                results[open[index].0] = result
            }
            return ShrinkResponse(files: results, keepsFileDatesAndTags: keepsFileDatesAndTags)
        }
        let outcomes = await shrinker.enqueue(open.map(\.1), options: options).value
        for ((index, file), outcome) in zip(open, outcomes) {
            results[index] = Self.result(of: outcome, input: file.input)
        }
        return ShrinkResponse(files: results, keepsFileDatesAndTags: keepsFileDatesAndTags)
    }

    /// Converts or resizes `files` (#146) as Convert Files and Resize Images do (#142): each
    /// file's bytes go through the Shortcuts actions' run
    /// (`DroppedFileShrinker.enqueue(_:options:)`), and each new file is written into its output.
    /// Images only; one the action does not take is skipped, with the reason. The result of each
    /// file, by its index in `files`.
    private func convertOrResize(
        _ files: [DroppedFileShrinker.OpenFile], _ request: ShrinkRequest, _ options: DroppedFileShrinker.Options
    ) async -> [Int: ShrinkFileResult] {
        var options = options
        if let format = request.format {
            options.outputFormat = OutputFormat(format)
            options.keepsLargerConversion = true
        }
        options.resize = request.resize.map(ResizeSize.init)
        var results: [Int: ShrinkFileResult] = [:]
        var read: [(index: Int, data: Data)] = []
        for (index, file) in files.enumerated() {
            if let data = Self.bytes(of: file.input) {
                read.append((index, data))
            } else {
                results[index] = .skipped("the file could not be read")
            }
        }
        let returned = await shrinker.enqueue(read.map(\.data), options: options).value
        for ((index, data), outcome) in zip(read, returned) {
            switch outcome {
            case let .file(new):
                do {
                    try DroppedFileShrinker.write(new.data, into: files[index])
                    let status: ShrinkFileResult.Status = request.format == nil ? .resized : .converted
                    results[index] = ShrinkFileResult(status: status, inputSize: data.count, outputSize: new.data.count)
                } catch {
                    results[index] = .failed("could not write the new file")
                }
            case let .unchanged(outcome):
                results[index] = Self.result(of: outcome, input: files[index].input)
            case let .refused(refusal):
                results[index] = .skipped(refusal.text, inputSize: data.count)
            }
        }
        return results
    }

    /// The bytes of an open regular file, at most `CopiedFile.maximumSize`; nil when it is not one.
    private static func bytes(of handle: FileHandle) -> Data? {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size <= CopiedFile.maximumSize, (try? handle.seek(toOffset: 0)) != nil
        else { return nil }
        return try? handle.readToEnd() ?? Data()
    }

    /// One file's outcome as the caller reads it.
    static func result(of outcome: ClipboardOutcome, input: FileHandle) -> ShrinkFileResult {
        switch outcome {
        case let .replaced(before, after, _, _, formats):
            var result = ShrinkFileResult.shrunk(inputSize: before, outputSize: after)
            result.format = formats?.to.fileExtension
            return result
        case let .unchanged(size, reason):
            return .unchanged(reason.text, inputSize: size)
        case let .skipped(reason):
            var info = stat()
            let size = fstat(input.fileDescriptor, &info) == 0 ? Int(info.st_size) : nil
            return .skipped(reason == .fileNotAvailable ? "the file could not be read" : reason.summary, inputSize: size)
        case let .failed(reason):
            return .failed(reason)
        // Never for a file: only a clipboard run or the user's Cancel ends so.
        case .filesReplaced, .hdrMetadataRemoved, .hdrFlattened, .noImage, .cancelled, .filesCancelled,
            .clipboardChanged, .accessDenied:
            return .failed(outcome.summary)
        }
    }
}

extension OutputFormat {
    /// The output format of a request's format (#146).
    init(_ format: ShrinkRequest.Format) {
        switch format {
        case .webp: self = .webp
        case .avif: self = .avif
        case .jpeg: self = .jpeg
        case .png: self = .png
        }
    }
}

extension ResizeSize {
    /// The size of a request's resize (#146).
    init(_ resize: ShrinkRequest.Resize) {
        switch resize {
        case let .longestSide(side): self = .longestSide(side)
        case let .percent(percent): self = .percent(percent)
        }
    }
}

extension UnchangedReason {
    /// Why a file was left as it was, for the caller of the local interface.
    var text: String {
        switch self {
        case .alreadyOptimal: "already optimal"
        case .outOfTime: "ran out of time"
        case .encodeFailed: "could not encode a smaller file"
        case .hdr, .hdrShrunk, .hdrFlattened: "HDR image"
        case .animated: "animated image"
        case .multiPage: "multi-page image"
        case .hasAttachment: Self.attachmentText
        }
    }
}
