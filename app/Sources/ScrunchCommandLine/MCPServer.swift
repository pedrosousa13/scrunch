import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// The MCP server (#146), `scrunch mcp`: a Model Context Protocol server for AI agents, over
/// standard input and output only, with no network listener. Each line in is one JSON-RPC 2.0
/// message, and each answer is one line out. Its tools go through the same local interface as
/// the scrunch command, as requests from an agent, which the app answers only while "Allow AI
/// agents (MCP)" is on.
public struct MCPServer: Sendable {
    /// The protocol versions this server speaks, newest first. A client that asks for another
    /// gets the newest, and may disconnect. Not 2025-03-26: it asks for JSON-RPC batches, which
    /// the server does not take.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]

    private let connection: any ShrinkServiceConnection
    private let currentDirectory: URL
    private let cleanup: RunCleanup

    /// - Parameters:
    ///   - currentDirectory: what a relative path is relative to.
    ///   - cleanup: where a run keeps its new files and backups until they are results, for
    ///     the signal handler.
    public init(connection: any ShrinkServiceConnection, currentDirectory: URL, cleanup: RunCleanup = .shared) {
        self.connection = connection
        self.currentDirectory = currentDirectory
        self.cleanup = cleanup
    }

    /// Answers each line of `input` on `output`, one at a time, until `input` ends: `scrunch mcp`
    /// on its standard input and output, through `serve(lines:write:)`.
    public func serve(input: FileHandle, output: FileHandle) async {
        await serve(lines: input.bytes.lines) { try output.write(contentsOf: Data($0.utf8)) }
    }

    /// Answers each of `lines` with `write`, one at a time, until `lines` ends: each answer is one
    /// line ending in "\n", and a notification gets none. Reads and writes only through these
    /// two, so it opens no socket. An error from either ends serving: the client is gone.
    public func serve<Lines: AsyncSequence>(lines: Lines, write: (String) throws -> Void) async
    where Lines.Element == String {
        do {
            for try await line in lines {
                guard let answer = await respond(to: line) else { continue }
                try write(answer + "\n")
            }
        } catch {
            // Input or output closed: the client is gone.
        }
    }

    /// The answer to one line from the client, as one line; nil for a notification, or for a
    /// response, which get none.
    public func respond(to line: String) async -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
            return Self.line(Self.error(id: NSNull(), code: -32700, "Parse error"))
        }
        let object = message as? [String: Any]
        // A response, to a request this server never sends.
        if let object, object["method"] == nil, object["id"] != nil, object["result"] != nil || object["error"] != nil {
            return nil
        }
        // MCP takes a string or a number as a request's id, never null.
        guard let request = object, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
            request["id"].map({ $0 is String || $0 is NSNumber }) ?? true
        else {
            let id = object?["id"].flatMap { $0 is String || $0 is NSNumber ? $0 : nil } ?? NSNull()
            return Self.line(Self.error(id: id, code: -32600, "Invalid Request"))
        }
        // A notification has no id, and gets no answer.
        guard let id = request["id"] else { return nil }
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return Self.line(Self.result(id: id, [
                "protocolVersion": Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "scrunch", "version": Self.version],
            ]))
        case "ping":
            return Self.line(Self.result(id: id, [:]))
        case "tools/list":
            return Self.line(Self.result(id: id, ["tools": MCPTools.list]))
        case "tools/call":
            guard let name = params["name"] as? String, let tool = MCPTools.Tool(rawValue: name) else {
                return Self.line(Self.error(id: id, code: -32602, "Unknown tool: \(params["name"] ?? "")"))
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return Self.line(Self.result(id: id, await call(tool, arguments)))
        default:
            return Self.line(Self.error(id: id, code: -32601, "Method not found: \(method)"))
        }
    }

    /// A tool's result: its text, and whether it is an error. The app is asked for its settings
    /// first, so a tool does nothing, not even open a file, while AI agents are off; the app also
    /// refuses each request from an agent then.
    private func call(_ tool: MCPTools.Tool, _ arguments: [String: Any]) async -> [String: Any] {
        let settings: SettingsResponse.Settings
        do {
            let response = try await connection.settings()
            guard let given = response.settings else {
                return Self.toolResult(response.error ?? LocalInterface.agentsOff, isError: true)
            }
            settings = given
        } catch {
            let message = ShrinkServiceFailure.message(of: error)
            return Self.toolResult(message == XPCShrinkServiceConnection.noBroker ? Self.noBroker : message, isError: true)
        }
        if tool == .getSettings { return Self.toolResult(Self.json(settings)) }
        let shrink: CommandLineArguments.Shrink
        switch Self.request(for: tool, arguments: arguments) {
        case let .success(arguments): shrink = arguments
        case let .failure(error): return Self.toolResult(error.message, isError: true)
        }
        let response = await CommandLineTool.shrink(
            shrink, client: .agent, currentDirectory: currentDirectory, connection: connection, cleanup: cleanup
        )
        if let error = response.error { return Self.toolResult(error, isError: true) }
        return Self.toolResult(Self.json(response))
    }

    /// No broker: the command line is off, so the MCP server cannot reach Scrunch either.
    static let noBroker = XPCShrinkServiceConnection.noBroker.replacingOccurrences(
        of: "\"Allow the scrunch command\"", with: "\"Allow the scrunch command\" and \"Allow AI agents (MCP)\""
    )

    /// The arguments of `tool` as the scrunch command's: what to ask the app for.
    private static func request(
        for tool: MCPTools.Tool, arguments: [String: Any]
    ) -> Result<CommandLineArguments.Shrink, CommandLineArguments.UsageError> {
        guard let files = arguments["files"] as? [String], !files.isEmpty else {
            return .failure(.init(message: "files must be a list of one or more paths"))
        }
        var preset: QualityPreset?
        if let value = arguments["preset"] {
            guard let name = value as? String, let given = QualityPreset(rawValue: name) else {
                return .failure(.init(message: "unknown preset: \(value) (\(MCPTools.either(QualityPreset.allCases)))"))
            }
            preset = given
        }
        let output = arguments["output"] as? String
        guard arguments["output"] == nil || output != nil else { return .failure(.init(message: "output must be a path")) }
        var shrink = CommandLineArguments.Shrink(files: files, preset: preset, output: output, force: arguments["force"] as? Bool ?? false)
        switch tool {
        case .convert:
            guard let value = arguments["format"] as? String, let format = ShrinkRequest.Format(rawValue: value) else {
                return .failure(.init(message: "format must be \(MCPTools.either(ShrinkRequest.Format.allCases))"))
            }
            shrink.format = format
        case .resize:
            guard let size = arguments["size"] as? Int, (1...100_000).contains(size) else {
                return .failure(.init(message: "size must be a whole number from 1 to 100000"))
            }
            switch arguments["unit"] as? String ?? "pixels" {
            case "pixels": shrink.resize = .longestSide(size)
            case "percent": shrink.resize = .percent(size)
            default: return .failure(.init(message: "unit must be pixels or percent"))
            }
        case .shrink, .getSettings:
            break
        }
        return .success(shrink)
    }

    private static func toolResult(_ text: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    /// `value` as the scrunch command prints JSON: keys sorted, indented, slashes as they are.
    private static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
    }

    /// The command's version, from its Info.plist.
    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(id: Any, code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    /// `message` as one line of JSON, with no line break in it.
    private static func line(_ message: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes]))
        return String(decoding: data ?? Data(), as: UTF8.self)
    }
}

/// The MCP server's tools (#146), as `tools/list` gives them.
enum MCPTools {
    enum Tool: String {
        case shrink
        case convert
        case resize
        case getSettings = "get_settings"
    }

    /// The raw values of `cases`, as "a, b or c".
    static func either<Case: RawRepresentable<String>>(_ cases: [Case]) -> String {
        let names = cases.map(\.rawValue)
        return names.dropLast().joined(separator: ", ") + " or " + (names.last ?? "")
    }

    private static var files: [String: Any] { [
        "type": "array", "items": ["type": "string"], "minItems": 1,
        "description": "The files' paths: absolute, or relative to the folder the server runs in.",
    ] }
    private static var preset: [String: Any] { [
        "type": "string", "enum": QualityPreset.allCases.map(\.rawValue),
        "description": "The quality preset. Default: the preset in Scrunch's settings.",
    ] }
    private static var output: [String: Any] { [
        "type": "string",
        "description": "A folder to write each new file in, under its own name, with \" 2\", \" 3\" and so on when the name is taken. The original is not changed.",
    ] }

    private static func schema(_ properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    static var list: [[String: Any]] { [
        [
            "name": Tool.shrink.rawValue,
            "title": "Shrink files",
            "description": """
                Shrinks PNG, JPEG, HEIC, WebP, AVIF, TIFF and GIF images and WAV, AIFF and FLAC sounds with Scrunch, \
                each in its own format, at Scrunch's settings. Without output, each file is replaced in place, only \
                when the shrunk file is smaller; there is no backup. A file Scrunch already shrank is skipped unless \
                force. Returns each file's status (shrunk, unchanged, skipped or failed), paths and sizes in bytes.
                """,
            "inputSchema": schema([
                "files": files, "preset": preset, "output": output,
                "force": ["type": "boolean", "description": "Shrink files that Scrunch already shrank."],
            ], required: ["files"]),
        ],
        [
            "name": Tool.convert.rawValue,
            "title": "Convert images",
            "description": """
                Converts images to WebP, AVIF, JPEG or PNG with Scrunch, at Scrunch's settings, even when the new \
                file is larger. Each new file is written beside the original, or in output, under the original's \
                name with the format's extension; the original is not changed. A file that cannot be converted, \
                such as a GIF or a sound, is skipped. Returns each file's status (converted, unchanged, skipped or \
                failed), paths and sizes in bytes.
                """,
            "inputSchema": schema([
                "files": files, "preset": preset, "output": output,
                "format": [
                    "type": "string", "enum": ShrinkRequest.Format.allCases.map(\.rawValue), "description": "The new format.",
                ],
            ], required: ["files", "format"]),
        ],
        [
            "name": Tool.resize.rawValue,
            "title": "Resize images",
            "description": """
                Resizes images with Scrunch so their longest side is size pixels, or to size percent of their \
                width and height, optimized in their own format at Scrunch's settings. An image is never made \
                larger: one already at or under the size is skipped. Without output, each image is replaced in \
                place; there is no backup. Returns each file's status (resized, skipped or failed), paths and \
                sizes in bytes.
                """,
            "inputSchema": schema([
                "files": files, "preset": preset, "output": output,
                "size": ["type": "integer", "minimum": 1, "maximum": 100_000, "description": "The size, in unit."],
                "unit": [
                    "type": "string", "enum": ["pixels", "percent"],
                    "description": "pixels: the longest side; percent: a share of the width and height. Default: pixels.",
                ],
            ], required: ["files", "size"]),
        ],
        [
            "name": Tool.getSettings.rawValue,
            "title": "Get Scrunch's settings",
            "description": "Returns the Scrunch settings that apply to the other tools. Read only.",
            "inputSchema": schema([:], required: []),
            "annotations": ["readOnlyHint": true],
        ],
    ] }
}
