//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIO
import NIOConcurrencyHelpers
import NIOHTTP1

/// A plain HTTP/1.1 server for the ways an upload ends, chosen by the path of the request.
///
/// Never reading the body, so the client's writes stop once the socket buffers are full:
///
/// - `/reset`: closes the connection after 100 ms, with the body unread, which the kernel turns
///   into a reset.
/// - `/redirect`: answers `308` to `/sink` after 100 ms and keeps the connection, still not
///   reading.
/// - `/stall`: does nothing more, for a client that cancels.
///
/// Reading the body:
///
/// - `/sink`: reads all of it and answers `200`.
/// - `/redirect-after-body/reset`: reads all of it, and 300 ms later answers `307` to
///   `/reset-mid-body`.
/// - `/redirect-after-body/sink`: the same, to `/sink`.
/// - `/reset-mid-body`: closes the connection once it has read a MiB.
/// - `/early-head`: answers `200` and its headers at once, reads the body 16 KiB every 5 ms for
///   4.5 seconds (3.3 MB/s), then reads the rest as fast as it comes, and sends its own two byte
///   body once it has the whole request. The pace is set by time and not by the size of the body,
///   so what the client's send buffer holds does not change how long the slow part lasts: the
///   client is still writing at its end as long as the body is bigger than what the buffers hold
///   and the server read in the slow part together.
package final class UploadScenarioServer: Sendable {

    // MARK: - Package properties

    package let port: Int

    /// How many requests the server took and did not read the body of.
    package var stalledHeads: Int {
        counters.withLockedValue { $0.stalledHeads }
    }

    /// Bytes of request bodies read on `/sink`.
    package var sinkBytes: Int {
        counters.withLockedValue { $0.sinkBytes }
    }

    /// Bytes of request bodies read on `/early-head`.
    package var earlyHeadBytes: Int {
        counters.withLockedValue { $0.earlyHeadBytes }
    }

    // MARK: - Package constants

    /// How long `/early-head` reads at a slow pace, in milliseconds.
    package static let earlyHeadSlowReadMilliseconds = 4_500

    // MARK: - Private types

    private struct Counters {
        var stalledHeads = 0
        var sinkBytes = 0
        var earlyHeadBytes = 0
    }

    // MARK: - Private properties

    private let group: MultiThreadedEventLoopGroup
    private let listener: any Channel
    private let counters: NIOLockedValueBox<Counters>

    // MARK: - Inits

    package init() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let counters = NIOLockedValueBox(Counters())

        do {
            // A fixed receive buffer, set before accepting, turns off its autotuning: the kernel
            // then holds 64 KiB of an unread body, not up to 4 MiB, so the client's writes stop
            // when the server stops reading, and follow its pace when it reads slowly.
            let listener = try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_rcvbuf), value: 65_536)
                .childChannelOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 16_384))
                .childChannelOption(.maxMessagesPerRead, value: 1)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                        try channel.pipeline.syncOperations.addHandler(Handler(counters: counters))
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .get()

            self.group = group
            self.listener = listener
            self.counters = counters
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

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let counters: NIOLockedValueBox<Counters>
        private var uri = ""
        private var received = 0
        private var pacing: RepeatedTask?

        init(counters: NIOLockedValueBox<Counters>) {
            self.counters = counters
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                uri = head.uri
                received = 0
                didReceiveHead(context: context)

            case .body(let chunk):
                received += chunk.readableBytes
                didReceiveBody(context: context, bytes: chunk.readableBytes)

            case .end:
                didReceiveEnd(context: context)
            }
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            pacing?.cancel()
        }

        private func didReceiveHead(context: ChannelHandlerContext) {
            switch uri {
            case "/reset", "/redirect", "/stall":
                counters.withLockedValue { $0.stalledHeads += 1 }
                context.channel.setOption(.autoRead, value: false).whenFailure { _ in }

                let loopBound = NIOLoopBound((context, self), eventLoop: context.eventLoop)
                let uri = uri

                context.eventLoop.scheduleTask(in: .milliseconds(100)) {
                    let (context, handler) = loopBound.value

                    switch uri {
                    case "/reset":
                        context.close(promise: nil)
                    case "/redirect":
                        handler.answer(context, status: .permanentRedirect, location: "/sink")
                    default:
                        break
                    }
                }

            case "/early-head":
                let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: ["Content-Length": "2"])
                context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
                context.channel.setOption(.autoRead, value: false).whenFailure { _ in }

                let loopBound = NIOLoopBound((context, self), eventLoop: context.eventLoop)
                let slowFor = TimeAmount.milliseconds(Int64(UploadScenarioServer.earlyHeadSlowReadMilliseconds))
                let slowUntil = NIODeadline.now() + slowFor

                pacing = context.eventLoop.scheduleRepeatedTask(
                    initialDelay: .milliseconds(5),
                    delay: .milliseconds(5)
                ) { task in
                    let (context, handler) = loopBound.value

                    guard NIODeadline.now() < slowUntil else {
                        task.cancel()
                        handler.pacing = nil
                        context.channel.setOption(.autoRead, value: true).whenFailure { _ in }
                        context.read()
                        return
                    }

                    context.read()
                }

            default:
                break
            }
        }

        private func didReceiveBody(context: ChannelHandlerContext, bytes: Int) {
            switch uri {
            case "/sink":
                counters.withLockedValue { $0.sinkBytes += bytes }
            case "/early-head":
                counters.withLockedValue { $0.earlyHeadBytes += bytes }
            case "/reset-mid-body" where received >= 1_048_576:
                context.close(promise: nil)
            default:
                break
            }
        }

        private func didReceiveEnd(context: ChannelHandlerContext) {
            switch uri {
            case "/sink":
                answer(context, status: .ok)

            case "/early-head":
                pacing?.cancel()
                pacing = nil
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: "{}")))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                context.channel.setOption(.autoRead, value: true).whenFailure { _ in }

            case "/redirect-after-body/reset", "/redirect-after-body/sink":
                let location = uri.hasSuffix("/reset") ? "/reset-mid-body" : "/sink"
                let loopBound = NIOLoopBound((context, self), eventLoop: context.eventLoop)

                context.eventLoop.scheduleTask(in: .milliseconds(300)) {
                    let (context, handler) = loopBound.value
                    handler.answer(context, status: .temporaryRedirect, location: location)
                }

            default:
                break
            }
        }

        private func answer(_ context: ChannelHandlerContext, status: HTTPResponseStatus, location: String? = nil) {
            var headers: HTTPHeaders = ["Content-Length": "0"]

            if let location {
                headers.add(name: "Location", value: location)
            }

            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}

#endif
