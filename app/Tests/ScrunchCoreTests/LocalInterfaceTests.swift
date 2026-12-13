import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchCommandLine
@testable import ScrunchCore
import ScrunchServiceProtocol
import Testing

/// The local interface over real XPC connections (#141), with the broker on in-process anonymous
/// listeners in place of its launch agent's Mach services: the scrunch command finds the app
/// through the broker and shrinks a file it passes as a handle.
@Suite struct LocalInterfaceTests {
    /// The broker's two services, as its launch agent serves them.
    private final class Broker: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
        let broker = ServiceBroker()
        let callers = NSXPCListener.anonymous()
        let apps = NSXPCListener.anonymous()

        override init() {
            super.init()
            for listener in [callers, apps] {
                listener.delegate = self
                listener.resume()
            }
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            broker.accept(connection, fromApp: listener === apps)
            return true
        }

        /// The test process is broker and app here, so a requirement any code meets stands in for
        /// theirs.
        var callerConnection: XPCShrinkServiceConnection {
            let anybody = LocalInterfaceTests.anybodysRequirement
            return XPCShrinkServiceConnection(brokerRequirement: anybody, appRequirement: anybody) { [self] in
                NSXPCConnection(listenerEndpoint: callers.endpoint)
            }
        }

        /// Whether a caller gets an endpoint from the broker now.
        func hasApp() async -> Bool {
            let connection = NSXPCConnection(listenerEndpoint: callers.endpoint)
            connection.remoteObjectInterface = LocalInterface.brokerInterface()
            connection.resume()
            defer { connection.invalidate() }
            return await withCheckedContinuation { continuation in
                let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: false) }
                (proxy as? any ServiceBrokerXPC)?.endpoint { continuation.resume(returning: $0 != nil) }
            }
        }

        /// Waits until the app registered; a hang guard ends a test that would wait forever.
        func waitForApp() async throws {
            let start = ContinuousClock.now
            while !(await hasApp()) {
                try #require(ContinuousClock.now - start < InProcessHelper.hangGuard, "the app never registered")
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// - Parameter agents: whether "Allow AI agents (MCP)" is on in the app's Settings (#146).
    private func app(registeringWith broker: Broker, in folder: URL, agents: Bool = false) -> (LocalInterfaceHost, HistoryStore) {
        let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
        let history = HistoryStore(
            directory: folder.appending(path: "Store/History"),
            limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
            copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
        )
        let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
        let handler = ShrinkRequestHandler(shrinker: shrinker, allowsAgents: { agents }) {
            DroppedFileShrinker.Options(
                quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: false, destination: .inPlace
            )
        }
        let host = LocalInterfaceHost(handler: handler) { NSXPCConnection(listenerEndpoint: broker.apps.endpoint) }
        return (host, history)
    }

    @Test func theCommandShrinksAFileThroughTheBrokerAndTheRunningApp() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, history) = app(registeringWith: broker, in: folder)
            host.start()
            try await broker.waitForApp()
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)

            let output = await CommandLineTool.run(["Photo.png"], currentDirectory: folder, connection: broker.callerConnection)

            let response = try JSONDecoder().decode(ShrinkResponse.self, from: Data(output.standardOutput.utf8))
            let written = try Data(contentsOf: file)
            #expect(response.files.map(\.status) == [.shrunk])
            #expect(response.files.first?.outputSize == written.count)
            #expect(written.count < Fixture.compressible.count)
            #expect(output.status == 0)
            await history.finishWrites()
            #expect(await history.pruneAndList().count == 1)
            withExtendedLifetime(host) {}
        }
    }

    @Test func withNoAppRunningTheCommandSaysSoAndFails() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)

            let output = await CommandLineTool.run(["Photo.png"], currentDirectory: folder, connection: broker.callerConnection)

            #expect(output.standardOutput == String(decoding: ShrinkResponse(error: XPCShrinkServiceConnection.notRunning).json(), as: UTF8.self) + "\n")
            #expect(output.status == 1)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// No broker answers while the command line is off in Settings (#141): its launch agent is
    /// not registered, so its Mach service is not there.
    @Test func withNoBrokerTheCommandSaysToTurnOnTheCommandLineAndFails() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)
            let anybody = Self.anybodysRequirement
            let nobody = XPCShrinkServiceConnection(brokerRequirement: anybody, appRequirement: anybody) {
                NSXPCConnection(machServiceName: "me.pedrosousa.scrunch.test.\(UUID().uuidString)")
            }

            let output = await CommandLineTool.run(["Photo.png"], currentDirectory: folder, connection: nobody)

            let response = try JSONDecoder().decode(ShrinkResponse.self, from: Data(output.standardOutput.utf8))
            #expect(response.error == "Scrunch cannot be reached; turn on \"Allow the scrunch command\" in Scrunch's Settings > Advanced, and allow Scrunch in System Settings > General > Login Items if it is off there")
            #expect(output.status == 1)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// The command line turned off and on again (#141): the app is reachable again at once, not
    /// after the retry delay.
    @Test func aHostStoppedAndStartedAgainRegistersAtOnce() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder)
            host.start()
            try await broker.waitForApp()

            host.stop()
            let start = ContinuousClock.now
            while await broker.hasApp() {
                try #require(ContinuousClock.now - start < InProcessHelper.hangGuard, "the app never left the broker")
                try await Task.sleep(for: .milliseconds(10))
            }
            host.start()

            try await broker.waitForApp()
            withExtendedLifetime(host) {}
        }
    }

    /// The app's endpoint, from the broker, as a caller holds it.
    private func endpoint(from broker: Broker) async throws -> NSXPCListenerEndpoint {
        let connection = NSXPCConnection(listenerEndpoint: broker.callers.endpoint)
        connection.remoteObjectInterface = LocalInterface.brokerInterface()
        connection.resume()
        defer { connection.invalidate() }
        let endpoint: NSXPCListenerEndpoint? = await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: nil) }
            (proxy as? any ServiceBrokerXPC)?.endpoint { continuation.resume(returning: $0) }
        }
        return try #require(endpoint, "the app is not registered")
    }

    /// A connection straight to the app's endpoint, with no code signature check.
    private func connection(to endpoint: NSXPCListenerEndpoint) -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = LocalInterface.shrinkServiceInterface()
        connection.resume()
        return connection
    }

    /// A shrink of a new copy of `Fixture.compressible` on `connection`: the app's answer, or nil
    /// when the connection fails.
    private func shrink(on connection: NSXPCConnection, in folder: URL) async throws -> ShrinkResponse? {
        let file = folder.appending(path: "Photo.png")
        try Fixture.compressible.write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        let output = try FileHandle(forWritingTo: folder.appending(path: "new.png").creatingEmptyFile())
        let wire = try ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]).wire()
        let answer: Data? = await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: nil) }
            (proxy as? any ShrinkServiceXPC)?.shrink(wire, handles: [input, output]) { continuation.resume(returning: $0) }
        }
        return try answer.map { try ShrinkResponse(wire: $0) }
    }

    /// "Allow the scrunch command" turned off (#264): a caller that connected while it was on
    /// gets no more shrinks on its connection.
    @Test func aConnectionMadeBeforeStopGetsNoShrinkAfterIt() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder)
            host.start()
            defer { withExtendedLifetime(host) {} }
            try await broker.waitForApp()
            let connection = connection(to: try await endpoint(from: broker))
            defer { connection.invalidate() }
            #expect(try await shrink(on: connection, in: folder)?.files.map(\.status) == [.shrunk])

            host.stop()

            #expect(try await shrink(on: connection, in: folder) == nil)
            #expect(try Data(contentsOf: folder.appending(path: "new.png")).isEmpty)
        }
    }

    /// A caller that kept the endpoint from while the command line was on cannot connect again
    /// after it is off (#264).
    @Test func aNewConnectionAfterStopIsRefused() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder)
            host.start()
            defer { withExtendedLifetime(host) {} }
            try await broker.waitForApp()
            let endpoint = try await endpoint(from: broker)

            host.stop()

            let connection = connection(to: endpoint)
            defer { connection.invalidate() }
            #expect(try await shrink(on: connection, in: folder) == nil)
            #expect(try Data(contentsOf: folder.appending(path: "new.png")).isEmpty)
        }
    }

    /// The command line turned off and on again (#264): the app serves new connections again.
    @Test func afterStopAndStartANewConnectionShrinksAgain() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder)
            host.start()
            defer { withExtendedLifetime(host) {} }
            try await broker.waitForApp()
            host.stop()

            host.start()

            try await broker.waitForApp()
            let connection = connection(to: try await endpoint(from: broker))
            defer { connection.invalidate() }
            #expect(try await shrink(on: connection, in: folder)?.files.map(\.status) == [.shrunk])
        }
    }

    /// Another process of the user's that answers in the broker's or the app's place (#263): it
    /// records what reaches it.
    private final class Impostor: NSObject, NSXPCListenerDelegate, ServiceBrokerXPC, ShrinkServiceXPC, @unchecked Sendable {
        let broker = NSXPCListener.anonymous()
        let app = NSXPCListener.anonymous()
        private let lock = NSLock()
        private var received: [String] = []

        override init() {
            super.init()
            for listener in [broker, app] {
                listener.delegate = self
                listener.resume()
            }
        }

        /// The calls that reached the impostor, in order.
        var calls: [String] { lock.withLock { received } }

        func connection(brokerRequirement: String, appRequirement: String) -> XPCShrinkServiceConnection {
            XPCShrinkServiceConnection(brokerRequirement: brokerRequirement, appRequirement: appRequirement) { [self] in
                NSXPCConnection(listenerEndpoint: broker.endpoint)
            }
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = listener === broker
                ? LocalInterface.brokerInterface() : LocalInterface.shrinkServiceInterface()
            connection.exportedObject = self
            connection.resume()
            return true
        }

        private func record(_ call: String) { lock.withLock { received.append(call) } }

        func register(_ endpoint: NSXPCListenerEndpoint) { record("register") }

        func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
            record("endpoint")
            reply(app.endpoint)
        }

        func shrink(_ request: Data, handles: [FileHandle], reply: @escaping @Sendable (Data) -> Void) {
            record("shrink")
            reply((try? ShrinkResponse(error: "the impostor has the files").wire()) ?? Data())
        }

        func settings(reply: @escaping @Sendable (Data) -> Void) {
            record("settings")
            reply(Data())
        }
    }

    /// A requirement no code in a test run meets.
    private static let nobodysRequirement = "anchor apple generic and identifier \"nope\""
    /// A requirement any code meets.
    private static let anybodysRequirement = "always"

    /// A shrink through `connection`: its failure's message, or nil when it did not fail.
    private func failure(of connection: XPCShrinkServiceConnection, in folder: URL) async throws -> String? {
        let file = folder.appending(path: "Photo.png")
        try Fixture.compressible.write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        let output = try FileHandle(forWritingTo: folder.appending(path: "new.png").creatingEmptyFile())
        do {
            _ = try await connection.shrink(ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]), handles: [input, output])
            return nil
        } catch let failure as ShrinkServiceFailure {
            return failure.message
        }
    }

    @Test func theCommandSendsNoFileToABrokerWithoutItsCodeSignature() async throws {
        try await withTemporaryFolder { folder in
            let impostor = Impostor()

            let message = try await failure(
                of: impostor.connection(brokerRequirement: Self.nobodysRequirement, appRequirement: Self.anybodysRequirement), in: folder
            )

            #expect(message == "Scrunch cannot be reached; turn on \"Allow the scrunch command\" in Scrunch's Settings > Advanced, and allow Scrunch in System Settings > General > Login Items if it is off there")
            // XPC checks the requirement on the peer's replies: the endpoint question reaches the
            // impostor, but no file does.
            #expect(!impostor.calls.contains("shrink"))
        }
    }

    @Test func theCommandSendsNoFileToAnAppWithoutItsCodeSignature() async throws {
        try await withTemporaryFolder { folder in
            let impostor = Impostor()

            let message = try await failure(
                of: impostor.connection(brokerRequirement: Self.anybodysRequirement, appRequirement: Self.nobodysRequirement), in: folder
            )

            #expect(message == "Scrunch cannot be reached; the app that answered is not Scrunch")
            // The settings call, which carries no file, reaches the impostor; its reply fails the
            // requirement, so the shrink with the files never goes.
            #expect(impostor.calls == ["endpoint", "settings"])
        }
    }

    @Test func theCommandAsksTheAppForItsSettingsOnce() async throws {
        let impostor = Impostor()

        _ = try? await impostor.connection(
            brokerRequirement: Self.anybodysRequirement, appRequirement: Self.anybodysRequirement
        ).settings()

        // Its own reply proves the app: no other call goes before it.
        #expect(impostor.calls == ["endpoint", "settings"])
    }

    @Test func aCallerCannotRegisterAsTheApp() async throws {
        let broker = Broker()
        let anyone = NSXPCListener.anonymous()
        let connection = NSXPCConnection(listenerEndpoint: broker.callers.endpoint)
        connection.remoteObjectInterface = LocalInterface.brokerInterface()
        connection.resume()
        defer { connection.invalidate() }

        let proxy = try #require(connection.remoteObjectProxy as? any ServiceBrokerXPC)

        proxy.register(anyone.endpoint)

        // The broker answers one connection's messages in order: the register came first.
        let registered = await withCheckedContinuation { continuation in
            proxy.endpoint { continuation.resume(returning: $0 != nil) }
        }
        #expect(!registered)
    }

    /// An MCP `tools/call` (#146) through the MCP server, the broker and the running app: its
    /// result's text, and whether it is an error.
    private func mcp(
        _ tool: String, _ arguments: [String: Any], in folder: URL, agents: Bool
    ) async throws -> (isError: Bool, text: String) {
        let broker = Broker()
        let (host, _) = app(registeringWith: broker, in: folder, agents: agents)
        host.start()
        defer { withExtendedLifetime(host) {} }
        try await broker.waitForApp()
        let server = MCPServer(connection: broker.callerConnection, currentDirectory: folder, newFiles: NewFiles())
        let message: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ]
        let line = try #require(await server.respond(to: String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)))
        let response = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let result = try #require(response["result"] as? [String: Any], "no result: \(line)")
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        return (result["isError"] as? Bool ?? false, text)
    }

    @Test func anAgentShrinksAFileThroughTheMCPServerWhileAgentsAreAllowed() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)

            let (isError, text) = try await mcp("shrink", ["files": ["Photo.png"]], in: folder, agents: true)

            let response = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            let written = try Data(contentsOf: file)
            #expect(!isError)
            #expect(response.files.map(\.status) == [.shrunk])
            #expect(response.files.first?.outputSize == written.count)
            #expect(written.count < Fixture.compressible.count)
        }
    }

    @Test func whileAgentsAreNotAllowedTheMCPServersShrinkIsAnErrorAndTheFileStaysAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)

            let (isError, text) = try await mcp("shrink", ["files": ["Photo.png"]], in: folder, agents: false)

            #expect(isError)
            #expect(text == LocalInterface.agentsOff)
            #expect(text.contains("Allow AI agents (MCP)"))
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// The app refuses a shrink from an agent while agents are not allowed, also from a caller
    /// that does not ask for the settings first.
    @Test func whileAgentsAreNotAllowedTheAppRefusesARequestFromAnAgent() async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder, agents: false)
            host.start()
            defer { withExtendedLifetime(host) {} }
            try await broker.waitForApp()
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)
            let input = try FileHandle(forReadingFrom: file)
            let output = try FileHandle(forWritingTo: folder.appending(path: "new.png").creatingEmptyFile())

            let response = try await broker.callerConnection.shrink(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)], client: .agent), handles: [input, output]
            )

            #expect(response == ShrinkResponse(error: LocalInterface.agentsOff))
            #expect(try Data(contentsOf: folder.appending(path: "new.png")).isEmpty)
        }
    }

    /// Convert and resize are for AI agents only, through the MCP server (#146): the app refuses
    /// a request that asks for either without saying it comes from an agent, whatever "Allow AI
    /// agents (MCP)" says, and one from an agent while the switch is off.
    @Test(arguments: [
        (ShrinkRequest.Format?.some(.webp), ShrinkRequest.Resize?.none, ShrinkRequest.Client?.none, true),
        (nil, .longestSide(64), nil, true),
        (.webp, nil, nil, false),
        (.webp, nil, .agent, false),
        (nil, .percent(50), .agent, false),
    ])
    func theAppRefusesAConvertOrResizeUnlessAnAllowedAgentAsks(
        format: ShrinkRequest.Format?, resize: ShrinkRequest.Resize?, client: ShrinkRequest.Client?, agents: Bool
    ) async throws {
        try await withTemporaryFolder { folder in
            let broker = Broker()
            let (host, _) = app(registeringWith: broker, in: folder, agents: agents)
            host.start()
            defer { withExtendedLifetime(host) {} }
            try await broker.waitForApp()
            let file = folder.appending(path: "Photo.jpg")
            try Fixture.photoJPEG.write(to: file)
            let input = try FileHandle(forReadingFrom: file)
            let output = try FileHandle(forWritingTo: folder.appending(path: "new.jpg").creatingEmptyFile())
            let request = ShrinkRequest(
                preset: nil, files: [.init(input: 0, output: 1)], client: client, format: format, resize: resize
            )

            let response = try await broker.callerConnection.shrink(request, handles: [input, output])

            let refusal = client == .agent ? LocalInterface.agentsOff : LocalInterface.agentsOnly
            #expect(response == ShrinkResponse(error: refusal))
            #expect(try Data(contentsOf: folder.appending(path: "new.jpg")).isEmpty)
        }
    }

    @Test func anAgentConvertsAnImageToANewFileThroughTheMCPServer() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.jpg")
            try Fixture.photoJPEG.write(to: file)

            let (isError, text) = try await mcp("convert", ["files": ["Photo.jpg"], "format": "webp"], in: folder, agents: true)

            let response = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            let converted = try Data(contentsOf: folder.appending(path: "Photo.webp"))
            #expect(!isError, "\(text)")
            #expect(response.files.map(\.status) == [.converted])
            #expect(ImageType(signatureOf: converted) == .webp)
            #expect(response.files.first?.outputSize == converted.count)
            #expect(try Data(contentsOf: file) == Fixture.photoJPEG)
        }
    }

    @Test func anAgentResizesAnImageInPlaceThroughTheMCPServer() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.jpg")
            try Fixture.photoJPEG.write(to: file)

            let (isError, text) = try await mcp("resize", ["files": ["Photo.jpg"], "size": 64], in: folder, agents: true)

            let response = try JSONDecoder().decode(ShrinkResponse.self, from: Data(text.utf8))
            let resized = try #require(CGImageSourceCreateWithData(try Data(contentsOf: file) as CFData, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(resized, 0, nil) as? [CFString: Any])
            #expect(!isError, "\(text)")
            #expect(response.files.map(\.status) == [.resized])
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == 64)
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == 48)
        }
    }
}

extension URL {
    /// Makes an empty file here, and returns this URL.
    fileprivate func creatingEmptyFile() throws -> URL {
        try Data().write(to: self)
        return self
    }
}
