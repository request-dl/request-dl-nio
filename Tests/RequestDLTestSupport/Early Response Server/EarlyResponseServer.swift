//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIO
import NIOConcurrencyHelpers
import NIOHTTP1

/// A plain HTTP/1.1 server that answers as soon as the request *head* arrives, without ever
/// reading the body, and (unless told to keep the connection) closes right after.
///
/// This is the server of the early-response scenario: a client that is still streaming a large
/// body gets its answer (`413`, `408`, `401`, even a `200`) before it is done sending, and the
/// connection goes away with request data left unread, which the kernel turns into a reset. What
/// the client must do then is hand the answer over, not hang and not report a closed connection.
///
/// A server that keeps the connection can also decide what happens to the rest of the request:
/// it reads it all (``RequestBody/read``), stops reading it (``RequestBody/stalled``), or reads a
/// kilobyte at a time (``RequestBody/trickle``), so the upload is still going when the next
/// request is made.
package final class EarlyResponseServer: @unchecked Sendable {

    // MARK: - Package types

    /// What the server does with the body of the request it has answered.
    package enum RequestBody: Sendable {

        /// Reads and drops it, as fast as it arrives.
        case read

        /// Never reads it after the head: the client's writes stop once the buffers are full.
        case stalled

        /// Reads a kilobyte every 20 ms, so the client keeps writing for as long as the test needs.
        case trickle
    }

    // MARK: - Package properties

    package let port: Int

    /// How many bytes of request bodies the server has read.
    package var receivedBodyBytes: Int {
        received.withLockedValue { $0 }
    }

    // MARK: - Private properties

    private let group: MultiThreadedEventLoopGroup
    private let listener: any Channel
    private let received: NIOLockedValueBox<Int>

    // MARK: - Inits

    /// - Parameter emptyBody: Answers with no body at all: `Content-Length: 0` for a status that
    /// allows one (a `204` never has it). `false` answers with two bytes.
    package init(
        status: Int,
        keepAlive: Bool = false,
        requestBody: RequestBody = .read,
        emptyBody: Bool = false
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let received = NIOLockedValueBox(0)

        do {
            let listener = try await ServerBootstrap(group: group)
                .childChannelOption(
                    .recvAllocator,
                    value: FixedSizeRecvByteBufferAllocator(capacity: requestBody == .trickle ? 1_024 : 65_536)
                )
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                        try channel.pipeline.syncOperations.addHandler(
                            AnswerOnHead(
                                status: status,
                                keepAlive: keepAlive,
                                requestBody: requestBody,
                                emptyBody: emptyBody,
                                received: received
                            )
                        )
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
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

    private final class AnswerOnHead: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let status: Int
        private let keepAlive: Bool
        private let requestBody: RequestBody
        private let emptyBody: Bool
        private let received: NIOLockedValueBox<Int>
        private var answered = false
        private var pump: RepeatedTask?

        init(
            status: Int,
            keepAlive: Bool,
            requestBody: RequestBody,
            emptyBody: Bool,
            received: NIOLockedValueBox<Int>
        ) {
            self.status = status
            self.keepAlive = keepAlive
            self.requestBody = requestBody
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

            // 1xx, 204 and 304 carry no body by definition, and no `Content-Length` either.
            let allowsBody = !(status < 200 || status == 204 || status == 304)
            let hasBody = allowsBody && !emptyBody

            var headers = HTTPHeaders()
            if allowsBody {
                headers.add(name: "Content-Length", value: hasBody ? "2" : "0")
            }

            if !keepAlive {
                headers.add(name: "Connection", value: "close")
            }

            let head = HTTPResponseHead(
                version: .http1_1,
                status: HTTPResponseStatus(statusCode: status),
                headers: headers
            )

            context.write(wrapOutboundOut(.head(head)), promise: nil)

            if hasBody {
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "{}")))), promise: nil)
            }

            let keepAlive = keepAlive
            let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !keepAlive {
                    loopBoundContext.value.close(promise: nil)
                }
            }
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
