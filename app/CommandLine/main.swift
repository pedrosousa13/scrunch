import Foundation
import ScrunchCommandLine
import ScrunchServiceProtocol

// The scrunch command (#141), in Scrunch.app/Contents/Helpers. Homebrew's cask links it onto the
// PATH; Settings > Advanced shows where it is. Its Info.plist, in the binary, names the build's
// application group, so the Debug command reaches the Debug app.
guard let group = LocalInterface.appGroup() else {
    let response = ShrinkResponse(error: "this scrunch has no application group; use the one in Scrunch.app")
    FileHandle.standardOutput.write(response.json() + Data("\n".utf8))
    exit(1)
}
let name = LocalInterface.callerServiceName(appGroup: group)
let output = await CommandLineTool.run(
    Array(CommandLine.arguments.dropFirst()),
    currentDirectory: URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory),
    connection: XPCShrinkServiceConnection { NSXPCConnection(machServiceName: name) }
)
FileHandle.standardOutput.write(Data(output.standardOutput.utf8))
exit(output.status)
