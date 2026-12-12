import Foundation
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

        var callerConnection: XPCShrinkServiceConnection {
            XPCShrinkServiceConnection { [self] in NSXPCConnection(listenerEndpoint: callers.endpoint) }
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

    private func app(registeringWith broker: Broker, in folder: URL) -> (LocalInterfaceHost, HistoryStore) {
        let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
        let history = HistoryStore(
            directory: folder.appending(path: "Store/History"),
            limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
            copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
        )
        let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
        let handler = ShrinkRequestHandler(shrinker: shrinker, allowsAgents: { false }) {
            DroppedFileShrinker.Options(
                quality: .balanced, metadata: MetadataPolicy(), shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false,
                pureRustJPEG: false, keepFileAttributes: false, destination: .inPlace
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
            let nobody = XPCShrinkServiceConnection {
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
}
