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
    private let newFiles: NewFiles

    /// - Parameters:
    ///   - currentDirectory: what a relative path is relative to.
    ///   - newFiles: where a run keeps its new files until they are results, for the signal
    ///     handler.
    public init(connection: any ShrinkServiceConnection, currentDirectory: URL, newFiles: NewFiles = .shared) {
        self.connection = connection
        self.currentDirectory = currentDirectory
        self.newFiles = newFiles
    }

    /// Answers each line of `input` on `output`, one at a time, until `input` ends. Opens no
    /// socket: the client runs `scrunch mcp` and talks to it over its standard input and output.
    public func serve(input: FileHandle, output: FileHandle) async {
        do {
            for try await line in input.bytes.lines {
                guard let answer = await respond(to: line) else { continue }
                try output.write(contentsOf: Data((answer + "\n").utf8))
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
            guard let name = params["name"] as? String, MCPTools.names.contains(name) else {
                return Self.line(Self.error(id: id, code: -32602, "Unknown tool: \(params["name"] ?? "")"))
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return Self.line(Self.result(id: id, await call(name, arguments)))
        default:
            return Self.line(Self.error(id: id, code: -32601, "Method not found: \(method)"))
        }
    }

    /// A tool's result: its text, and whether it is an error. The app is asked for its settings
    /// first, so a tool does nothing, not even open a file, while AI agents are off; the app also
    /// refuses each request from an agent then.
    private func call(_ name: String, _ arguments: [String: Any]) async -> [String: Any] {
        let settings: SettingsResponse.Settings
        do {
            let response = try await connection.settings()
            guard let given = response.settings else { return Self.toolError(response.error ?? LocalInterface.agentsOff) }
            settings = given
        } catch {
            let message = (error as? ShrinkServiceFailure)?.message ?? "\(error)"
            return Self.toolError(message == XPCShrinkServiceConnection.noBroker ? Self.noBroker : message)
        }
        switch name {
        case "get_settings":
            return Self.toolResult(Self.json(settings))
        default:
            let shrink: CommandLineArguments.Shrink
            switch Self.shrink(name, arguments) {
            case let .success(arguments): shrink = arguments
            case let .failure(error): return Self.toolError(error.message)
            }
            let response = await CommandLineTool.shrink(
                shrink, client: .agent, currentDirectory: currentDirectory, connection: connection, newFiles: newFiles
            )
            if let error = response.error { return Self.toolError(error) }
            return Self.toolResult(Self.json(response))
        }
    }

    /// No broker: the command line is off, so the MCP server cannot reach Scrunch either.
    static let noBroker = "Scrunch cannot be reached; turn on \"Allow the scrunch command\" and \"Allow AI agents (MCP)\" in Scrunch's Settings > Advanced, and allow Scrunch in System Settings > General > Login Items if it is off there"

    /// The arguments of the tool `name` as the scrunch command's.
    private static func shrink(
        _ name: String, _ arguments: [String: Any]
    ) -> Result<CommandLineArguments.Shrink, CommandLineArguments.UsageError> {
        guard let files = arguments["files"] as? [String], !files.isEmpty else {
            return .failure(.init(message: "files must be a list of one or more paths"))
        }
        var preset: QualityPreset?
        if let value = arguments["preset"] {
            guard let name = value as? String, let given = QualityPreset(rawValue: name) else {
                return .failure(.init(message: "unknown preset: \(value) (lossless, balanced or smallest)"))
            }
            preset = given
        }
        let output = arguments["output"] as? String
        guard arguments["output"] == nil || output != nil else { return .failure(.init(message: "output must be a path")) }
        var shrink = CommandLineArguments.Shrink(files: files, preset: preset, output: output, force: arguments["force"] as? Bool ?? false)
        switch name {
        case "convert":
            guard let value = arguments["format"] as? String, let format = ShrinkRequest.Format(rawValue: value) else {
                return .failure(.init(message: "format must be webp, avif, jpeg or png"))
            }
            shrink.format = format
        case "resize":
            guard let size = arguments["size"] as? Int, (1...100_000).contains(size) else {
                return .failure(.init(message: "size must be a whole number from 1 to 100000"))
            }
            switch arguments["unit"] as? String ?? "pixels" {
            case "pixels": shrink.resize = .longestSide(size)
            case "percent": shrink.resize = .percent(size)
            default: return .failure(.init(message: "unit must be pixels or percent"))
            }
        default:
            break
        }
        return .success(shrink)
    }

    private static func toolResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": false]
    }

    private static func toolError(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": true]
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
    static let names: Set = ["shrink", "convert", "resize", "get_settings"]

    private static var files: [String: Any] { [
        "type": "array", "items": ["type": "string"], "minItems": 1,
        "description": "The files' paths: absolute, or relative to the folder the server runs in.",
    ] }
    private static var preset: [String: Any] { [
        "type": "string", "enum": ["lossless", "balanced", "smallest"],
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
            "name": "shrink",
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
            "name": "convert",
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
                "format": ["type": "string", "enum": ["webp", "avif", "jpeg", "png"], "description": "The new format."],
            ], required: ["files", "format"]),
        ],
        [
            "name": "resize",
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
            "name": "get_settings",
            "title": "Get Scrunch's settings",
            "description": "Returns the Scrunch settings that apply to the other tools. Read only.",
            "inputSchema": schema([:], required: []),
            "annotations": ["readOnlyHint": true],
        ],
    ] }
}
