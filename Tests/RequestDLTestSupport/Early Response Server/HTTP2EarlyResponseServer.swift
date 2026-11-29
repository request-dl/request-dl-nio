//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIO
import NIOConcurrencyHelpers
import NIOHTTP1
import NIOHTTP2
import NIOSSL

/// The early-response server over HTTP/2: TLS that only negotiates `h2`, one stream at a time,
/// and a `200` with a body that goes out as soon as the head of a request arrives, with the
/// stream left open for the rest of the request.
///
/// With one stream at a time, a stream that is never released is a connection that serves
/// nothing else: the next request waits for it. A client that gives the stream back when it has
/// the answer and the upload is abandoned gets its second request answered at once.
package final class HTTP2EarlyResponseServer: @unchecked Sendable {

    // MARK: - Package properties

    package let port: Int

    package var baseURL: String {
        "localhost:\(port)"
    }

    /// How many bytes of request bodies the server has read.
    package var receivedBodyBytes: Int {
        received.withLockedValue { $0 }
    }

    // MARK: - Private properties

    private let group: MultiThreadedEventLoopGroup
    private let listener: any Channel
    private let received: NIOLockedValueBox<Int>

    // MARK: - Inits

    /// - Parameters:
    ///   - status: The status of the answer.
    ///   - emptyBody: Answers with no body: no `content-length` for a `204`, `content-length: 0` for
    ///   any other status. `false` answers with two bytes.
    package init(
        requestBody: EarlyResponseServer.RequestBody,
        status: HTTPResponseStatus = .ok,
        emptyBody: Bool = false
    ) async throws {
        var tlsConfiguration = try LocalServer.TLSOption.none.build()
        tlsConfiguration.applicationProtocols = ["h2"]
        let sslContext = try NIOSSLContext(configuration: tlsConfiguration)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let received = NIOLockedValueBox(0)

        do {
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let operations = channel.pipeline.syncOperations

                        try operations.addHandler(NIOSSLServerHandler(context: sslContext))

                        var connection = NIOHTTP2Handler.ConnectionConfiguration()
                        connection.initialSettings = [
                            HTTP2Setting(parameter: .maxConcurrentStreams, value: 1),
                            HTTP2Setting(parameter: .initialWindowSize, value: 65_535),
                        ]

                        _ = try operations.configureHTTP2Pipeline(
                            mode: .server,
                            connectionConfiguration: connection,
                            streamConfiguration: .init(),
                            inboundStreamInitializer: { stream in
                                stream.eventLoop.makeCompletedFuture {
                                    try stream.pipeline.syncOperations.addHandlers([
                                        HTTP2FramePayloadToHTTP1ServerCodec(),
                                        AnswerOnHead(
                                            requestBody: requestBody,
                                            status: status,
                                            emptyBody: emptyBody,
                                            received: received
                                        ),
                                    ])
                                }
                            }
                        )
                    }
                }
                .bind(host: "localhost", port: 0)
                .get()

            self.group = group
            self.listener = listener
            self.received = received
            self.port = listener.localAddress?.port ?? 0
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    // MARK: - Package methods

    package func stop() async {
        try? await listener.close()
        try? await group.shutdownGracefully()
    }

    // MARK: - Private types

    private final class AnswerOnHead: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let requestBody: EarlyResponseServer.RequestBody
        private let status: HTTPResponseStatus
        private let emptyBody: Bool
        private let received: NIOLockedValueBox<Int>
        private var answered = false
        private var pump: RepeatedTask?

        init(
            requestBody: EarlyResponseServer.RequestBody,
            status: HTTPResponseStatus,
            emptyBody: Bool,
            received: NIOLockedValueBox<Int>
        ) {
            self.requestBody = requestBody
            self.status = status
            self.emptyBody = emptyBody
            self.received = received
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .body(let chunk) = unwrapInboundIn(data) {
                received.withLockedValue { $0 += chunk.readableBytes }
                return
            }

            guard case .head = unwrapInboundIn(data), !answered else {
                return
            }

            answered = true

            switch requestBody {
            case .read:
                break

            case .stalled:
                context.channel.setOption(.autoRead, value: false).whenFailure { _ in }

            case .trickle:
                context.channel.setOption(.autoRead, value: false).whenFailure { _ in }

                let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)

                pump = context.eventLoop.scheduleRepeatedTask(
                    initialDelay: .milliseconds(20),
                    delay: .milliseconds(20)
                ) { _ in
                    loopBound.value.read()
                }
            }

            let allowsBody = status != .noContent
            var headers = HTTPHeaders()

            if allowsBody {
                headers.add(name: "content-length", value: emptyBody ? "0" : "2")
            }

            context.write(
                wrapOutboundOut(.head(HTTPResponseHead(version: .http2, status: status, headers: headers))),
                promise: nil
            )

            if allowsBody && !emptyBody {
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "{}")))), promise: nil)
            }

            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            pump?.cancel()
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            pump?.cancel()
            context.close(promise: nil)
        }
    }
}

#endif
