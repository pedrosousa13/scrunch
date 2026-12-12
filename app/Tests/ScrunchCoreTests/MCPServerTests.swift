import Foundation
import ScrunchCommandLine
import ScrunchServiceProtocol
import Synchronization
import Testing

/// The MCP server, `scrunch mcp` (#146): JSON-RPC lines in, JSON-RPC lines out, with the app
/// behind a fake connection.
@Suite struct MCPServerTests {
    /// Stands in for the app: answers with `answer`, and keeps each request it got.
    private final class FakeConnection: ShrinkServiceConnection, @unchecked Sendable {
        private let answer: @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse
        let requests = Mutex<[ShrinkRequest]>([])

        init(_ answer: @escaping @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse = { _, _ in
            ShrinkResponse()
        }) {
            self.answer = answer
        }

        func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
            requests.withLock { $0.append(request) }
            return try answer(request, handles)
        }
    }

    private func server(_ connection: FakeConnection = FakeConnection(), in folder: URL = URL(filePath: "/")) -> MCPServer {
        MCPServer(connection: connection, currentDirectory: folder, newFiles: NewFiles())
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
}
