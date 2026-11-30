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

/// A stored response that is not fresh is asked about by the request that would have replaced it:
/// the request carries `If-None-Match` / `If-Modified-Since`, and an answer of `304` is the stored
/// response, whole, with the headers the `304` carried.
///
/// Every test runs on each executor, against a server that answers what it is scripted to and keeps
/// what it was sent.
struct CacheConditionalRequestTests {

    // MARK: - Private methods

    private func makeCache() async -> DataCache {
        let cache = DataCache(suiteName: UUID().uuidString)
        await cache.removeAll()
        cache.memoryCapacity = 8 * 1_024 * 1_024
        cache.diskCapacity = 8 * 1_024 * 1_024
        return cache
    }

    /// Stores `body` under `path` as an answer that was fetched `age` seconds ago.
    private func store(
        _ body: String,
        path: String,
        headers: [(String, String)],
        age: Double,
        policy: DataCache.Policy.Set = .all,
        server: ScriptedServer,
        cache: DataCache
    ) async {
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
                    policy: policy,
                    date: Date().addingTimeInterval(-age)
                ),
                buffer: await Internals.DataBuffer(Data(body.utf8))
            ),
            forKey: server.origin + path
        )
    }

    private func fetch(
        _ path: String,
        from server: ScriptedServer,
        cache: DataCache,
        executor: TransferTestExecutor,
        strategy: CacheStrategy = .returnCachedDataElseLoad,
        encryptionKey: DataCache.EncryptionKey? = nil,
        headers: [(String, String)] = [],
        monitor: RecordingMonitor = RecordingMonitor(),
        readTimeout: Int64 = 900
    ) async throws -> (status: UInt, body: String, headers: HTTPHeaders, metrics: [RequestMetrics.Transaction]) {
        let result = try await completing(within: 30) {
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path(path)

                PropertyForEach(headers, id: \.0) {
                    CustomHeader(name: $0.0, value: $0.1)
                }

                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(strategy)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL, encryptionKey: encryptionKey)

                Timeout(.seconds(readTimeout), for: .read)
            }
            .monitor(monitor)
            .result()
        }

        await cache.waitUntilIdle()

        return (
            result.head.status.code,
            String(decoding: result.payload, as: UTF8.self),
            result.head.headers,
            result.metrics?.transactions ?? []
        )
    }

    /// The same request as a `DownloadTask`, whose bytes are read after the response is gone.
    private func download(
        _ path: String,
        from server: ScriptedServer,
        cache: DataCache,
        executor: TransferTestExecutor
    ) async throws -> Data {
        let result = try await completing(within: 30) {
            try await DownloadTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path(path)

                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(.returnCachedDataElseLoad)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .result()
        }

        return try await completing(within: 30) {
            try await result.payload.collect()
        }
    }

    private func conditions(of request: ScriptedServer.Received) -> String {
        [request.header("If-None-Match"), request.header("If-Modified-Since")]
            .compactMap { $0 }
            .joined(separator: " | ")
    }

    // MARK: - What the request carries

    /// The same table as a stored response meets URLSession: fresh, stale with a validator, stale
    /// with none, and a validator with nothing to say how long it lasts.
    @Test(arguments: TransferTestExecutor.allCases)
    func aStoredResponse_isAskedAboutOnlyWhenItIsStaleAndHasAValidator(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            if received.header("If-None-Match") == "\"v1\"" {
                return .init(status: 304, headers: [("ETag", "\"v1\"")], body: "")
            }

            return .init(status: 200, headers: [("Cache-Control", "max-age=60")], body: "from the network")
        }

        let cache = await makeCache()
        let validators = [("ETag", "\"v1\"")]

        await store(
            "fresh",
            path: "/fresh",
            headers: validators + [("Cache-Control", "max-age=600")],
            age: 0,
            server: server,
            cache: cache
        )
        await store(
            "stale",
            path: "/stale",
            headers: validators + [("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )
        await store(
            "no validator",
            path: "/none",
            headers: [("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )
        await store("only an etag", path: "/etag", headers: validators, age: 100, server: server, cache: cache)

        // When
        let fresh = try await fetch("/fresh", from: server, cache: cache, executor: executor)
        let stale = try await fetch("/stale", from: server, cache: cache, executor: executor)
        let none = try await fetch("/none", from: server, cache: cache, executor: executor)
        let etagOnly = try await fetch("/etag", from: server, cache: cache, executor: executor)
        let etagOnlyAgain = try await fetch("/etag", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { "\($0.method) \($0.uri) \(conditions(of: $0))" }
        await server.shutdown()

        // Then: fresh is not asked about, stale with a validator is, and costs a `304` and no body.
        #expect(fresh.body == "fresh")
        #expect(stale.body == "stale")
        #expect(stale.status == 200)
        #expect(none.body == "from the network")

        // A validator with nothing about freshness is asked about on every use, as URLSession does.
        #expect(etagOnly.body == "only an etag")
        #expect(etagOnlyAgain.body == "only an etag")

        #expect(
            wire == [
                "GET /stale \"v1\"",
                "GET /none ",
                "GET /etag \"v1\"",
                "GET /etag \"v1\"",
            ]
        )
    }

    @Test(arguments: TransferTestExecutor.allCases)
    func aStoredResponse_withOnlyALastModified_isAskedAboutWithIfModifiedSince(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let date = "Mon, 01 Jan 2024 00:00:00 GMT"

        let server = try await ScriptedServer { received in
            received.header("If-Modified-Since") == date
                ? .init(status: 304, headers: [], body: "")
                : .init(status: 200, headers: [], body: "from the network")
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("Last-Modified", date), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch("/a", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { conditions(of: $0) }
        await server.shutdown()

        // Then
        #expect(result.body == "stored")
        #expect(wire == [date])
    }

    // MARK: - What a 304 does

    /// The caller is given the stored response, with the headers the `304` carried, and the entry
    /// is fresh again for as long as the `304` says.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304_givesTheStoredResponseRenewedWithItsHeaders(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { _ in
            .init(
                status: 304,
                headers: [("ETag", "W/\"v1\""), ("Cache-Control", "max-age=600"), ("X-Revision", "2")],
                body: ""
            )
        }

        let cache = await makeCache()

        await store(
            "stored body",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1"), ("X-Revision", "1"), ("X-Kept", "yes")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let first = try await fetch("/a", from: server, cache: cache, executor: executor)
        let second = try await fetch("/a", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { conditions(of: $0) }
        await server.shutdown()

        // Then: given as a `200`, with the stored body and the headers of both responses.
        #expect(first.status == 200)
        #expect(first.body == "stored body")
        #expect(first.headers["X-Revision"] == ["2"])
        #expect(first.headers["X-Kept"] == ["yes"])
        #expect(first.headers["ETag"] == ["W/\"v1\""])

        // And it is fresh now: the next request does not go out, and the one before asked with the old tag.
        #expect(second.body == "stored body")
        #expect(wire == ["\"v1\""])
    }

    /// A body that is longer than what is handed over at a time (65 536 bytes), and sealed: it is
    /// read from the entry after the response has been given, not before.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304_givesALongSealedBodyWhole(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { _ in .init(status: 304, headers: [], body: "") }
        let cache = await makeCache()
        let key = DataCache.EncryptionKey(Data(repeating: 0x07, count: 32))
        cache.encryptionKey = key

        let body = String(repeating: "0123456789", count: 30_000)

        await store(
            body,
            path: "/big",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch("/big", from: server, cache: cache, executor: executor, encryptionKey: key)
        await server.shutdown()

        // Then
        #expect(result.status == 200)
        #expect(result.body == body)
    }

    /// RFC 9111 §4.3.4: what the origin confirmed is used for the request that asked, and, since it
    /// says not to store it, not kept.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304_thatSaysNoStore_isUsedOnceAndRemoved(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            received.header("If-None-Match") != nil
                ? .init(status: 304, headers: [("Cache-Control", "no-store")], body: "")
                : .init(status: 200, headers: [("Cache-Control", "no-store")], body: "from the network")
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let first = try await fetch("/a", from: server, cache: cache, executor: executor)
        let second = try await fetch("/a", from: server, cache: cache, executor: executor)
        await server.shutdown()

        // Then
        #expect(first.body == "stored")
        #expect(second.body == "from the network")
    }

    // MARK: - What is read after the response

    /// The bytes are the caller's once the response is gone, as with `DownloadTask` and
    /// `collect()`: what feeds them from the stored response has to last as long as they are read.
    @Test(arguments: TransferTestExecutor.allCases, [1_000, 3_000_000])
    func a304_givesABodyThatIsReadAfterTheResponseIsGone(executor: TransferTestExecutor, size: Int) async throws {
        // Given
        let server = try await ScriptedServer { _ in .init(status: 304, headers: [], body: "") }
        let cache = await makeCache()
        let body = String(repeating: "x", count: size)

        await store(
            body,
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let data = try await download("/a", from: server, cache: cache, executor: executor)
        await server.shutdown()

        // Then
        #expect(data.count == size)
        #expect(String(decoding: data, as: UTF8.self) == body)
    }

    /// A caller that stops reading a long body ends what feeds it: the read fails, and what is
    /// stored is still there for the next request.
    @Test(arguments: TransferTestExecutor.allCases)
    func cancellingTheReadOfAStoredBody_endsItAndLeavesTheEntryUsable(executor: TransferTestExecutor) async throws {
        // Given: a stale entry, which the first request asks the server about.
        let server = try await ScriptedServer { _ in
            .init(status: 304, headers: [("Cache-Control", "max-age=600")], body: "")
        }

        let cache = await makeCache()
        let body = String(repeating: "y", count: 3_000_000)

        await store(
            body,
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When: the first chunk is read, and the reader then stops.
        let firstChunk = FirstChunk()

        let reading = _Concurrency.Task { () -> Int in
            let result = try await DownloadTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/a")

                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(.returnCachedDataElseLoad)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .result()

            var count = 0

            for try await chunk in result.payload {
                count += chunk.count
                firstChunk.set()
                try await _Concurrency.Task.sleep(nanoseconds: 30_000_000_000)
            }

            return count
        }

        try await eventually(timeout: 10) { firstChunk.isSet }
        reading.cancel()

        let outcome = try await completing(within: 10) { await reading.result }

        // Then: the server was asked once, the read was cut and not finished, and the entry, renewed
        // by that answer, is served whole to the next request without asking again.
        guard case .failure = outcome else {
            Issue.record("The read was not ended")
            return
        }

        let again = try await download("/a", from: server, cache: cache, executor: executor)
        let asked = server.requests.count
        await server.shutdown()

        #expect(asked == 1)
        #expect(again.count == body.utf8.count)
    }

    private final class FirstChunk: @unchecked Sendable {

        var isSet: Bool {
            lock.withLock { _isSet }
        }

        private let lock = SwiftAsyncStream.Lock()
        private var _isSet = false

        func set() {
            lock.withLock { _isSet = true }
        }
    }

    // MARK: - A 304 that is not about the stored response

    /// The conditions are sent on with the redirect, and the target may answer `304` to them. That
    /// is not about the stored response, so the request is made again as the caller made it and the
    /// target's own answer is the response.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304FromWhereTheRequestWasSentOn_makesTheRequestAgainWithoutConditions(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            default:
                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [], body: "the target")
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch("/a", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { "\($0.uri) \(conditions(of: $0))" }
        await server.shutdown()

        // Then
        #expect(result.status == 200)
        #expect(result.body == "the target")
        #expect(wire == ["/a \"v1\"", "/b \"v1\"", "/a ", "/b "])
    }

    /// A `304` that names another entity than the one that was asked about confirms nothing that
    /// is stored, and does not relabel it: the request is made again.
    @Test(arguments: TransferTestExecutor.allCases, [("\"v1\"", "\"v2\""), ("\"a,b\"", "\"a,c\"")])
    func a304ThatNamesAnotherEntity_isNotTheStoredResponse(
        executor: TransferTestExecutor,
        tags: (stored: String, named: String)
    ) async throws {
        // Given
        let named = tags.named

        let server = try await ScriptedServer { received in
            received.header("If-None-Match") != nil
                ? .init(status: 304, headers: [("ETag", named)], body: "")
                : .init(status: 200, headers: [("ETag", named), ("Cache-Control", "max-age=60")], body: "new")
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", tags.stored), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch("/a", from: server, cache: cache, executor: executor)
        await server.shutdown()

        // Then
        #expect(result.body == "new")
        #expect(result.headers["ETag"] == [tags.named])
    }

    // MARK: - A 304 after a redirect that set a cookie

    /// `/feed` goes through a page that sets a cookie and comes back to `/feed`, which answers `304` to
    /// the conditions of the request. The hop that came back carried a cookie the request did not, so
    /// the `304` is not about what is stored for everyone: the shared entry is neither renewed nor
    /// served, and the request is made again.
    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func a304AfterARedirectThatSetACookie_doesNotRenewNorServeTheStoredResponse(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/login":
                var reply = ScriptedServer.Reply.redirect(302, to: "/feed")
                reply.headers.append(("Set-Cookie", "sid=1; Path=/"))
                return reply
            default:
                guard received.header("Cookie") != nil else {
                    return .redirect(302, to: "/login")
                }

                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [("Cache-Control", "no-store")], body: "fresh")
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/feed",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        let storedAt = try #require(
            await cache.getCachedData(forKey: server.origin + "/feed", policy: .all)?.cachedResponse.date
        )

        // When
        let result = try await completing(within: 30) {
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/feed")

                // The chain comes back to the URL that was asked for.
                executor.pinnedSession
                    .enableRedirectFollow(max: 20, allowCycles: true)
                    .cookieJar(CookieJar())
                    .cachePolicy(.all)
                    .cacheStrategy(.returnCachedDataElseLoad)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .result()
        }

        await cache.waitUntilIdle()
        let entry = await cache.getCachedData(forKey: server.origin + "/feed", policy: .all)
        await server.shutdown()

        // Then: what the origin answers now is what is given, and the entry is as it was.
        #expect(String(decoding: result.payload, as: UTF8.self) == "fresh")
        #expect(entry?.cachedResponse.date == storedAt)
    }

    // MARK: - The request that is made again is the execution going on

    /// What the target of the redirect says is a `304`, and the request is made again. The `.finished`
    /// of the first exchange is held back, so the request made again has the deadline of the
    /// execution and not none: here a server that stalls it.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainAfterA304_isBoundedByTheReadTimeout(executor: TransferTestExecutor) async throws {
        // Given
        let first = Counter()
        let stalled = ServerGate()
        let release = Counter()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                // The one that is made again stalls the server's only thread.
                if first.next() > 1 {
                    stalled.wait()
                    _ = release.next()
                }

                return .redirect(301, to: "/b")
            default:
                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [], body: "late")
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        var failure: (any Error)?

        do {
            _ = try await fetch("/a", from: server, cache: cache, executor: executor, readTimeout: 1)
        } catch {
            failure = error
        }

        // Then: it ended at the timeout, while the server was still stalling it.
        let wasStillStalled = release.current == 0
        stalled.open()
        await server.shutdown()

        #expect(failure != nil)
        #expect(wasStillStalled)
    }

    /// A request that is made again and fails is the failure of the execution, which a monitor is told.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainAfterA304_thatFails_isReportedAsFailed(executor: TransferTestExecutor) async throws {
        // Given
        let first = Counter()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return first.next() > 1 ? .redirect(301, to: "http://127.0.0.1:1/") : .redirect(301, to: "/b")
            default:
                return .init(status: 304, headers: [], body: "")
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        let monitor = RecordingMonitor()

        // When
        var failure: (any Error)?

        do {
            _ = try await fetch("/a", from: server, cache: cache, executor: executor, monitor: monitor)
        } catch {
            failure = error
        }

        await server.shutdown()
        try await eventually(timeout: 10) { monitor.hasEnded }

        // Then
        #expect(failure != nil)
        #expect(monitor.states() == ["started", "failed"])
    }

    /// The answer of the request made again is what the monitor counts and what the result measures.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestMadeAgainAfterA304_isCountedAndMeasured(executor: TransferTestExecutor) async throws {
        // Given
        let body = String(repeating: "z", count: 200_000)
        let first = Counter()

        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                _ = first.next()
                return .redirect(301, to: "/b")
            default:
                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [], body: body)
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        let monitor = RecordingMonitor()

        // When
        let result = try await fetch("/a", from: server, cache: cache, executor: executor, monitor: monitor)
        try await eventually(timeout: 10) { monitor.hasEnded }

        let wire = server.requests.map { $0.uri }
        await server.shutdown()

        // Then: four exchanges on the wire, in the result and with the monitor, and the body counted.
        #expect(result.body == body)
        #expect(wire == ["/a", "/b", "/a", "/b"])
        #expect(result.metrics.count == 4)
        #expect(monitor.transactions.count == 4)
        #expect(monitor.downloads.last?.total == body.utf8.count)
        #expect(monitor.states() == ["started", "finished"])
    }

    /// The stored response no longer is what the URL answers, and the next request does not ask
    /// the target about it again: it is removed.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304FromARedirectTarget_removesTheStoredResponse(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            switch received.uri {
            case "/a":
                return .redirect(301, to: "/b")
            default:
                return received.header("If-None-Match") != nil
                    ? .init(status: 304, headers: [], body: "")
                    : .init(status: 200, headers: [], body: "the target")
            }
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        _ = try await fetch("/a", from: server, cache: cache, executor: executor)
        let afterwards = server.requests.count
        _ = try await fetch("/a", from: server, cache: cache, executor: executor)

        let second = server.requests.dropFirst(afterwards).map { "\($0.uri) \(conditions(of: $0))" }
        await server.shutdown()

        // Then: the first took four exchanges, and the second two, with no conditions.
        #expect(afterwards == 4)
        #expect(second == ["/a ", "/b "])
    }

    private final class Counter: @unchecked Sendable {

        private let lock = SwiftAsyncStream.Lock()
        private var value = 0

        var current: Int {
            lock.withLock { value }
        }

        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    // MARK: - What a 304 is not allowed to put in the entry

    /// A stored response is often one for everybody. What belongs to the exchange that carried the
    /// `304` (a cookie, a challenge) is not put in it.
    @Test(arguments: TransferTestExecutor.allCases)
    func a304_doesNotPutWhatBelongsToItsExchangeInTheEntry(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { _ in
            .init(
                status: 304,
                headers: [
                    ("Set-Cookie", "session=A"),
                    ("WWW-Authenticate", "Bearer realm=\"a\""),
                    ("X-Revision", "2"),
                ],
                body: ""
            )
        }

        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        _ = try await fetch("/a", from: server, cache: cache, executor: executor)
        let kept = await cache.getCachedData(forKey: server.origin + "/a", policy: .all)
        await server.shutdown()

        // Then: what the entry is, is the stored response and what the `304` said about it.
        let headers = try #require(kept).response.headers
        #expect(headers["X-Revision"] == ["2"])
        #expect(headers["Set-Cookie"] == nil)
        #expect(headers["WWW-Authenticate"] == nil)
    }

    // MARK: - A request with conditions of its own

    /// What such a request is told is what the origin says of its conditions, and a stored response
    /// that is fresh is not given in its place.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestWithItsOwnCondition_isNotGivenAFreshStoredResponse(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { _ in .init(status: 304, headers: [], body: "") }
        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=600")],
            age: 0,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch(
            "/a",
            from: server,
            cache: cache,
            executor: executor,
            headers: [("If-None-Match", "\"v1\"")]
        )

        let wire = server.requests.map { conditions(of: $0) }
        await server.shutdown()

        // Then
        #expect(result.status == 304)
        #expect(wire == ["\"v1\""])
    }

    // MARK: - What anything else does

    /// A response that is not a `304` is the response, and replaces the entry as it always did.
    @Test(arguments: TransferTestExecutor.allCases)
    func a200_replacesTheStoredResponse_andTheNextRequestAsksWithItsTag(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { received in
            received.header("If-None-Match") == "\"v2\""
                ? .init(status: 304, headers: [], body: "")
                : .init(status: 200, headers: [("ETag", "\"v2\""), ("Cache-Control", "max-age=1")], body: "new body")
        }

        let cache = await makeCache()

        await store(
            "old body",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let first = try await fetch("/a", from: server, cache: cache, executor: executor)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        let second = try await fetch("/a", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { conditions(of: $0) }
        await server.shutdown()

        // Then
        #expect(first.body == "new body")
        #expect(second.body == "new body")
        #expect(wire == ["\"v1\"", "\"v2\""])
    }

    /// An error is the response too: a request that asks about a stored response is not told it
    /// is still good by a server that has failed.
    @Test(arguments: TransferTestExecutor.allCases, [405, 403, 503])
    func anErrorStatus_isTheResponse_andTheStoredOneStays(executor: TransferTestExecutor, status: Int) async throws {
        // Given
        let server = try await ScriptedServer { _ in .init(status: status, headers: [], body: "no") }
        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch("/a", from: server, cache: cache, executor: executor)
        let offline = try await fetch(
            "/a",
            from: server,
            cache: cache,
            executor: executor,
            strategy: .useCachedDataOnly
        )

        await server.shutdown()

        // Then
        #expect(result.status == UInt(status))
        #expect(offline.body == "stored")
    }

    /// A request with conditions of its own is about those: what comes back is the answer to them.
    @Test(arguments: TransferTestExecutor.allCases)
    func aRequestWithItsOwnCondition_isNotAskedAboutTheStoredResponse(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await ScriptedServer { _ in .init(status: 304, headers: [], body: "") }
        let cache = await makeCache()

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        // When
        let result = try await fetch(
            "/a",
            from: server,
            cache: cache,
            executor: executor,
            headers: [("If-None-Match", "\"mine\"")]
        )

        let wire = server.requests.map { conditions(of: $0) }
        await server.shutdown()

        // Then
        #expect(result.status == 304)
        #expect(wire == ["\"mine\""])
    }

    /// Never asked to send anything: what is under test is what the cache decides before a request goes out.
    private struct UnusedClient: RequestExecutingClient {

        func execute(
            configuration: RequestConfiguration,
            decompression: Internals.Decompression,
            cache: (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)?,
            logger: Internals.TaskLogger?,
            transferControl: Internals.TransferControl?
        ) async throws -> SessionTask {
            fatalError("Nothing here sends a request")
        }

        func revalidationHead(
            configuration: RequestConfiguration,
            logger: Internals.TaskLogger?,
            metrics: Internals.RequestMetricsCollector?
        ) async throws -> Internals.ResponseHead {
            fatalError("Nothing here sends a request")
        }
    }

    /// A `304` from where the request was sent on to (a redirect) is not about the stored response,
    /// and is not given it.
    @Test
    func a304FromARedirectTarget_isNotGivenTheStoredResponse() async throws {
        // Given
        let cache = await makeCache()
        let server = try await ScriptedServer { _ in .init(status: 304, headers: [], body: "") }

        await store(
            "stored",
            path: "/a",
            headers: [("ETag", "\"v1\""), ("Cache-Control", "max-age=1")],
            age: 100,
            server: server,
            cache: cache
        )

        var configuration = RequestConfiguration()
        configuration.baseURL = server.origin + "/a"
        configuration.cachePolicy = .all
        configuration.cacheStrategy = .returnCachedDataElseLoad

        let output = await Internals.CacheControl(requestConfiguration: configuration, dataCache: cache, logger: nil)(
            UnusedClient()
        )

        guard case .cache(_, _, let conditional?) = output else {
            Issue.record("Expected a conditional request")
            return
        }

        func answer(from url: String) -> Internals.ResponseHead {
            .init(
                url: url,
                status: .init(code: 304, reason: ""),
                version: .init(minor: 1, major: 1),
                headers: [],
                isKeepAlive: true
            )
        }

        // When / Then
        await #expect(throws: CachedResponseUnavailableError.self) {
            _ = try await conditional.notModified(answer(from: "http://elsewhere.example/a"), nil)
        }

        _ = try await conditional.notModified(answer(from: configuration.url), nil)
        await server.shutdown()
    }
}

#endif
