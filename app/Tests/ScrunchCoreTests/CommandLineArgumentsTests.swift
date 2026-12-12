import ScrunchCommandLine
import ScrunchDecoderProtocol
import Testing

/// The scrunch command's arguments (#141): file paths, a preset, an output folder and the force
/// option.
@Suite struct CommandLineArgumentsTests {
    private func shrink(_ arguments: [String]) -> CommandLineArguments.Shrink? {
        guard case let .success(.shrink(shrink)) = CommandLineArguments.parse(arguments) else { return nil }
        return shrink
    }

    private func usageError(_ arguments: [String]) -> String? {
        guard case let .failure(error) = CommandLineArguments.parse(arguments) else { return nil }
        return error.message
    }

    @Test func filesAloneShrinkInPlaceAtTheSettingsPreset() {
        #expect(shrink(["a.png", "b.jpg"]) == .init(files: ["a.png", "b.jpg"], preset: nil, output: nil, force: false))
    }

    @Test func eachOptionIsRead() {
        #expect(
            shrink(["--preset", "smallest", "--output", "out", "--force", "a.png"])
                == .init(files: ["a.png"], preset: .smallest, output: "out", force: true)
        )
    }

    @Test func optionsTakeTheirValueAfterAnEqualsSignOrAShortName() {
        #expect(shrink(["--preset=lossless", "-o", "out", "a.png"]) == .init(files: ["a.png"], preset: .lossless, output: "out", force: false))
        #expect(shrink(["a.png", "--output=out", "-f"]) == .init(files: ["a.png"], preset: nil, output: "out", force: true))
    }

    @Test func everyPresetIsAccepted() {
        for preset in QualityPreset.allCases {
            #expect(shrink(["--preset", preset.rawValue, "a.png"])?.preset == preset)
        }
    }

    @Test func afterADoubleDashEverythingIsAFile() {
        #expect(shrink(["--", "--force", "-a.png"]) == .init(files: ["--force", "-a.png"], preset: nil, output: nil, force: false))
    }

    @Test func helpWinsOverEverythingElse() {
        #expect(CommandLineArguments.parse(["--help"]) == .success(.help))
        #expect(CommandLineArguments.parse(["a.png", "-h", "--unknown"]) == .success(.help))
    }

    @Test func noArgumentsAsksForFiles() {
        #expect(usageError([]) == "no files given")
        #expect(usageError(["--force"]) == "no files given")
    }

    @Test func anUnknownOptionIsAnError() {
        #expect(usageError(["--fast", "a.png"]) == "unknown option: --fast")
    }

    @Test func anOptionWithoutItsValueIsAnError() {
        #expect(usageError(["a.png", "--preset"]) == "--preset needs a value")
        #expect(usageError(["a.png", "--output"]) == "--output needs a value")
    }

    @Test func anUnknownPresetIsAnError() {
        #expect(usageError(["--preset", "tiny", "a.png"]) == "unknown preset: tiny (lossless, balanced or smallest)")
    }

    @Test func anOptionGivenTwiceIsAnError() {
        #expect(usageError(["--preset", "smallest", "--preset", "balanced", "a.png"]) == "--preset given more than once")
        #expect(usageError(["-o", "a", "--output", "b", "a.png"]) == "--output given more than once")
    }

    /// `scrunch mcp` (#146) runs the MCP server; a file named mcp still shrinks after `--`.
    @Test func mcpAloneRunsTheMCPServer() {
        #expect(CommandLineArguments.parse(["mcp"]) == .success(.mcp))
        #expect(shrink(["--", "mcp"]) == .init(files: ["mcp"], preset: nil, output: nil, force: false))
        #expect(usageError(["mcp", "a.png"]) == "mcp takes no arguments")
    }

    @Test func theHelpDocumentsEveryOption() {
        let help = CommandLineArguments.help
        for text in ["--preset", "lossless", "balanced", "smallest", "--output", "--force", "--help", "JSON", "mcp"] {
            #expect(help.contains(text), "help does not mention \(text)")
        }
    }
}
