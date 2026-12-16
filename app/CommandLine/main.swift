import Foundation
import ScrunchCommandLine
import ScrunchServiceProtocol

// The scrunch command (#141), in Scrunch.app/Contents/Helpers. Homebrew's cask links it onto the
// PATH; Settings > Advanced shows where it is. Its Info.plist, in the binary, names the build's
// application group, so the Debug command reaches the Debug app, and the code signatures the
// broker and the app must have before they get a file (#263).
guard let group = LocalInterface.appGroup(),
    let brokerRequirement = Bundle.main.object(forInfoDictionaryKey: LocalInterface.brokerRequirementKey) as? String,
    let appRequirement = Bundle.main.object(forInfoDictionaryKey: LocalInterface.appRequirementKey) as? String
else {
    let response = ShrinkResponse(error: "this scrunch has no application group or code signing requirements; use the one in Scrunch.app")
    FileHandle.standardOutput.write(response.json() + Data("\n".utf8))
    exit(1)
}
let name = LocalInterface.callerServiceName(appGroup: group)
// Ctrl-C or kill while the app works: the new files go, with the backups of the files not yet
// done, and the exit status is the usual one, 128 plus the signal. Dispatch runs the handler on
// a queue, outside the signal.
let signals = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
        RunCleanup.shared.removeAll()
        exit(128 + number)
    }
    source.resume()
    return source
}
let arguments = Array(CommandLine.arguments.dropFirst())
let currentDirectory = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
let connection = XPCShrinkServiceConnection(brokerRequirement: brokerRequirement, appRequirement: appRequirement) {
    NSXPCConnection(machServiceName: name)
}
// scrunch mcp (#146): the MCP server, until the client closes standard input.
if case .success(.mcp) = CommandLineArguments.parse(arguments) {
    await MCPServer(connection: connection, currentDirectory: currentDirectory)
        .serve(input: .standardInput, output: .standardOutput)
    withExtendedLifetime(signals) {}
    exit(0)
}
// The command's own backups (#256), outside the app's sandbox and the group container.
let backups = CommandBackupStore(directory: CommandBackupStore.directory(appGroup: group))
let output = await CommandLineTool.run(
    arguments, currentDirectory: currentDirectory, connection: connection, backups: backups
)
FileHandle.standardOutput.write(Data(output.standardOutput.utf8))
withExtendedLifetime(signals) {}
exit(output.status)
