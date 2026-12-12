import Foundation
import ScrunchServiceProtocol

/// The MCP server (#146), `scrunch mcp`: a Model Context Protocol server for AI agents, over
/// standard input and output only, with no network listener. Each line in is one JSON-RPC 2.0
/// message, and each answer is one line out. Its tools go through the same local interface as
/// the scrunch command, as requests from an agent, which the app answers only while "Allow AI
/// agents (MCP)" is on.
public struct MCPServer: Sendable {
    /// The protocol versions this server speaks, newest first. A client that asks for another
    /// gets the newest, and may disconnect.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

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

    /// The answer to one line from the client, as one line; nil for a notification, which gets
    /// none.
    public func respond(to line: String) async -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
            return Self.line(Self.error(id: NSNull(), code: -32700, "Parse error"))
        }
        guard let request = message as? [String: Any], request["jsonrpc"] as? String == "2.0",
            let method = request["method"] as? String
        else {
            let id = (message as? [String: Any])?["id"] ?? NSNull()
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
        default:
            return Self.line(Self.error(id: id, code: -32601, "Method not found: \(method)"))
        }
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
