//
// See LICENSE for this package's licensing information.
//

@_spi(Testing) import RequestDLInternals
@_spi(Testing) import SwiftAsyncStream
import Testing

// `Thread` is in Foundation, not in FoundationEssentials, which is what Linux imports first.
import class Foundation.Thread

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

    // MARK: - Private properties

    /// The budgets the tests of a request made again that waits are run with. The resource one
    /// starts with the first request, which has to wait for the connection before it is asked
    /// anything, so it leaves room for that; what they measure is what comes after.
    private static let shortReadTimeout: Int64 = 2

    /// The read timeout of the tests of a response that is read late, and how long they wait before
    /// they read it: longer than the timeout by the same amount whatever the timeout is.
    private static let lateReadTimeout: Int64 = 2
    private static let lateDelay: UInt64 = 4_500_000_000
    private static let shortResourceTimeout: Int64 = 6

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

    /// The answer that never comes, as far as the request that waits for it is concerned.
    private final class Stall: @unchecked Sendable {

        var startedAt: ContinuousClock.Instant? {
            lock.withLock { _startedAt }
        }

        var isReleased: Bool {
            lock.withLock { _isReleased }
        }

        private let lock = SwiftAsyncStream.Lock()
        private var _startedAt: ContinuousClock.Instant?
        private var _isReleased = false

        func hold(until gate: ServerGate) {
            lock.withLock { _startedAt = _startedAt ?? .now }
            gate.wait()
            lock.withLock { _isReleased = true }
        }
    }

    private func waiting(_ count: Int, in provider: String, step: String, server: ScriptedServer) async throws {
        do {
            try await line(of: provider).waitForWaiters(count, timeout: 30)
        } catch {
            throw WaitFailure(step: step, wire: server.requests.map(\.uri), error: "\(error)")
        }
    }

    private struct WaitFailure: Error, CustomStringConvertible {
        let step: String
        let wire: [String]
        let error: String

        var description: String {
            "\(step): \(error), wire \(wire)"
        }
    }

    /// The line for the connection that `provider` is capped to one of.
    private func line(of provider: String) throws -> AsyncCancellableSemaphore {
        try #require(
            Internals.ClientManager.shared
                .throttledExecutor(provider: Session(provider).provider, maximumConcurrentConnections: 1)
                .semaphoreForTesting
        )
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
            readTimeout: Self.lateReadTimeout
        )

        // When: it is read well after the read timeout.
        try await _Concurrency.Task.sleep(nanoseconds: Self.lateDelay)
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

    /// The request made again has the whole read timeout to be answered, whenever the response is
    /// read: what was left of the budget when the reader came back is not what it is owed.
    @Test(arguments: TransferTestExecutor.allCases, [3.0, 3.8, 4.8])
    func aRequestMadeAgainAfterALateRead_hasTheWholeReadTimeout(
        executor: TransferTestExecutor,
        delay: Double
    ) async throws {
        // Given: an answer that takes less than the read timeout, though not by much.
        let server = try await ScriptedServer { received in
            if received.uri == "/a" {
                return .redirect(301, to: "/b")
            }

            if received.header("If-None-Match") != nil {
                return .init(status: 304, headers: [], body: "")
            }

            Thread.sleep(forTimeInterval: 1.4)
            return .init(status: 200, headers: [], body: "target")
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)
        let monitor = RecordingMonitor()

        let response = try await upload(
            "/a",
            from: server,
            cache: cache,
            executor: executor,
            monitor: monitor,
            readTimeout: Self.lateReadTimeout
        )

        // When: it is read later than the read timeout, at a point of the timeout's own cycle that
        // the three delays choose differently.
        try await _Concurrency.Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        let count = try await Self.read(response)
        try await eventually(timeout: 10) { monitor.hasEnded }
        await server.shutdown()

        // Then
        #expect(count == "target".utf8.count)
        #expect(monitor.states() == ["started", "finished"])
    }

    // MARK: - A request made again that waits for a connection

    /// What the next tests have in common: the only connection is held by one request while the
    /// request that is asked about, and a third one behind it, wait for it. The first of them is
    /// answered at once when its turn comes, and its `304` gives the connection to the third, so
    /// its request made again waits behind it. Each step waits for what the one before it did, not
    /// for a time, and no server holds back the answer of a request that has a read timeout: a
    /// short one would be spent by the wait on a machine that is busy.
    ///
    /// The cap is of a provider of its own: another test that is capped to one connection through
    /// the default provider, which runs at the same time, would be in this line.
    private struct Line {

        let server: ScriptedServer
        let first: _Concurrency.Task<Int, any Error>
        let third: _Concurrency.Task<Int, any Error>
        let slow: ServerGate

        /// Ends when the request that holds the connection has been answered.
        func release() async {
            slow.open()
            _ = await third.result
        }
    }

    private func queueTheRequestMadeAgain(
        executor: TransferTestExecutor,
        monitor: RecordingMonitor?,
        readTimeout: Int64,
        resourceTimeout: Int64? = nil,
        stall: Stall? = nil,
        stalled: ServerGate? = nil
    ) async throws -> Line {
        let provider = "com.requestdl.tests.cache-lifecycle.\(UUID())"
        let hold = ServerGate()
        let slow = ServerGate()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            case "/hold":
                hold.wait()
                return .init(status: 200, headers: [], body: "hold")
            case "/slow":
                slow.wait()
                return .init(status: 200, headers: [], body: "slow")
            default:
                if received.header("If-None-Match") != nil {
                    return .init(status: 304, headers: [], body: "")
                }

                // The answer to the request made again.
                if let stall, let stalled {
                    stall.hold(until: stalled)
                }

                return .init(status: 200, headers: [], body: "late")
            }
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)

        // The budgets are the first request's: the ones that hold the connection are not the test
        // of anything, and ending them early would free the connection.
        @PropertyBuilder
        func session(isTheFirst: Bool) -> some Property {
            executor.pinnedSession(provider: provider)
                .maximumConcurrentConnections(1)
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(isTheFirst ? readTimeout : 600), for: .read)

            if let resourceTimeout, isTheFirst {
                Timeout(.seconds(resourceTimeout), for: .resource)
            }
        }

        func request(_ path: String) -> _Concurrency.Task<Int, any Error> {
            _Concurrency.Task { () -> Int in
                let task = DataTask {
                    BaseURL(.http, host: "127.0.0.1:\(server.port)")
                    Path(path)
                    session(isTheFirst: path == "/a")
                }

                if path == "/a", let monitor {
                    return try await task.monitor(monitor).extractPayload().result().count
                }

                return try await task.extractPayload().result().count
            }
        }

        // One request has the connection, and the one that asks about what is stored waits for it,
        // and then a third.
        let holder = request("/hold")
        try await eventually(timeout: 30) { server.requests.contains { $0.uri == "/hold" } }

        let first = request("/a")
        try await waiting(1, in: provider, step: "first", server: server)

        let third = request("/slow")
        try await waiting(2, in: provider, step: "third", server: server)

        // The first one is answered when it is let in, and the connection goes to the third, so the
        // first makes its request again behind it.
        hold.open()
        _ = await holder.result
        try await eventually(timeout: 30) { server.requests.contains { $0.uri == "/slow" } }
        try await waiting(1, in: provider, step: "made again", server: server)

        return Line(server: server, first: first, third: third, slow: slow)
    }

    /// The wait for a place in the line is not time the server was silent, and what follows it is
    /// bounded by the read timeout, as it is for the first request.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainThatWaitsForAConnection_isBoundedByTheReadTimeoutAfterIt(
        executor: TransferTestExecutor
    ) async throws {
        // Given: the request made again has waited for the connection for longer than its read timeout.
        let stall = Stall()
        let stalled = ServerGate()

        let line = try await queueTheRequestMadeAgain(
            executor: executor,
            monitor: nil,
            readTimeout: Self.shortReadTimeout,
            stall: stall,
            stalled: stalled
        )

        try await _Concurrency.Task.sleep(nanoseconds: UInt64(Self.shortReadTimeout + 1) * 1_000_000_000)

        // When: the connection is free, and the server then does not answer.
        await line.release()
        let outcome = await line.first.result
        let wasStillStalled = !stall.isReleased

        stalled.open()
        await line.server.shutdown()

        // Then: it ended by the read timeout while the server was still silent, not when it answered.
        if case .success = outcome {
            Issue.record("The request made again was not bounded by the read timeout")
        }

        #expect(stall.startedAt != nil)
        #expect(wasStillStalled)
    }

    /// A request made again that is cancelled while it waits for a connection ends the execution,
    /// though no exchange of it ever existed.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainThatIsCancelledWhileItWaits_endsTheExecution(executor: TransferTestExecutor) async throws {
        // Given
        let monitor = RecordingMonitor()

        let line = try await queueTheRequestMadeAgain(
            executor: executor,
            monitor: monitor,
            readTimeout: 30
        )

        // When: the first is cancelled while its request made again waits behind the third.
        let clock = ContinuousClock()
        let cancelledAt = clock.now
        line.first.cancel()
        _ = await line.first.result
        let took = clock.now - cancelledAt
        await line.release()

        // Then
        try await eventually(timeout: 10) { monitor.hasEnded }
        let wire = line.server.requests.map(\.uri)
        await line.server.shutdown()

        #expect(monitor.states().last == "failed")
        // Nothing was made again for it, and the third request was the one that got the connection.
        #expect(wire == ["/hold", "/a", "/b", "/slow"])
        // It did not wait for the connection: the third request was held until the first had ended.
        #expect(took < .seconds(10), "\(took)")
    }

    /// The time of the whole request runs out while its request made again waits for a connection:
    /// it ends then, as a failure, and nothing is made again for it.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainThatRunsOutOfTimeWhileItWaits_endsTheExecutionAsFailed(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let monitor = RecordingMonitor()

        let line = try await queueTheRequestMadeAgain(
            executor: executor,
            monitor: monitor,
            readTimeout: 30,
            resourceTimeout: Self.shortResourceTimeout
        )

        // When: nothing frees the connection until the test does.
        let clock = ContinuousClock()
        let waitedAt = clock.now
        let outcome = await line.first.result
        let took = clock.now - waitedAt
        await line.release()

        // Then
        try await eventually(timeout: 10) { monitor.hasEnded }
        let wire = line.server.requests.map(\.uri)
        await line.server.shutdown()

        guard case .failure(let error) = outcome else {
            Issue.record("The request was not ended by the time it had")
            return
        }

        #expect(error is ResourceTimeoutError, "\(error)")
        #expect(took < .seconds(20), "\(took)")
        #expect(monitor.states().last == "failed")
        #expect(wire == ["/hold", "/a", "/b", "/slow"])
    }

    /// Two readers of one response that has not been read meet the `304` together, and the request
    /// made again is the work of both of them. One of them being cancelled leaves it to the other:
    /// it is cancelled with the last reader that waits for it.
    @Test(arguments: TransferTestExecutor.allCases)
    func aReaderThatIsCancelled_leavesTheRequestMadeAgainToTheOtherReaderOfTheResponse(
        executor: TransferTestExecutor
    ) async throws {
        // Given: the connection is held by another request, and the first reader's request made again
        // waits for it.
        let provider = "com.requestdl.tests.cache-lifecycle.\(UUID())"
        let slow = ServerGate()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            case "/slow":
                slow.wait()
                return .init(status: 200, headers: [], body: "slow")
            default:
                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [], body: "late")
            }
        }

        let cache = await makeCache()
        await store("stored", path: "/a", server: server, cache: cache)
        let monitor = RecordingMonitor()

        @PropertyBuilder
        func session() -> some Property {
            executor.pinnedSession(provider: provider)
                .maximumConcurrentConnections(1)
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)

            Timeout(.seconds(600), for: .read)
        }

        let response = try await UploadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/a")
            session()
        }
        .monitor(monitor)
        .result()

        let third = _Concurrency.Task { () -> Int in
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/slow")
                session()
            }
            .extractPayload()
            .result()
            .count
        }

        try await eventually(timeout: 30) { server.requests.contains { $0.uri == "/slow" } }

        let readerOne = _Concurrency.Task { try await Self.read(response) }
        try await waiting(1, in: provider, step: "reader one", server: server)

        let readerTwo = _Concurrency.Task { try await Self.read(response) }
        try await _Concurrency.Task.sleep(nanoseconds: 500_000_000)

        // When: the second one is cancelled while the first still waits.
        readerTwo.cancel()
        _ = await readerTwo.result

        slow.open()
        _ = await third.result
        let first = await readerOne.result

        try await eventually(timeout: 10) { monitor.hasEnded }
        let wire = server.requests.map(\.uri)
        await server.shutdown()

        // Then: the first got what the request made again answered.
        guard case .success(let count) = first else {
            Issue.record("The reader that was not cancelled was ended: \(first)")
            return
        }

        #expect(count == "late".utf8.count)
        #expect(wire == ["/a", "/b", "/slow", "/a", "/b"])
        #expect(monitor.states() == ["started", "finished"])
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

            Timeout(.seconds(Self.lateReadTimeout), for: .read)
        }
        .result()

        var count = 0

        for try await chunk in result.payload {
            count += chunk.count

            if count == chunk.count {
                try await _Concurrency.Task.sleep(nanoseconds: Self.lateDelay)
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
