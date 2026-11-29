//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import SwiftAsyncStream
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(NIOCore)

/// What a stored response that is asked about does to the execution it belongs to: its read
/// timeout, the states a monitor is told, and what is left when the response is read late, never
/// read, read twice or cancelled. The `304` that ends before anybody reads the response is the
/// reason for most of them: its end is held back until the response is read.
struct CacheConditionalLifecycleTests {

    // MARK: - Private methods

    private func makeCache() async -> DataCache {
        let cache = DataCache(suiteName: UUID().uuidString)
        await cache.removeAll()
        cache.memoryCapacity = 8 * 1_024 * 1_024
        cache.diskCapacity = 8 * 1_024 * 1_024
        return cache
    }

    private func store(_ body: String, path: String, server: ScriptedServer, cache: DataCache) async {
        let headers = [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")]

        await cache.setCachedData(
            CachedData(
                cachedResponse: CachedResponse(
                    response: .init(
                        url: "",
                        status: .init(code: 200, reason: "OK"),
                        version: .init(minor: 1, major: 1),
                        headers: (headers + [("Content-Length", String(body.utf8.count))])
                            .map { .init(name: $0.0, value: $0.1) },
                        isKeepAlive: true
                    ),
                    policy: .all,
                    date: Date().addingTimeInterval(-100)
                ),
                buffer: await Internals.DataBuffer(Data(body.utf8))
            ),
            forKey: server.origin + path
        )
    }

    /// `/a` redirects to `/b`, which answers `304` to the stored validators, so what `/a` was
    /// asked about cannot be given and the request is made again. `/c` answers `304` itself, and is
    /// served what is stored.
    private func server() async throws -> ScriptedServer {
        try await ScriptedServer { received in
            if received.uri == "/a" {
                return .redirect(301, to: "/b")
            }

            return received.header("If-None-Match") != nil
                ? .init(status: 304, headers: [], body: "")
                : .init(status: 200, headers: [], body: "target")
        }
    }

    private static func read(_ response: AsyncResponse) async throws -> Int {
        var count = 0

        for try await step in response {
            if case .download(let step) = step {
                count += try await step.bytes.collect().count
            }
        }

        return count
    }

    private static func readInACancelledTask(_ response: AsyncResponse) async {
        let reading = _Concurrency.Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await read(response)
        }

        _ = await reading.result
    }

    private func upload(
        _ path: String,
        from server: ScriptedServer,
        cache: DataCache,
        executor: TransferTestExecutor,
        monitor: RecordingMonitor,
        readTimeout: Int64 = 900
    ) async throws -> AsyncResponse {
        try await UploadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path(path)

            executor.pinnedSession
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(readTimeout), for: .read)
        }
        .monitor(monitor)
        .result()
    }

    private final class Stall: @unchecked Sendable {

        var startedAt: ContinuousClock.Instant? {
            lock.withLock { _startedAt }
        }

        private let lock = SwiftAsyncStream.Lock()
        private var _startedAt: ContinuousClock.Instant?

        func begin() {
            lock.withLock { _startedAt = _startedAt ?? .now }
        }
    }

    // MARK: - A response that is read late

    /// Nothing is owed by the server while the `304` waits for whoever reads the response, so the
    /// read timeout does not run out and the execution does not end before it is read.
    @Test(arguments: TransferTestExecutor.allCases, ["/a", "/c"])
    func aResponseReadLate_isNotEndedByTheReadTimeoutWhileItWaits(
        executor: TransferTestExecutor,
        path: String
    ) async throws {
        // Given
        let server = try await server()
        let cache = await makeCache()
        await store("stored", path: path, server: server, cache: cache)
        let monitor = RecordingMonitor()

        let response = try await upload(
            path,
            from: server,
            cache: cache,
            executor: executor,
            monitor: monitor,
            readTimeout: 1
        )

        // When: it is read well after the read timeout.
        try await _Concurrency.Task.sleep(nanoseconds: 2_500_000_000)
        let statesBeforeTheRead = monitor.states()

        let count = try await Self.read(response)
        try await eventually(timeout: 10) { monitor.hasEnded }

        let wire = server.requests.map(\.uri)
        await server.shutdown()

        // Then
        #expect(statesBeforeTheRead == ["started"])
        #expect(count == (path == "/a" ? "target".utf8.count : "stored".utf8.count))
        #expect(monitor.states() == ["started", "finished"])
        #expect(wire == (path == "/a" ? ["/a", "/b", "/a", "/b"] : ["/c"]))
    }

    /// A read that is cancelled before it starts makes nothing: the request is not made again for it.
    /// The response is still held by whoever has it, as any response that nobody has read, and ends
    /// the execution when it is let go.
    @Test(arguments: TransferTestExecutor.allCases)
    func aReadThatIsCancelledBeforeItStarts_makesNothingAndTheExecutionEndsWhenTheResponseIsLetGo(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let server = try await server()
        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)
        let monitor = RecordingMonitor()

        var response: AsyncResponse? = try await upload(
            "/a",
            from: server,
            cache: cache,
            executor: executor,
            monitor: monitor,
            readTimeout: 30
        )

        try await eventually(timeout: 10) { server.requests.count >= 2 }

        // When
        await Self.readInACancelledTask(response!)
        let statesWhileHeld = monitor.states()
        response = nil

        // Then
        try await eventually(timeout: 5) { monitor.hasEnded }
        let wire = server.requests.map(\.uri)
        await server.shutdown()

        #expect(statesWhileHeld == ["started"])
        #expect(wire == ["/a", "/b"])
        // However the response went, cancelled with its reader or let go, it ended once.
        #expect(monitor.states().count == 2)
        #expect(["finished", "failed"].contains(monitor.states().last))
    }

    // MARK: - A request made again that waits for a connection

    /// The wait for a place in the line is not time the server was silent, and what follows it is
    /// bounded by the read timeout, as it is for the first request.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainThatWaitsForAConnection_isBoundedByTheReadTimeoutAfterIt(
        executor: TransferTestExecutor
    ) async throws {
        // Given: one connection, which another request holds while the first is asked about.
        let stall = Stall()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            case "/slow":
                Thread.sleep(forTimeInterval: 3)
                return .init(status: 200, headers: [], body: "slow")
            default:
                if received.header("If-None-Match") != nil {
                    Thread.sleep(forTimeInterval: 0.6)
                    return .init(status: 304, headers: [], body: "")
                }

                // The answer to the request made again stalls.
                stall.begin()
                Thread.sleep(forTimeInterval: 8)
                return .init(status: 200, headers: [], body: "late")
            }
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)

        @PropertyBuilder
        func session() -> some Property {
            executor.pinnedSession
                .maximumConcurrentConnections(1)
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(1), for: .read)
        }

        let clock = ContinuousClock()

        let first = _Concurrency.Task { () -> Int in
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/a")
                session()
            }
            .extractPayload()
            .result()
            .count
        }

        try await _Concurrency.Task.sleep(nanoseconds: 250_000_000)

        let second = _Concurrency.Task { () -> Int in
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/slow")
                session()
            }
            .extractPayload()
            .result()
            .count
        }

        // When
        let outcome = await first.result
        let endedAt = clock.now
        _ = await second.result
        await server.shutdown()

        // Then: ended by the read timeout soon after the stall began, not when the server was done.
        if case .success = outcome {
            Issue.record("The request made again was not bounded by the read timeout")
        }

        let startedAt = try #require(stall.startedAt)
        #expect(endedAt - startedAt < .seconds(4), "\(endedAt - startedAt)")
    }

    /// A request made again that is cancelled while it waits for a connection ends the execution,
    /// though no exchange of it ever existed.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainThatIsCancelledWhileItWaits_endsTheExecution(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            case "/slow":
                Thread.sleep(forTimeInterval: 4)
                return .init(status: 200, headers: [], body: "slow")
            default:
                if received.header("If-None-Match") != nil {
                    Thread.sleep(forTimeInterval: 0.6)
                    return .init(status: 304, headers: [], body: "")
                }

                return .init(status: 200, headers: [], body: "late")
            }
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)
        let monitor = RecordingMonitor()

        @PropertyBuilder
        func session() -> some Property {
            executor.pinnedSession
                .maximumConcurrentConnections(1)
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(30), for: .read)
        }

        let first = _Concurrency.Task { () -> Int in
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/a")
                session()
            }
            .monitor(monitor)
            .extractPayload()
            .result()
            .count
        }

        try await _Concurrency.Task.sleep(nanoseconds: 250_000_000)

        let second = _Concurrency.Task { () -> Int in
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/slow")
                session()
            }
            .extractPayload()
            .result()
            .count
        }

        // When: the first is cancelled while its request made again waits behind the second.
        try await _Concurrency.Task.sleep(nanoseconds: 2_000_000_000)
        first.cancel()
        _ = await first.result
        _ = await second.result

        // Then
        try await eventually(timeout: 5) { monitor.hasEnded }
        await server.shutdown()

        #expect(monitor.states().last == "failed")
    }

    // MARK: - A stored response that is served

    /// The common case, with the end of the `304` held back until it is read: the execution ends
    /// as it always did.
    @Test(arguments: TransferTestExecutor.allCases)
    func aStoredResponseThatIsServed_endsTheExecutionAsFinished(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await server()
        let cache = await makeCache()
        await store("stored", path: "/c", server: server, cache: cache)
        let monitor = RecordingMonitor()

        // When
        let response = try await upload("/c", from: server, cache: cache, executor: executor, monitor: monitor)
        let count = try await Self.read(response)
        try await eventually(timeout: 10) { monitor.hasEnded }
        await server.shutdown()

        // Then
        #expect(count == "stored".utf8.count)
        #expect(monitor.states() == ["started", "finished"])
    }

    /// A body that is read slowly is not cut by the read timeout: what feeds it is the client's
    /// own store, and a reader that has not caught up is the client holding it back.
    @Test(arguments: TransferTestExecutor.allCases)
    func aServedBodyThatIsReadSlowly_isNotCutByTheReadTimeout(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await server()
        let cache = await makeCache()
        let body = String(repeating: "q", count: 3_000_000)
        await store(body, path: "/c", server: server, cache: cache)

        // When: the first chunk is read, and the rest comes after longer than the read timeout.
        let result = try await DownloadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/c")

            executor.pinnedSession
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(1), for: .read)
        }
        .result()

        var count = 0

        for try await chunk in result.payload {
            count += chunk.count

            if count == chunk.count {
                try await _Concurrency.Task.sleep(nanoseconds: 2_500_000_000)
            }
        }

        await server.shutdown()

        // Then
        #expect(count == body.utf8.count)
    }

    // MARK: - A response that is iterated twice

    /// What was decided for the `304` is not decided again: the request is not made a second time.
    @Test(arguments: TransferTestExecutor.allCases, ["/a", "/c"])
    func aResponseIteratedTwice_doesNotMakeTheRequestAgain(executor: TransferTestExecutor, path: String) async throws {
        // Given
        let server = try await server()
        let cache = await makeCache()
        await store("stored", path: path, server: server, cache: cache)
        let monitor = RecordingMonitor()

        let response = try await upload(path, from: server, cache: cache, executor: executor, monitor: monitor)

        // When
        _ = try await Self.read(response)
        let afterFirst = server.requests.map(\.uri)
        _ = try? await Self.read(response)
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)

        let wire = server.requests.map(\.uri)
        await server.shutdown()

        // Then
        #expect(wire == afterFirst)
        #expect(monitor.transactions.count == afterFirst.count)
    }

    // MARK: - A 304 that names another entity

    /// The origin said the current entity is another one, so what is stored is outdated, and the
    /// next request does not ask about it again.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304ThatNamesAnotherEntity_removesTheStoredResponse(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            received.header("If-None-Match") != nil
                ? .init(status: 304, headers: [("ETag", "\"v2\"")], body: "")
                : .init(status: 200, headers: [("Cache-Control", "no-store")], body: "new")
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)

        func fetch() async throws {
            _ = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/a")

                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(.returnCachedDataElseLoad)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .extractPayload()
            .result()
        }

        // When
        try await fetch()
        try await fetch()

        let wire = server.requests.map { $0.header("If-None-Match") ?? "-" }
        await server.shutdown()

        // Then: the first asked, and was answered again; the second was plain.
        #expect(wire == ["\"v1\"", "-", "-"])
    }
}

#endif
