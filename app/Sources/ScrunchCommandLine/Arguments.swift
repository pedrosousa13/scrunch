import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// The scrunch command's arguments (#141), read with no side effect.
public enum CommandLineArguments {
    public enum Command: Equatable, Sendable {
        case help
        case shrink(Shrink)
        /// `scrunch mcp` (#146): the MCP server, over standard input and output.
        case mcp
        /// `scrunch restore <file>...` (#256): put back the newest backup of each file.
        case restore([String])
    }

    /// Shrink `files` at `preset` (nil: Settings' preset), in place or into the `output` folder.
    public struct Shrink: Equatable, Sendable {
        public var files: [String]
        public var preset: QualityPreset?
        public var output: String?
        public var force: Bool
        /// The MCP server's convert (#146): each image as a new file in this format.
        public var format: ShrinkRequest.Format?
        /// The MCP server's resize (#146).
        public var resize: ShrinkRequest.Resize?

        public init(
            files: [String], preset: QualityPreset?, output: String?, force: Bool, format: ShrinkRequest.Format? = nil,
            resize: ShrinkRequest.Resize? = nil
        ) {
            self.files = files
            self.preset = preset
            self.output = output
            self.force = force
            self.format = format
            self.resize = resize
        }
    }

    public struct UsageError: Error, Equatable, Sendable {
        public let message: String
    }

    public static let help = """
        Usage: scrunch [options] <file>...
               scrunch restore <file>...
               scrunch mcp

        Shrinks PNG, JPEG, HEIC, WebP, AVIF, TIFF and GIF images and WAV, AIFF and FLAC sounds
        with the Scrunch app, which must be running, with "Allow the scrunch command" on in its
        Settings > Advanced. Scrunch's settings apply, as for a file dropped on its menu bar
        icon, except where an option below says otherwise: the preset's output format, and
        "Keep file dates and tags". A file saved in another format gets that format's
        extension. A file Scrunch already shrank is skipped unless --force, whatever "Skip files
        Scrunch already shrank" says. Every file shrunk shows in Scrunch's History.

        Prints one JSON object: "files" lists each file given, in order, with its "status"
        (shrunk, unchanged, skipped or failed), its "input" path and "inputSize" in bytes, and,
        when it shrank, its "output" path and "outputSize", and its "format", the new extension,
        when it is in another format; otherwise a "reason". An "error" says why nothing could be
        done. Exits 1 when a file failed or Scrunch could not be
        reached, 2 when the arguments are wrong, and 0 otherwise.

        Options:
          -p, --preset <name>    lossless, balanced or smallest. Default: the preset in Settings.
          -o, --output <folder>  Write each shrunk file as a new file in this folder, under its
                                 own name, with " 2", " 3" and so on when the name is taken. The
                                 original is not changed. A file that does not shrink is not
                                 written there.
                                 Default: replace the original, in place, only when the shrunk
                                 file is smaller. It is written to a new hidden file beside the
                                 original first, then renamed over it, so a run that fails
                                 leaves the original as it was. It keeps the original's
                                 permissions and Finder tags. The original is backed up first,
                                 in ~/Library/Application Support/Scrunch/CommandBackups/
                                 <application group>, a folder per Scrunch build, for scrunch
                                 restore. In another format, the shrunk file goes beside the
                                 original under the new extension, never over a file, and the
                                 original is removed.
          -f, --force            Shrink files that Scrunch already shrank, which are skipped
                                 otherwise.
          -h, --help             Show this help.

        scrunch restore puts back the original of each file shrunk in place, from its newest
        backup, without the app. When the file is as scrunch left it, the original takes its
        place, under its own name; otherwise the original is written beside it as a new file,
        and the file stays as it is. The backup is then deleted. Prints one JSON object: "files"
        lists each file given with its "status" (restored, restoredAsNewFile or failed), its
        "input" path, and the "output" path of the original, or a "reason". A file restored after
        a format change whose new file could not be removed also has a "reason", as a warning.
        Exits 1 when a file failed, 2 when the arguments are wrong, and 0 otherwise. Backups that
        Scrunch's History no longer uses are deleted at each run. To shrink a file named restore,
        give it after --.

        scrunch mcp runs an MCP server for AI agents over standard input and output, with no
        network. Its tools shrink, convert and resize files and read Scrunch's settings, only
        while "Allow AI agents (MCP)" is on in Scrunch's Settings > Advanced. To shrink a file
        named mcp, give it after --.
        """

    public static func parse(_ arguments: [String]) -> Result<Command, UsageError> {
        var shrink = Shrink(files: [], preset: nil, output: nil, force: false)
        var presetGiven = false
        var remaining = arguments[...]
        // Help wins, wherever it is, even next to a wrong argument.
        if arguments.prefix(while: { $0 != "--" }).contains(where: { $0 == "-h" || $0 == "--help" }) {
            return .success(.help)
        }
        if arguments.first == "mcp" {
            return arguments.count == 1 ? .success(.mcp) : .failure(UsageError(message: "mcp takes no arguments"))
        }
        if arguments.first == "restore" { return parseRestore(arguments.dropFirst()) }
        while let argument = remaining.popFirst() {
            if argument == "--" {
                shrink.files += remaining
                break
            }
            guard argument.hasPrefix("-"), argument != "-" else {
                shrink.files.append(argument)
                continue
            }
            let (name, attached) = split(argument)
            switch name {
            case "-f", "--force":
                shrink.force = true
            case "-p", "--preset":
                guard !presetGiven else { return .failure(UsageError(message: "--preset given more than once")) }
                guard let value = attached ?? remaining.popFirst() else {
                    return .failure(UsageError(message: "--preset needs a value"))
                }
                guard let preset = QualityPreset(rawValue: value) else {
                    return .failure(UsageError(message: "unknown preset: \(value) (lossless, balanced or smallest)"))
                }
                shrink.preset = preset
                presetGiven = true
            case "-o", "--output":
                guard shrink.output == nil else {
                    return .failure(UsageError(message: "--output given more than once"))
                }
                guard let value = attached ?? remaining.popFirst() else {
                    return .failure(UsageError(message: "--output needs a value"))
                }
                shrink.output = value
            default:
                return .failure(UsageError(message: "unknown option: \(name)"))
            }
        }
        guard !shrink.files.isEmpty else { return .failure(UsageError(message: "no files given")) }
        return .success(.shrink(shrink))
    }

    /// The files of `scrunch restore`: no option but `--`, after which every argument is a file.
    private static func parseRestore(_ arguments: ArraySlice<String>) -> Result<Command, UsageError> {
        var files: [String] = []
        var remaining = arguments
        while let argument = remaining.popFirst() {
            if argument == "--" {
                files += remaining
                break
            }
            guard argument.hasPrefix("-"), argument != "-" else {
                files.append(argument)
                continue
            }
            return .failure(UsageError(message: "unknown option for restore: \(split(argument).0)"))
        }
        guard !files.isEmpty else { return .failure(UsageError(message: "no files given")) }
        return .success(.restore(files))
    }

    /// `--name=value` as its name and value; any other argument as itself, with no value.
    private static func split(_ argument: String) -> (String, String?) {
        guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return (argument, nil) }
        return (String(argument[..<equals]), String(argument[argument.index(after: equals)...]))
    }
}
