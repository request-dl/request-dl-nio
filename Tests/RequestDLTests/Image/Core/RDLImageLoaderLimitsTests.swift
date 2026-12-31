//
// See LICENSE for this package's licensing information.
//

import Foundation
import Testing

@_spi(Private) @testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(UIKit) || canImport(AppKit)

#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#endif
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// What `RDLImageLoader` takes in and what it refuses: bytes that are not an image, an image
/// that declares more pixels than it may, a status that is not `2xx`, a body with no end, and the
/// disk cache that `load(url:)` writes and has to read.
@Suite(.serialized, .concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct RDLImageLoaderLimitsTests {

    // MARK: - Decoding

    @Test
    func bytesThatAreNotAnImage_areNotASuccess() async throws {
        let loader = RDLImageLoader()

        let samples: [(name: String, data: Data)] = [
            ("garbage", Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })),
            ("a PNG cut short", Data(TestImages.png(width: 64, height: 64).prefix(40))),
            ("a JPEG header and nothing else", Data(TestImages.jpegHeader)),
            ("a PDF", TestImages.pdf),
            ("an SVG", TestImages.svg),
        ]

        for sample in samples {
            await #expect(throws: RDLImageDecodingError.self, "\(sample.name)") {
                _ = try await loader.load(id: sample.name, task: StubTask(payload: sample.data))
            }

            #expect(loader.cachedImage(id: sample.name) == nil, "\(sample.name)")
        }
    }

    @Test
    func aNormalImage_loads() async throws {
        let loader = RDLImageLoader()

        let image = try await loader.load(id: "ok", task: StubTask(payload: TestImages.png(width: 64, height: 32)))

        #expect(image.size.width > 0)
    }

    @Test
    func aLargePhoto_underTheBudget_loads() async throws {
        // 8000 by 6000 is 48 million pixels, the size of a phone's main camera.
        let loader = RDLImageLoader()
        let data = TestImages.png(width: 8_000, height: 6_000)

        let image = try await loader.load(id: "photo", task: StubTask(payload: data))

        #expect(image.size.width > 0)
    }

    @Test
    func theDefaultLimits_areTheDocumentedOnes() {
        #expect(RDLImageLimits.default.maximumPixelCount == 8_192 * 8_192)
        #expect(RDLImageLimits.default.maximumByteCount == 64 * 1_048_576)
        #expect(RDLImageLimits.default.resourceTimeout == 120)
    }

    @Test
    func anImageThatDeclaresMorePixelsThanTheBudget_isRefusedBeforeItIsDecoded() async throws {
        // A real 2000 by 2000 PNG whose header says 16000 by 16000: ImageIO reads the size from
        // the header alone, so the image is refused without a bitmap being allocated for it.
        let declared = TestImages.declaring(TestImages.png(width: 2_000, height: 2_000), width: 16_000, height: 16_000)
        let loader = RDLImageLoader()

        await #expect(throws: RDLImageDecodingError.self) {
            _ = try await loader.load(id: "bomb", task: StubTask(payload: declared))
        }

        #expect(loader.cachedImage(id: "bomb") == nil)
    }

    @Test
    func theBudget_isInPixels_notInBytes() async throws {
        let loader = RDLImageLoader(
            dataCache: DataCache(diskCapacity: 1_024, suiteName: "limits-\(UUID().uuidString)"),
            memoryCacheLimit: 1_048_576,
            memoryCacheTimeToLive: 300,
            limits: .init(maximumPixelCount: 1_000_000, maximumByteCount: 1 << 20, resourceTimeout: 60)
        )

        let atTheLimit = TestImages.png(width: 1_000, height: 1_000)
        let over = TestImages.png(width: 1_001, height: 1_000)

        _ = try await loader.load(id: "at", task: StubTask(payload: atTheLimit))

        await #expect(throws: RDLImageDecodingError.self) {
            _ = try await loader.load(id: "over", task: StubTask(payload: over))
        }
    }

    // MARK: - Memory cache

    @Test
    func theCostOfAnImage_isNeverLessThanTheBytesItWasDecodedFrom() throws {
        let image = try #require(PlatformImage(data: TestImages.png(width: 4, height: 4)))

        #expect(RDLImageMemoryCache.cost(of: image) == 4 * 4 * 4)
        #expect(RDLImageMemoryCache.cost(of: image, encodedLength: 10_000) == 10_000)
    }

    #if canImport(AppKit) && !canImport(UIKit)
    @Test
    func theCostOfAnImage_countsEveryRepresentation() throws {
        let image = NSImage()

        for size in [16, 32, 64] {
            image.addRepresentation(
                try #require(NSBitmapImageRep(data: TestImages.png(width: size, height: size)))
            )
        }

        #expect(RDLImageMemoryCache.cost(of: image) == (16 * 16 + 32 * 32 + 64 * 64) * 4)
    }
    #endif

    @Test
    func theMemoryCache_keepsAtMostAFixedNumberOfEntries() throws {
        let cache = RDLImageMemoryCache(limit: 1 << 30)
        let image = try #require(PlatformImage(data: TestImages.png(width: 2, height: 2)))
        let total = RDLImageMemoryCache.maximumCount * 3

        for index in 0..<total {
            cache.insert(image, for: "entry-\(index)", origin: .url)
        }

        let kept = (0..<total).filter { cache.image(for: "entry-\($0)") != nil }.count

        #expect(kept <= RDLImageMemoryCache.maximumCount)
        #expect(kept > 0)
    }

    @Test
    func anHTTPSImageThatCameFromHTTP_isADowngrade() throws {
        let https = try #require(URL(string: "https://example.com/a.png"))
        let http = try #require(URL(string: "http://example.com/a.png"))

        #expect(RDLImageLoader.isDowngrade(from: https, to: http))
        #expect(RDLImageLoader.isDowngrade(from: https, to: URL(string: "HTTP://other.example/b.png")))
        #expect(!RDLImageLoader.isDowngrade(from: https, to: https))
        #expect(!RDLImageLoader.isDowngrade(from: http, to: https))
        #expect(!RDLImageLoader.isDowngrade(from: http, to: http))
        #expect(!RDLImageLoader.isDowngrade(from: https, to: nil))
    }

    // MARK: - Keys

    @Test
    func urlsOfOneResource_haveOneKey() {
        let reference = RDLImageLoader.key(for: URL(string: "http://example.com/a.png?x=1")!)

        for text in [
            "HTTP://EXAMPLE.com/a.png?x=1",
            "http://example.com:80/a.png?x=1",
            "http://example.com/a.png?x=1#top",
            "http://user:secret@example.com/a.png?x=1",
        ] {
            #expect(RDLImageLoader.key(for: URL(string: text)!) == reference, "\(text)")
        }

        #expect(RDLImageLoader.key(for: URL(string: "https://example.com:443/a")!) == "https://example.com/a")
        #expect(RDLImageLoader.key(for: URL(string: "http://example.com")!) == "http://example.com/")
    }

    @Test
    func urlsOfAnotherResource_haveAnotherKey() {
        let reference = RDLImageLoader.key(for: URL(string: "http://example.com/a.png?x=1")!)

        for text in [
            "https://example.com/a.png?x=1",
            "http://example.com:8080/a.png?x=1",
            "http://example.com/A.png?x=1",
            "http://example.com/a.png?x=2",
            "http://example.org/a.png?x=1",
        ] {
            #expect(RDLImageLoader.key(for: URL(string: text)!) != reference, "\(text)")
        }

        #expect(RDLImageLoader.key(for: URL(string: "http://[::1]:80/a")!) == "http://[::1]/a")
    }

    @Test
    func cachedImage_forAURL_answersToEveryWritingOfTheSameURL() async throws {
        let loader = RDLImageLoader()
        let image = try await loader.load(
            origin: .url,
            id: RDLImageLoader.key(for: URL(string: "http://example.com/a.png")!),
            task: StubTask(payload: TestImages.png(width: 2, height: 2))
        )

        #expect(loader.cachedImage(url: URL(string: "HTTP://Example.com:80/a.png#x")!) === image)

        loader.removeCachedImage(url: URL(string: "http://EXAMPLE.com/a.png")!)

        #expect(loader.cachedImage(url: URL(string: "http://example.com/a.png")!) == nil)
    }
}

// MARK: - Helpers

private struct StubTask: RequestTask {

    let payload: Data

    func result() async throws -> TaskResult<Data> {
        TaskResult(
            head: ResponseHead(
                url: nil,
                status: .init(code: 200, reason: "OK"),
                version: .init(minor: 1, major: 1),
                headers: HTTPHeaders(),
                isKeepAlive: false
            ),
            payload: payload
        )
    }
}

extension RDLImageLoader {

    fileprivate static func testing(
        maximumByteCount: Int = RDLImageLimits.default.maximumByteCount,
        resourceTimeout: Int64 = RDLImageLimits.default.resourceTimeout
    ) -> RDLImageLoader {
        RDLImageLoader(
            dataCache: DataCache(diskCapacity: 10 << 20, suiteName: "limits-\(UUID().uuidString)"),
            memoryCacheLimit: 64 << 20,
            memoryCacheTimeToLive: 300,
            limits: .init(
                maximumPixelCount: RDLImageLimits.default.maximumPixelCount,
                maximumByteCount: maximumByteCount,
                resourceTimeout: resourceTimeout
            )
        )
    }
}

/// Images that are built, not bundled.
private enum TestImages {

    /// A blank gray image: a few hundred bytes whatever its size.
    static func png(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!

        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)

        return output as Data
    }

    /// `png` with another size in its header. The data is the one of the real image, so it is not
    /// a picture of that size, only something that says it is.
    static func declaring(_ png: Data, width: UInt32, height: UInt32) -> Data {
        var bytes = [UInt8](png)

        // The signature takes 8 bytes, the length and the type of the chunk 8 more: the width and
        // the height are the next 8, and the checksum of the chunk follows its 13 bytes of data.
        func put(_ value: UInt32, at offset: Int) {
            for index in 0..<4 {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * index))
            }
        }

        put(width, at: 16)
        put(height, at: 20)
        put(crc32(Array(bytes[12..<29])), at: 29)

        return Data(bytes)
    }

    static let jpegHeader: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01]

    static let pdf = Data(
        """
        %PDF-1.4
        1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
        2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
        3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj
        trailer<</Root 1 0 R>>
        %%EOF
        """.utf8
    )

    static let svg = Data(
        "<svg xmlns='http://www.w3.org/2000/svg' width='100' height='100'><rect width='100' height='100'/></svg>".utf8
    )

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF

        for byte in bytes {
            crc ^= UInt32(byte)

            for _ in 0..<8 {
                crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }

        return ~crc
    }
}

#if canImport(NIOCore)

import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// A plain-HTTP server for what a hostile or broken image host does: answers with a status and
/// a body, announces a body it does not send, sends one with no end, or sends one a byte at a
/// time. It counts the requests for each path and the connections the client closed.
private final class ImageServer: Sendable {

    enum Behavior: Sendable {
        case fixed(status: Int, headers: [(String, String)] = [], body: Data)
        case announced(length: Int)
        case endless
        case trickle
    }

    fileprivate struct State {
        var behaviors: [String: Behavior] = [:]
        var hits: [String: Int] = [:]
        var closed = 0
    }

    fileprivate let state = NIOLockedValueBox(State())

    private let group: MultiThreadedEventLoopGroup
    private let channel: Channel
    let port: Int

    var origin: String { "http://127.0.0.1:\(port)" }

    var closedConnections: Int { state.withLockedValue { $0.closed } }

    init() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let holder = NIOLockedValueBox<ImageServer?>(nil)

        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(Handler(holder.withLockedValue { $0 }!))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        self.group = group
        self.channel = channel
        self.port = channel.localAddress?.port ?? 0
        holder.withLockedValue { $0 = self }
    }

    func serve(_ path: String, _ behavior: Behavior) {
        state.withLockedValue { $0.behaviors[path] = behavior }
    }

    func hits(_ path: String) -> Int {
        state.withLockedValue { $0.hits[path, default: 0] }
    }

    func shutdown() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {

        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private let server: ImageServer
        private var uri: String?
        private var isOpen = true

        init(_ server: ImageServer) {
            self.server = server
        }

        func channelInactive(context: ChannelHandlerContext) {
            isOpen = false
            server.state.withLockedValue { $0.closed += 1 }
            context.fireChannelInactive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                uri = head.uri

            case .body:
                break

            case .end:
                guard let uri else {
                    return
                }

                let path = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? uri

                let behavior = server.state.withLockedValue { state -> Behavior? in
                    state.hits[path, default: 0] += 1
                    return state.behaviors[path]
                }

                respond(to: behavior, context: context)
            }
        }

        private func respond(to behavior: Behavior?, context: ChannelHandlerContext) {
            switch behavior {
            case .fixed(let status, let extra, let body)?:
                var headers = NIOHTTP1.HTTPHeaders()
                headers.add(name: "Content-Length", value: String(body.count))
                headers.add(name: "Content-Type", value: "image/png")
                headers.add(name: "Date", value: Self.httpDate())

                for (name, value) in extra {
                    headers.add(name: name, value: value)
                }

                let head = HTTPResponseHead(version: .http1_1, status: .init(statusCode: status), headers: headers)
                context.write(wrapOutboundOut(.head(head)), promise: nil)
                context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: body)))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)

            case .announced(let length)?:
                send(head: ["Content-Length": String(length)], context: context)
                stream(context: context, chunk: 1_024, every: .milliseconds(10), remaining: 10)

            case .endless?:
                send(head: ["Transfer-Encoding": "chunked"], context: context)
                stream(context: context, chunk: 65_536, every: .milliseconds(1), remaining: .max)

            case .trickle?:
                send(head: ["Content-Length": String(1 << 30)], context: context)
                stream(context: context, chunk: 1, every: .milliseconds(100), remaining: .max)

            case nil:
                let head = HTTPResponseHead(
                    version: .http1_1,
                    status: .notFound,
                    headers: NIOHTTP1.HTTPHeaders([("Content-Length", "0")])
                )
                context.write(wrapOutboundOut(.head(head)), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            }
        }

        private static func httpDate() -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            return formatter.string(from: Date())
        }

        private func send(head fields: [String: String], context: ChannelHandlerContext) {
            var headers = NIOHTTP1.HTTPHeaders()

            for (name, value) in fields {
                headers.add(name: name, value: value)
            }

            headers.add(name: "Content-Type", value: "image/png")

            context.writeAndFlush(
                wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                promise: nil
            )
        }

        private func stream(context: ChannelHandlerContext, chunk: Int, every: TimeAmount, remaining: Int) {
            guard isOpen, remaining > 0, context.channel.isActive else {
                return
            }

            let buffer = ByteBuffer(repeating: 0, count: chunk)
            let eventLoop = context.eventLoop
            let loopBoundContext = NIOLoopBound(context, eventLoop: eventLoop)

            context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer)))).whenSuccess { [self] in
                eventLoop.scheduleTask(in: every) { [self] in
                    stream(
                        context: loopBoundContext.value,
                        chunk: chunk,
                        every: every,
                        remaining: remaining - 1
                    )
                }
            }
        }
    }
}

private func withImageServer(_ body: (ImageServer) async throws -> Void) async throws {
    let server = try await ImageServer()

    do {
        try await body(server)
    } catch {
        await server.shutdown()
        throw error
    }

    await server.shutdown()
}

@Suite(.serialized, .concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct RDLImageLoaderServerLimitsTests {

    @Test
    func aResponseThatIsNot2xx_isNotAnImage_whateverItsBody() async throws {
        try await withImageServer { server in
            let png = TestImages.png(width: 8, height: 8)
            server.serve("/missing", .fixed(status: 404, body: png))
            server.serve("/broken", .fixed(status: 500, body: png))
            server.serve("/found", .fixed(status: 200, body: png))

            let loader = RDLImageLoader.testing()

            for path in ["/missing", "/broken"] {
                let url = try #require(URL(string: server.origin + path))

                await #expect(throws: InvalidStatusCodeError<TaskResult<Data>>.self, "\(path)") {
                    _ = try await loader.load(url: url)
                }

                #expect(loader.cachedImage(url: url) == nil, "\(path)")
            }

            let url = try #require(URL(string: server.origin + "/found"))
            _ = try await loader.load(url: url)
            #expect(loader.cachedImage(url: url) != nil)
        }
    }

    @Test
    func loadURL_readsTheDiskCacheItWrites() async throws {
        try await withImageServer { server in
            server.serve(
                "/avatar.png",
                .fixed(
                    status: 200,
                    headers: [("Cache-Control", "max-age=3600")],
                    body: TestImages.png(width: 8, height: 8)
                )
            )

            let loader = RDLImageLoader.testing()
            let url = try #require(URL(string: server.origin + "/avatar.png"))

            _ = try await loader.load(url: url)

            // The entry is finished a moment after the body is, not before the call returns.
            try await eventually(timeout: 30) {
                await loader.dataCache.getCachedData(forKey: url.absoluteString, policy: .disk) != nil
            }

            // The copy in memory is not what answers the second call: the request is made again, and
            // it is the response on disk, still fresh, that answers it.
            loader.removeAllCachedImages()
            let second = try await loader.load(url: url)

            #expect(second.size.width > 0)
            #expect(server.hits("/avatar.png") == 1)

            await loader.dataCache.removeAll()
        }
    }

    @Test(arguments: ["/broken.png", "/broken-with-query.png?size=2"])
    func loadURL_removesFromTheDiskCacheWhatItCouldNotDecode(target: String) async throws {
        try await withImageServer { server in
            let path = String(target.prefix { $0 != "?" })

            // A real PNG that declares more pixels than the budget: stored as any image is, and
            // refused every time it is decoded.
            let declared = TestImages.declaring(
                TestImages.png(width: 64, height: 64),
                width: 16_000,
                height: 16_000
            )

            server.serve(path, .fixed(status: 200, headers: [("Cache-Control", "max-age=3600")], body: declared))

            let loader = RDLImageLoader.testing()
            let url = try #require(URL(string: server.origin + target))

            await #expect(throws: RDLImageDecodingError.self) {
                _ = try await loader.load(url: url)
            }

            // Left on disk, the first answer would be served again for an hour.
            try await Task.sleep(nanoseconds: 300_000_000)

            try await eventually(timeout: 30) {
                await loader.dataCache.getCachedData(forKey: url.absoluteString, policy: .disk) == nil
            }

            await #expect(throws: RDLImageDecodingError.self) {
                _ = try await loader.load(url: url)
            }

            #expect(server.hits(path) == 2)

            await loader.dataCache.removeAll()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBodyThatAnnouncesMoreThanTheCap_isRefusedAtOnce_andTheTransferEnds() async throws {
        try await withImageServer { server in
            server.serve("/big", .announced(length: 50_000_000))

            let loader = RDLImageLoader.testing(maximumByteCount: 100_000)
            let url = try #require(URL(string: server.origin + "/big"))

            await #expect(throws: RDLImageDecodingError.self) {
                _ = try await loader.load(url: url)
            }

            try await eventually(timeout: 30) { server.closedConnections >= 1 }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBodyWithNoEnd_isStoppedAtTheCap() async throws {
        try await withImageServer { server in
            server.serve("/endless", .endless)

            let loader = RDLImageLoader.testing(maximumByteCount: 1 << 20)
            let url = try #require(URL(string: server.origin + "/endless"))

            await #expect(throws: RDLImageDecodingError.self) {
                _ = try await loader.load(url: url)
            }

            // The server was not left sending to a client that has stopped reading.
            try await eventually(timeout: 30) { server.closedConnections >= 1 }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBodyThatNeverEnds_isStoppedByTheTotalDeadline_evenWhenItIsNeverIdle() async throws {
        try await withImageServer { server in
            server.serve("/trickle", .trickle)

            let loader = RDLImageLoader.testing(resourceTimeout: 2)
            let url = try #require(URL(string: server.origin + "/trickle"))

            await #expect(throws: ResourceTimeoutError.self) {
                _ = try await loader.load(url: url)
            }

            try await eventually(timeout: 30) { server.closedConnections >= 1 }
        }
    }
}

#endif

#endif
