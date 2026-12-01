//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIO
import NIOConcurrencyHelpers
import NIOHTTP1
import NIOHTTP2
import NIOSSL

/// A TLS server that only negotiates `h2` and serves one resource of ``body`` with a strong
/// validator, cutting the first answer after half of it.
///
/// For the downloads that continue with `Range` after a lost connection: over HTTP/2 the loss
/// is a stream reset (a reverse proxy whose upstream died) or the whole connection closing. A
/// request with `Range: bytes=N-` gets a `206` with the rest, whole.
package final class HTTP2CuttingServer: Sendable {

    // MARK: - Package types

    /// How the first answer is cut.
    package enum Cut: Sendable {

        /// `RST_STREAM(INTERNAL_ERROR)` on the stream; the connection stays.
        case resetStream

        /// The connection closes.
        case closeConnection
    }

    // MARK: - Package static properties

    /// What the resource holds.
    package static let body = Array("0123456789abcdefghij".utf8)

    // MARK: - Package properties

    package let port: Int

    /// The `Range` header of every request, in the order they came, `nil` for none.
    package var ranges: [String?] {
        recorded.withLockedValue { $0 }
    }

    // MARK: - Private properties

    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let recorded: NIOLockedValueBox<[String?]>

    // MARK: - Inits

    package init(cut: Cut) async throws {
        var tlsConfiguration = try LocalServer.TLSOption.none.build()
        tlsConfiguration.applicationProtocols = ["h2"]
        let sslContext = try NIOSSLContext(configuration: tlsConfiguration)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let recorded = NIOLockedValueBox<[String?]>([])

        do {
            let channel = try await ServerBootstrap(group: group)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                        _ = try channel.pipeline.syncOperations.configureHTTP2Pipeline(
                            mode: .server,
                            connectionConfiguration: .init(),
                            streamConfiguration: .init(),
                            inboundStreamInitializer: { stream in
                                stream.eventLoop.makeCompletedFuture {
                                    try stream.pipeline.syncOperations.addHandlers([
                                        HTTP2FramePayloadToHTTP1ServerCodec(),
                                        StreamHandler(cut: cut, recorded: recorded),
                                    ])
                                }
                            }
                        )
                    }
                }
                .bind(host: "localhost", port: .zero)
                .get()

            self.group = group
            self.channel = channel
            self.recorded = recorded
            self.port = channel.localAddress?.port ?? .zero
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    // MARK: - Package methods

    package func stop() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    // MARK: - Private types

    private final class StreamHandler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let cut: Cut
        private let recorded: NIOLockedValueBox<[String?]>
        private var range: String?

        init(cut: Cut, recorded: NIOLockedValueBox<[String?]>) {
            self.cut = cut
            self.recorded = recorded
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                range = head.headers.first(name: "range")
            case .body:
                break
            case .end:
                recorded.withLockedValue { $0.append(range) }

                if let range, let start = Self.start(of: range) {
                    answer(context, status: .partialContent, from: start)
                } else {
                    answer(context, status: .ok, from: 0)
                }
            }
        }

        private func answer(_ context: ChannelHandlerContext, status: HTTPResponseStatus, from start: Int) {
            let body = HTTP2CuttingServer.body
            var headers: HTTPHeaders = [
                "etag": "\"v1\"",
                "accept-ranges": "bytes",
                "content-length": "\(body.count - start)",
            ]

            if status == .partialContent {
                headers.add(name: "content-range", value: "bytes \(start)-\(body.count - 1)/\(body.count)")
            }

            context.write(
                wrapOutboundOut(.head(HTTPResponseHead(version: .http2, status: status, headers: headers))),
                promise: nil
            )

            guard status == .ok else {
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: body[start...])))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                return
            }

            // Half of it, then the cut, once the client has had time to take the half.
            context.writeAndFlush(
                wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: body[..<(body.count / 2)])))),
                promise: nil
            )

            let cut = cut
            let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)

            context.eventLoop.scheduleTask(in: .milliseconds(100)) {
                let context = loopBound.value

                switch cut {
                case .resetStream:
                    // Written below the codec, which only takes HTTP/1 parts.
                    if let codec = try? context.pipeline.syncOperations.context(
                        handlerType: HTTP2FramePayloadToHTTP1ServerCodec.self
                    ) {
                        codec.writeAndFlush(NIOAny(HTTP2Frame.FramePayload.rstStream(.internalError)), promise: nil)
                    }
                case .closeConnection:
                    context.channel.parent?.close(promise: nil)
                }
            }
        }

        /// `N` of `bytes=N-`.
        private static func start(of range: String) -> Int? {
            guard range.hasPrefix("bytes="), range.hasSuffix("-") else {
                return nil
            }

            return Int(range.dropFirst("bytes=".count).dropLast())
        }
    }
}

#endif
