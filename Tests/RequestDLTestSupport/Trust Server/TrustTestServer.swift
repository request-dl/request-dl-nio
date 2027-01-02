//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

/// An HTTPS server on 127.0.0.1 that presents one given certificate and answers every request
/// with `200 ok`.
///
/// It exists for the tests of server identity and trust, which need a certificate made for the
/// case rather than the shared fixture `LocalServer` presents.
package final class TrustTestServer: Sendable {

    /// How the server marks the end of a response body.
    package enum Framing: Sendable {
        /// A `Content-Length`, and the connection stays open.
        case contentLength
        /// No length: the server sends `close_notify` and closes the connection after the body.
        case closeDelimited
    }

    // MARK: - Package properties

    package let port: Int

    // MARK: - Private properties

    private let group: MultiThreadedEventLoopGroup
    private let channel: Channel

    // MARK: - Inits

    /// - Parameters:
    ///   - identity: The leaf the server presents, issued by the test root.
    ///   - minimumTLSVersion: The lowest version the server accepts.
    ///   - maximumTLSVersion: The highest version the server offers.
    ///   - framing: How a response body ends.
    package init(
        identity: TestPKI.Identity,
        minimumTLSVersion: TLSVersion = .tlsv12,
        maximumTLSVersion: TLSVersion? = nil,
        framing: Framing = .contentLength
    ) async throws {
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try identity.nioSSLCertificate())],
            privateKey: .privateKey(try identity.nioSSLPrivateKey())
        )
        configuration.minimumTLSVersion = minimumTLSVersion
        configuration.maximumTLSVersion = maximumTLSVersion

        let sslContext = try NIOSSLContext(configuration: configuration)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        do {
            let channel = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let sync = channel.pipeline.syncOperations
                        try sync.addHandler(NIOSSLServerHandler(context: sslContext))
                        try sync.configureHTTPServerPipeline()
                        try sync.addHandler(OKResponder(framing: framing))
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .get()

            guard let port = channel.localAddress?.port else {
                try? await channel.close()
                throw ChannelError.inappropriateOperationForState
            }

            self.port = port
            self.channel = channel
            self.group = group
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    // MARK: - Package methods

    /// Runs `perform` against a server that presents `identity`, and shuts it down afterwards,
    /// whether `perform` throws or not.
    package static func withServer<T>(
        presenting identity: TestPKI.Identity,
        minimumTLSVersion: TLSVersion = .tlsv12,
        maximumTLSVersion: TLSVersion? = nil,
        framing: Framing = .contentLength,
        perform: (TrustTestServer) async throws -> T
    ) async throws -> T {
        let server = try await TrustTestServer(
            identity: identity,
            minimumTLSVersion: minimumTLSVersion,
            maximumTLSVersion: maximumTLSVersion,
            framing: framing
        )

        let result: T
        do {
            result = try await perform(server)
        } catch {
            try? await server.shutdown()
            throw error
        }

        try await server.shutdown()
        return result
    }

    package func shutdown() async throws {
        try? await channel.close()
        try await group.shutdownGracefully()
    }
}

extension TrustTestServer {

    private final class OKResponder: ChannelInboundHandler, Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        let framing: Framing

        init(framing: Framing) {
            self.framing = framing
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .end = unwrapInboundIn(data) else {
                return
            }

            let body = context.channel.allocator.buffer(string: "ok")
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "text/plain")

            switch framing {
            case .contentLength:
                headers.add(name: "Content-Length", value: "\(body.readableBytes)")
            case .closeDelimited:
                headers.add(name: "Connection", value: "close")
            }

            // NIO's encoder chunks an HTTP/1.1 body that has no length, so a close-delimited body
            // goes out as HTTP/1.0, the way such servers answer.
            let version: HTTPVersion = framing == .closeDelimited ? .http1_0 : .http1_1
            context.write(wrapOutboundOut(.head(.init(version: version, status: .ok, headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(body))), promise: nil)

            switch framing {
            case .contentLength:
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            case .closeDelimited:
                let channel = context.channel
                context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                    channel.close(promise: nil)
                }
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            context.close(promise: nil)
        }
    }
}

#endif
