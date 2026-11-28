//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream

#if canImport(NIOCore)

import NIO
import NIOHTTP1
import NIOSSL

@testable import RequestDL

#if canImport(Darwin)
import NIOTransportServices
#endif

#endif

/// The server was bound but has no local address to read the port from.
struct UnboundServerError: Error {}

struct LocalServer: Sendable {

    /// The resource one `ServerManager` entry keeps alive for a `Configuration`: a NIOSSL/
    /// `ServerBootstrap`-backed `Channel` when this target has `NIOCore`, or a Network.framework
    /// `PortableServer` when it doesn't (see `LocalServer.PortableServer.swift`). Both expose
    /// `close() async throws`, which is all `ServerManager` itself needs.
    #if canImport(NIOCore)
    typealias ServerHandle = Channel
    #else
    typealias ServerHandle = PortableServer
    #endif

    final class ServerManager: @unchecked Sendable {

        // MARK: - Internal static properties

        static let shared = ServerManager()

        // Separate instance (own `group`/`_servers`) for LocalServerConcurrencyTests' 200
        // -connection burst, paired with `Configuration.stress` (see
        // LocalServer.Configuration.swift) so that deliberate stress test doesn't compete with
        // every other LocalServer-backed suite for `.shared`'s threads.
        static let stress = ServerManager()

        // MARK: - Private properties

        private let lock = AsyncLock()

        #if canImport(NIOCore)
        // Shared process-wide across every suite that spins up a LocalServer (DataTaskTests,
        // DownloadTaskTests, UploadTaskTests, InternalsSessionTests, ModifiersCollect*Tests,
        // CachedRequestTests, ...). swift-testing runs suites concurrently by default, so too few
        // threads here queues every concurrent suite's TLS handshakes behind each other, which is
        // tolerable on lighter simulators but not on visionOS (connectTimeout/tlsHandshakeTimeout
        // failures in InternalsSessionTests).
        //
        // The thread count is a fixed headroom guess rather than a guarantee against arbitrarily
        // bad CI contention, so a connectTimeout recurring here should widen it further rather than
        // be treated as a new bug. `LocalServerConcurrencyTests` drives its 200-connection burst at
        // its own instance (`.stress`, own group, `Configuration.stress`), so this
        // group's exposure is the aggregate of every *other* LocalServer-backed suite's normal
        // (light) traffic.
        private let group = MultiThreadedEventLoopGroup(numberOfThreads: 8)
        #endif

        // MARK: - Unsafe properties

        private var _servers: [Configuration: (ServerHandle, ResponseQueue, UInt)] = [:]

        // MARK: - Internal methods

        func remove(_ serverConfiguration: Configuration) async throws {
            try await _servers[serverConfiguration]?.0.close()
            _servers[serverConfiguration] = nil
        }

        func resolve(_ serverConfiguration: Configuration) async throws -> (ServerHandle, ResponseQueue, UInt) {
            try await lock.withLock {
                if let output = _servers[serverConfiguration] {
                    return output
                }

                let responseQueue = ResponseQueue()

                #if canImport(NIOCore)
                let tlsConfiguration = try serverConfiguration.option.build()
                let sslContext = try NIOSSLContext(configuration: tlsConfiguration)

                let futureChannel = ServerBootstrap(group: group)
                    .serverChannelOption(ChannelOptions.backlog, value: 256)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelInitializer { channel in
                        channel.eventLoop.makeCompletedFuture {
                            let operations = channel.pipeline.syncOperations
                            try operations.addHandlers([
                                BackPressureHandler(),
                                NIOSSLServerHandler(context: sslContext),
                            ])
                            try operations.configureHTTPServerPipeline()
                            try operations.addHandler(HTTPHandler(responseQueue))
                        }
                    }
                    .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
                    .childChannelOption(ChannelOptions.recvAllocator, value: AdaptiveRecvByteBufferAllocator())
                    // The system picks the port: a number fixed in the source is taken when two
                    // `swift test` runs share a machine, and every test that needs it fails to bind.
                    // `Configuration.port` only tells servers apart, and `port` has the real one.
                    .bind(host: serverConfiguration.host, port: 0)

                let handle = try await futureChannel.get()
                guard let port = handle.localAddress?.port.map(UInt.init) else {
                    throw UnboundServerError()
                }
                #else
                let handle = try await PortableServer(
                    configuration: serverConfiguration,
                    responseQueue: responseQueue
                )
                // This build has no `NIOCore` to bind port 0 and read it back: it listens where the
                // configuration says.
                let port = serverConfiguration.port
                #endif

                _servers[serverConfiguration] = (handle, responseQueue, port)
                return (handle, responseQueue, port)
            }
        }
    }

    final class ResponseQueue: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()

        // MARK: - Unsafe properties

        private var _responses: [String: [ResponseConfiguration]] = [:]

        // MARK: - Inits

        init() {}

        // MARK: - Internal methods

        func insert(_ response: ResponseConfiguration, at path: String) {
            lock.withLock {
                _responses[path, default: []].insert(response, at: .zero)
            }
        }

        func popLast(at path: String) -> ResponseConfiguration? {
            lock.withLock {
                _responses[path, default: []].popLast()
            }
        }

        func cleanup(at path: String) {
            lock.withLock {
                _responses[path, default: []] = []
            }
        }

        func cleanupAll() {
            lock.withLock {
                _responses = [:]
            }
        }
    }

    // MARK: - Private properties

    private let serverConfiguration: Configuration
    private let serverHandle: ServerHandle
    private let responseQueue: ResponseQueue

    /// The port the server listens on. Not `Configuration.port`, which is only a name for the
    /// server: the system chose this one.
    let port: UInt

    // MARK: - Inits

    init(_ serverConfiguration: Configuration, manager: ServerManager = .shared) async throws {
        let (serverHandle, responseQueue, port) = try await manager.resolve(serverConfiguration)

        self.serverConfiguration = serverConfiguration
        self.serverHandle = serverHandle
        self.responseQueue = responseQueue
        self.port = port
    }

    func insert(_ response: ResponseConfiguration, at path: String) {
        responseQueue.insert(response, at: path)
    }

    func cleanup(at path: String) {
        responseQueue.cleanup(at: path)
    }

    var baseURL: String {
        serverConfiguration.host + ":" + String(port)
    }

    /// Where the server listens, for a test that has to reach it by another route (a proxy that
    /// redirects what it is asked for, say).
    var address: (host: String, port: Int) {
        (serverConfiguration.host, Int(port))
    }
}
