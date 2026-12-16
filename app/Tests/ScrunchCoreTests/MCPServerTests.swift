import Foundation
import ScrunchCommandLine
import ScrunchServiceProtocol
import Synchronization
import Testing

/// The MCP server, `scrunch mcp` (#146): JSON-RPC lines in, JSON-RPC lines out, with the app
/// behind a fake connection.
@Suite struct MCPServerTests {
    /// Stands in for the app, with AI agents on or off in its Settings: answers a request from an
    /// agent with `answer` while they are on, and with the error that names the setting while
    /// they are off. Keeps each request it got.
    private final class FakeConnection: ShrinkServiceConnection, @unchecked Sendable {
        static let settings = SettingsResponse.Settings(
            preset: .balanced, maximumSize: 2048, removeLocation: true, keepOtherMetadata: false, shrinkHDRImages: true
        )
        private let agents: Bool
        private let answer: @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse
        let requests = Mutex<[ShrinkRequest]>([])

        init(agents: Bool, _ answer: @escaping @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse) {
            self.agents = agents
            self.answer = answer
        }

        func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
            requests.withLock { $0.append(request) }
            guard agents || request.client != .agent else { return ShrinkResponse(error: LocalInterface.agentsOff) }
            return try answer(request, handles)
        }

        func settings() async throws -> SettingsResponse {
            agents ? SettingsResponse(settings: Self.settings) : SettingsResponse(error: LocalInterface.agentsOff)
        }

        func backupsInUse() async throws -> Set<UUID> {
            throw ShrinkServiceFailure(message: "the MCP server keeps no backups")
        }
    }

    /// The app as it answers: each file shrinks to `shrunk`, written into its output, while AI
    /// agents are `on` in Settings.
    private static func app(agents on: Bool, shrinkingTo shrunk: Data = Data("tiny".utf8)) -> FakeConnection {
        FakeConnection(agents: on) { request, handles in
            ShrinkResponse(files: try request.files.map { file in
                try handles[file.output].write(contentsOf: shrunk)
                return .shrunk(inputSize: 8, outputSize: shrunk.count)
            })
        }
    }

    /// The app as it answers a convert or a resize: `new` written into each output, as `status`.
    private static func app(writing new: Data, as status: ShrinkFileResult.Status) -> FakeConnection {
        FakeConnection(agents: true) { request, handles in
            ShrinkResponse(files: try request.files.map { file in
                try handles[file.output].write(contentsOf: new)
                return ShrinkFileResult(status: status, inputSize: 8, outputSize: new.count)
            })
        }
    }

    /// A `tools/call` of `tool` with `arguments`, as one line.
    private static func call(_ tool: String, _ arguments: [String: Any]) throws -> String {
        let message: [String: Any] = [
            "jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
    }

    /// A tool's result: whether it is an error, and its text.
    private func toolResult(_ response: [String: Any]) throws -> (isError: Bool, text: String) {
        let result = try #require(response["result"] as? [String: Any], "no result: \(response)")
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "text")
        return (result["isError"] as? Bool ?? false, try #require(content.first?["text"] as? String))
    }

    private func server(_ connection: FakeConnection = app(agents: true), in folder: URL = URL(filePath: "/")) -> MCPServer {
        MCPServer(connection: connection, currentDirectory: folder, cleanup: RunCleanup())
    }

    /// The response to `line`, as JSON.
    private func respond(_ server: MCPServer, _ line: String) async throws -> [String: Any] {
        let response = try #require(await server.respond(to: line))
        #expect(!response.contains("\n"), "a response is one line")
        return try #require(try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private static let initialize = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18",\
        "capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
        """

    @Test func initializeThenToolsListListsTheFourToolsWithTheirInputSchemas() async throws {
        let server = server()

        let initialized = try await respond(server, Self.initialize)
        let notification = await server.respond(to: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let listed = try await respond(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)

        let result = try #require(initialized["result"] as? [String: Any])
        #expect(initialized["id"] as? Int == 1)
        #expect(result["protocolVersion"] as? String == "2025-06-18")
        #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "scrunch")
        #expect(notification == nil)
        let tools = try #require((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.compactMap { $0["name"] as? String }.sorted() == ["convert", "get_settings", "resize", "shrink"])
        for tool in tools {
            let schema = try #require(tool["inputSchema"] as? [String: Any], "\(tool["name"] ?? "") has no input schema")
            #expect(schema["type"] as? String == "object")
            #expect(tool["description"] is String)
        }
    }

    @Test func pingAnswersAnEmptyResult() async throws {
        let response = try await respond(server(), #"{"jsonrpc":"2.0","id":"p","method":"ping"}"#)

        #expect(response["id"] as? String == "p")
        #expect((response["result"] as? [String: Any])?.isEmpty == true)
    }

    @Test func anUnknownMethodIsMethodNotFound() async throws {
        let response = try await respond(server(), #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)

        #expect(response["id"] as? Int == 3)
        #expect((response["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test func malformedJSONIsAParseError() async throws {
        let response = try await respond(server(), #"{"jsonrpc":"2.0","id":4,"method":"#)

        #expect(response["id"] is NSNull)
        #expect((response["error"] as? [String: Any])?["code"] as? Int == -32700)
    }

    /// A message from the client with an id but no method is a response to a request of the
    /// server's, which sends none: it gets no answer.
    @Test(arguments: [#"{"jsonrpc":"2.0","id":5,"result":{}}"#, #"{"jsonrpc":"2.0","id":5,"error":{"code":1,"message":"x"}}"#])
    func aResponseFromTheClientGetsNoAnswer(line: String) async throws {
        #expect(await server().respond(to: line) == nil)
    }

    /// MCP does not allow null as a request's id.
    @Test func aNullIdIsAnInvalidRequest() async throws {
        let response = try await respond(server(), #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#)

        #expect(response["id"] is NSNull)
        #expect((response["error"] as? [String: Any])?["code"] as? Int == -32600)
        #expect(response["result"] == nil)
    }

    /// 2025-03-26 asks for JSON-RPC batches, which the server does not take: a client that asks
    /// for it gets the newest version.
    @Test func aClientThatAsksForTheVersionWithBatchesGetsTheNewestVersion() async throws {
        let line = Self.initialize.replacingOccurrences(of: "2025-06-18", with: "2025-03-26")

        let response = try await respond(server(), line)

        #expect((response["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25")
    }

    @Test func shrinkWithAgentsOnShrinksTheFilesAndReturnsTheirPathsAndSizes() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "a.png")
            try Data("original".utf8).write(to: file)
            let app = Self.app(agents: true)

            let response = try await respond(
                server(app, in: folder), try Self.call("shrink", ["files": ["a.png"], "preset": "smallest"])
            )

            let (isError, text) = try toolResult(response)
            let shrunk = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            let path = file.path(percentEncoded: false)
            #expect(!isError)
            #expect(shrunk.files == [ShrinkFileResult(status: .shrunk, input: path, output: path, inputSize: 8, outputSize: 4)])
            #expect(try Data(contentsOf: file) == Data("tiny".utf8))
            let request = try #require(app.requests.withLock { $0.first })
            #expect(request.client == .agent)
            #expect(request.preset == .smallest)
        }
    }

    @Test func convertWritesANewFileUnderTheFormatsExtensionBesideTheOriginal() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "a.png")
            try Data("original".utf8).write(to: file)
            let app = Self.app(writing: Data("a larger webp".utf8), as: .converted)

            let response = try await respond(server(app, in: folder), try Self.call("convert", ["files": ["a.png"], "format": "webp"]))

            let (isError, text) = try toolResult(response)
            let converted = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            let output = folder.appending(path: "a.webp")
            #expect(!isError)
            #expect(converted.files == [ShrinkFileResult(
                status: .converted, input: file.path(percentEncoded: false), output: output.path(percentEncoded: false),
                inputSize: 8, outputSize: 13
            )])
            #expect(try Data(contentsOf: file) == Data("original".utf8))
            #expect(try Data(contentsOf: output) == Data("a larger webp".utf8))
            let request = try #require(app.requests.withLock { $0.first })
            #expect(request.format == .webp)
            #expect(request.client == .agent)
        }
    }

    @Test func resizeReplacesTheOriginalInPlaceAndSendsTheSize() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "a.png")
            try Data("original".utf8).write(to: file)
            let app = Self.app(writing: Data("resized".utf8), as: .resized)

            let response = try await respond(
                server(app, in: folder), try Self.call("resize", ["files": ["a.png"], "size": 50, "unit": "percent"])
            )

            let (isError, text) = try toolResult(response)
            let resized = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            #expect(!isError)
            #expect(resized.files.map(\.status) == [.resized])
            #expect(try Data(contentsOf: file) == Data("resized".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) == ["a.png"])
            #expect(app.requests.withLock { $0.first?.resize } == .percent(50))
        }
    }

    @Test func aWrongArgumentIsAToolErrorThatSaysWhich() async throws {
        let calls: [(String, [String: Any], String)] = [
            ("shrink", [:], "files"), ("convert", ["files": ["a.png"], "format": "bmp"], "format"),
            ("resize", ["files": ["a.png"]], "size"), ("shrink", ["files": ["a.png"], "preset": "tiny"], "preset"),
        ]
        for (tool, arguments, named) in calls {
            let (isError, text) = try toolResult(try await respond(server(), try Self.call(tool, arguments)))

            #expect(isError)
            #expect(text.contains(named), "\(tool): \(text)")
        }
    }

    @Test func withAgentsOffEveryToolCallIsAnErrorThatNamesTheSetting() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "a.png")
            try Data("original".utf8).write(to: file)
            let app = Self.app(agents: false)
            let server = server(app, in: folder)
            let calls: [(String, [String: Any])] = [
                ("shrink", ["files": ["a.png"]]), ("convert", ["files": ["a.png"], "format": "webp"]),
                ("resize", ["files": ["a.png"], "size": 10]), ("get_settings", [:]),
            ]

            for (tool, arguments) in calls {
                let (isError, text) = try toolResult(try await respond(server, try Self.call(tool, arguments)))

                #expect(isError, "\(tool) is no error")
                #expect(text.contains("Allow AI agents (MCP)"), "\(tool): \(text)")
            }
            #expect(try Data(contentsOf: file) == Data("original".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) == ["a.png"])
        }
    }

    @Test func getSettingsWithAgentsOnReturnsTheSettings() async throws {
        let (isError, text) = try toolResult(try await respond(server(), try Self.call("get_settings", [:])))

        #expect(!isError)
        #expect(try JSONDecoder().decode(SettingsResponse.Settings.self, from: Data(text.utf8)) == FakeConnection.settings)
    }

    @Test func anUnknownToolIsAnInvalidParamsError() async throws {
        let response = try await respond(server(), try Self.call("delete", [:]))

        #expect((response["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    /// A session's first lines: `initialize` (id 1), a notification, and `tools/list` (id 2).
    private static let sessionLines = [
        initialize, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
    ]

    /// The ids of the answers in `written`, and whether it ends in "\n".
    private func answers(_ written: String) -> (ids: [Int?], endsInNewline: Bool) {
        let responses = written.split(separator: "\n").map { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        return (responses.map { $0?["id"] as? Int }, written.hasSuffix("\n"))
    }

    /// Over the lines it is given (#146, #291): one line in, one line out, until input ends. It
    /// reads and writes only through `lines` and `write`, so it has no socket to open.
    @Test func itServesOnlyThroughTheLinesItIsGiven() async throws {
        let input = AsyncStream<String> { continuation in
            Self.sessionLines.forEach { continuation.yield($0) }
            continuation.finish()
        }
        var written = ""

        await server().serve(lines: input) { written += $0 }

        let served = answers(written)
        #expect(served.endsInNewline)
        #expect(served.ids == [1, 2])
    }

    /// `scrunch mcp`'s adapter (#291): splits a file handle's bytes into lines and writes each
    /// answer to the other handle as UTF-8.
    @Test func itServesFromOneFileHandleToAnother() async throws {
        let input = Pipe(), output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data(Self.sessionLines.map { $0 + "\n" }.joined().utf8))
        try input.fileHandleForWriting.close()

        await server().serve(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()

        let served = answers(String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self))
        #expect(served.endsInNewline)
        #expect(served.ids == [1, 2])
    }
}
