//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(Darwin)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.UUID
import struct Foundation.Data
import class Foundation.ProcessInfo
#endif

/// `RawTask.result()` dispatches through `Internals.Session.resolvedClient()` (backed by
/// `Internals.ClientManager.shared`, the same pool every real request in the process shares)
/// instead of the NIO-only `client()`, so `preferredExecutor`/`requiredExecutor` decide which
/// backend a real `DataTask` runs over.
///
/// `InternalsClientManagerExecutorTests` (`RequestDLInternalsTests`) already proved
/// `Internals.ClientManager.resolvedClient(provider:sessionConfiguration:)` resolves and caches a
/// working `.urlSession` client, using a hand-built `Internals.ClientManager`/`SessionProvider`,
/// deliberately isolated from the `Property`/`Resolve` pipeline and from `Internals.ClientManager
/// .shared`.
///
/// This file proves the layer above that: a real `DataTask`, resolved through an actual
/// `Property` tree exactly as an app would build one, and dispatched via the *same* shared pool
/// `RawTask.result()` itself reads from, not a fresh, test-isolated manager.
///
/// Only the `.urlSession`-pinned (or unpinned-but-Darwin-default) half of the suite: every test
/// here only ever checks for the `.urlSession` case of `resolvedClient()`, so none of it needs
/// NIOCore. The half that pins `.nio` explicitly, or needs server-side client-certificate
/// verification (`LocalServer.TLSOption.client`, not implemented on the portable `NWListener`
/// backend), lives in `RawTaskExecutorDispatchTests+NIO.swift`, which needs NIOCore to exist at
/// all.
@Suite(
    .toleratingSimulatorFlake(
        "Several of its tests assert that cancelling reached a URLSession task within a fixed wait, which a simulator runner starved of CPU (one has taken 15s over one of them) can't promise; the other platforms are what catch a regression"
    )
)
struct RawTaskExecutorDispatchTests {

    @Test
    func dataTask_whenNoExecutorPreferenceSet_actuallyDispatchesOverURLSessionOnDarwin() async throws {
        // Given: a config compatible with every executor, so `.urlSession` is
        // `resolveExecutor()`'s own default preference, not something forced here.
        //
        // A session id unique to this test run keeps it off `Session.localServer`'s shared
        // pooled entry, so nothing else running concurrently can affect (or be affected by)
        // the `Internals.ClientManager.shared` lookup below.
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let certificate = Certificates().server()
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        let content = TestProperty {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session("com.requestdl.tests.7b3-dispatch.\(UUID())")

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }
        }

        // When: through the real public API, exactly as an app would call it. No executor
        // modifier anywhere in `content` above.
        let data = try await DataTask { content }.extractPayload().result()

        let result = try HTTPResult<String>(data)
        #expect(result.response == output)

        // Then: resolving the identical property tree again and asking
        // `Internals.ClientManager.shared` (the pool the `DataTask` call above actually used)
        // what it holds for this exact provider is what proves the *real* call dispatched over
        // `.urlSession`, rather than merely that `.urlSession` was resolvable in isolation.
        let resolved = try await resolve(content)

        guard case .urlSession = try await resolved.session.resolvedClient() else {
            Issue.record("Expected the DataTask call above to have dispatched over .urlSession")
            return
        }
    }

    /// `Session.compression(_:)` must not be limited to the `.nio` executor's own connection
    /// pipeline (`Internals.Session.Configuration.build()`), which `.urlSession` never runs
    /// through. `compression` isn't listed in `urlSessionIncompatibilityReasons()`, so a session
    /// pinned (or, on Darwin, defaulted) to `.urlSession` would otherwise silently send the
    /// body uncompressed, with no error anywhere.
    ///
    /// `RequestConfiguration.applyCompression(_:onDuplicateHeader:)` now compresses `RequestBody`
    /// itself, once, before either executor ever sees it. This proves that fix through the real,
    /// public `DataTask` API, pinned to `.urlSession` explicitly so there is no ambiguity about
    /// which executor actually sent the request.
    @Test
    func dataTask_whenCompressionEnabledOverURLSession_sendsCompressedBody() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let certificate = Certificates().server()
        let output = "Hello World"

        // Highly compressible: a single repeated byte, so gzip shrinks it drastically.
        let payload = Data(String(repeating: "a", count: 100_000).utf8)

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        let content = TestProperty {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session("com.requestdl.tests.7b3-dispatch.\(UUID())")
                .requiredExecutor(.urlSession)

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }

            // `.compression(_:)` is environment-driven, like `.payloadEncoder(_:)`: it has to
            // be attached to (or above) the `Payload` it should affect, not to an unrelated
            // sibling like `Session` above, whose own `.environment(_:_:)` mutation never
            // reaches anything outside its own subtree.
            Payload(data: payload)
                .compression(.gzip)
        }

        // When
        let data = try await DataTask { content }.extractPayload().result()

        // Then
        let result = try HTTPResult<String>(data)
        #expect(result.response == output)

        // The server only ever sees the wire bytes it read, so a `receivedBytes` well below the
        // original payload size is proof the request body actually went out gzip-compressed,
        // over `.urlSession`, not just over `.nio`.
        #expect(result.receivedBytes < payload.count / 2)

        let resolved = try await resolve(content)

        guard case .urlSession = try await resolved.session.resolvedClient() else {
            Issue.record("Expected the DataTask call above to have dispatched over .urlSession")
            return
        }
    }

    /// `.urlSession` drops RequestDL's own default `User-Agent` and lets URLSession synthesize
    /// its native `AppName/version Darwin/version CFNetwork/version` report instead of
    /// RequestDL's neutral one, since claiming that format under a different executor (`.nio`)
    /// would misrepresent a network stack that never actually ran the request. See
    /// `RequestConfiguration.dropDefaultUserAgentForNativeReporting()`.
    @Test
    func dataTask_withDefaultUserAgentOverURLSession_defersToURLSessionsNativeReport() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let certificate = Certificates().server()

        let response = try LocalServer.ResponseConfiguration(jsonObject: "Hello World")
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        let content = TestProperty {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session("com.requestdl.tests.useragent-urlsession.\(UUID())")
                .requiredExecutor(.urlSession)

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }

            UserAgentHeader()
        }

        // When
        let data = try await DataTask { content }.extractPayload().result()
        let result = try HTTPResult<String>(data)

        // Then: URLSession synthesizes its own accurate report once RequestDL's own default is
        // dropped, so the server sees *something*, just not RequestDL's neutral
        // `AppID/version OS/version` string.
        let receivedUserAgent = try #require(result.receivedUserAgentHeader)
        #expect(receivedUserAgent != ProcessInfo.processInfo.userAgent)
    }

    /// Companion to the test above: a caller-supplied `User-Agent` is never RequestDL's untouched
    /// default, so `dropDefaultUserAgentForNativeReporting()` must leave it alone even under
    /// `.urlSession`.
    @Test
    func dataTask_withCustomUserAgentOverURLSession_reachesTheWireUntouched() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let certificate = Certificates().server()
        let customUserAgent = "CustomAgent/1.0.0"

        let response = try LocalServer.ResponseConfiguration(jsonObject: "Hello World")
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        let content = TestProperty {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session("com.requestdl.tests.useragent-urlsession.\(UUID())")
                .requiredExecutor(.urlSession)

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }

            UserAgentHeader(customUserAgent)
        }

        // When
        let data = try await DataTask { content }.extractPayload().result()
        let result = try HTTPResult<String>(data)

        // Then
        #expect(result.receivedUserAgentHeader == customUserAgent)
    }

    /// Combining RequestDL's default with a plain `CustomHeader(name: "user-agent", ...)`, not
    /// `UserAgentHeader(_:)`. `HeaderNode.make(_:)` matches "User-Agent" case-insensitively, so
    /// this still disqualifies `hasDefaultUserAgent`; see
    /// `UserAgentHeaderTests.hasDefaultUserAgent_whenDefaultIsCombinedWithCustomHeaderUnderDifferentCasing`
    /// for that check at the graph-resolve level, where the two values are still stored separately
    /// (`CustomHeader` defaults to `headerSeparator == nil`, unlike `UserAgentHeader`'s own
    /// hardcoded `" "`).
    ///
    /// This proves what actually reaches the wire once `URLRequest` gets involved:
    /// `buildURLRequestWithoutBody()` calls `addValue(_:forHTTPHeaderField:)` once per stored
    /// value, and `URLRequest` itself, confirmed against a live instance and not assumed,
    /// coalesces same-name fields (case-insensitively) into one comma-joined header, no space.
    @Test
    func dataTask_defaultUserAgentCollidesWithCustomHeaderOverURLSession_mergesOntoTheWire() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let certificate = Certificates().server()

        let response = try LocalServer.ResponseConfiguration(jsonObject: "Hello World")
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        let content = TestProperty {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session("com.requestdl.tests.useragent-urlsession-merge.\(UUID())")
                .requiredExecutor(.urlSession)

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }

            UserAgentHeader()
            CustomHeader(name: "user-agent", value: "ABC")
        }

        // When
        let data = try await DataTask { content }.extractPayload().result()
        let result = try HTTPResult<String>(data)

        // Then: neither value was dropped (a second write already disqualified
        // `hasDefaultUserAgent`), and both landed on the wire merged into one header.
        #expect(result.receivedUserAgentHeader == "\(ProcessInfo.processInfo.userAgent),ABC")
    }

    /// Cancellation, validated for real. `Internals.TaskSeed` (transport-agnostic) cancels when
    /// the response is *dropped*, not when the awaiting `_Concurrency.Task` is marked cancelled:
    /// nothing in the iteration path (`AsyncBytes.AsyncIterator.next()`, `Internals.AsyncStream`)
    /// checks `Task.isCancelled`/`Task.checkCancellation()`.
    ///
    /// So the whole round trip below runs inside one scope: read the one chunk
    /// `withPartialResponseServer` ever sends, then let that scope end, dropping both the loop's
    /// iterator and the `TaskResult<AsyncBytes>` itself, the only two things holding the seed
    /// alive.
    ///
    /// `LocalServer` always answers fully and immediately, and a "just make the body big" version
    /// of this test (tried first) turned out not to prove anything: over a local loopback
    /// connection, even a multi-megabyte body transfers, and the underlying `URLSessionTask`
    /// completes naturally, well before any scope-based cancellation logic gets a chance to do
    /// anything. The test passed whether or not cancellation actually worked.
    ///
    /// `withPartialResponseServer` sends valid HTTP/1.1 headers plus a small body, then goes
    /// silent while declaring a `Content-Length` it never finishes, keeping the connection
    /// genuinely, indefinitely "mid-transfer" until this test explicitly ends it, so the poll
    /// below can only pass because dropping the response actually cancelled something still
    /// running.
    @Test
    func downloadTask_whenResponseDroppedMidFlight_actuallyCancelsTheUnderlyingURLSessionClient() async throws {
        let connections = RawServerConnections()

        try await withPartialResponseServer(connections: connections) { port in
            // Given: plain HTTP. This server speaks raw bytes, not TLS, and `.urlSession`
            // reaches `127.0.0.1` over HTTP with no ATS issue in this test harness (confirmed by
            // running it, not assumed).
            let content = TestProperty {
                BaseURL(.http, host: "127.0.0.1:\(port)")

                Session("com.requestdl.tests.7b4-cancel.\(UUID())")
                    .requiredExecutor(.urlSession)

                // The default reading mode (`.length(1_024)`) waits for a full 1024-byte chunk
                // before yielding anything. `withPartialResponseServer` only ever sends 19
                // bytes ("partial-body-bytes") before going silent, so the default would wait
                // forever for a chunk boundary that can never arrive. A length well under that
                // lets the first (and only) chunk surface promptly instead.
                ReadingMode(length: 4)
            }

            // When
            var observedConnectionOpenMidFlight = false

            try await {
                let result = try await DownloadTask { content }.result()
                for try await _ in result.payload {
                    // The server has already gone silent for good at this point, having declared
                    // far more `Content-Length` than it will ever actually send: genuinely
                    // mid-flight, not a download that happened to finish before this loop got
                    // here. Asked of the server, which saw the connection open, and not of the
                    // client: the table of clients can drop an idle one before the request
                    // arrives, so which client runs the request is not known from out here.
                    observedConnectionOpenMidFlight = connections.open > 0
                    break
                }
            }()

            #expect(observedConnectionOpenMidFlight)

            // Then: the response is gone, so the request must have been cancelled, and the
            // connection with it. Cancelling is asynchronous, so poll briefly rather than asserting
            // immediately after the scope above ends.
            try await eventually(timeout: 15) { connections.open == 0 }
        }
    }

    #if canImport(NIOCore)
    /// The `.nio` twin of the test above. `Internals.Client.execute` also starts a watcher `Task`
    /// that awaits the request's own future (to surface a pre-flight rejection that never drives
    /// the delegate). That watcher must not keep the request's `TaskSeed` alive: dropping the
    /// response is the *only* thing that cancels a still-running request, via the seed's
    /// `deinit`, so a watcher holding the seed until the request finishes on its own would make
    /// that cancellation unreachable: the connection, the operation slot, and any
    /// `maximumConcurrentConnections` permit would stay held for as long as the server kept the
    /// response open, forever for an endless stream.
    @Test
    func downloadTask_whenResponseDroppedMidFlight_actuallyCancelsTheUnderlyingNIOClient() async throws {
        let connections = RawServerConnections()

        try await withPartialResponseServer(connections: connections) { port in
            // Given
            let content = TestProperty {
                BaseURL(.http, host: "127.0.0.1:\(port)")

                Session("com.requestdl.tests.nio-drop-cancel.\(UUID())")
                    .requiredExecutor(.nio)

                // See the identical note on the test above.
                ReadingMode(length: 4)
            }

            // When
            var observedConnectionOpenMidFlight = false

            try await {
                let result = try await DownloadTask { content }.result()
                for try await _ in result.payload {
                    // Asked of the server, as in the test above.
                    observedConnectionOpenMidFlight = connections.open > 0
                    break
                }
            }()

            #expect(observedConnectionOpenMidFlight)

            // Then: the release hops onto the request's event loop, so poll briefly.
            try await eventually(timeout: 15) { connections.open == 0 }
        }
    }
    #endif

    /// Companion to `DataTaskTests.dataTask_whenResourceTimeoutAlreadyElapsed_throwsResourceTimeoutError`:
    /// that one proves `Timeout(.resource)` throws `ResourceTimeoutError` at all, but with a
    /// deadline so short it has already elapsed before the request even reaches the network.
    /// It says nothing about whether the deadline actually tears down a connection that's
    /// genuinely still running, nor which executor it ran that proof against (`Session.localServer`
    /// carries no executor preference, so it only happens to resolve to `.urlSession` by Darwin's
    /// own default; see `dataTask_whenNoExecutorPreferenceSet_actuallyDispatchesOverURLSessionOnDarwin`
    /// above).
    ///
    /// This pins `.urlSession` explicitly, so this coverage can't silently go stale
    /// if that default ever changes, and reuses `withPartialResponseServer` (headers plus a
    /// small body, then silence forever), so the deadline has to fire against a response that
    /// never finishes.
    ///
    /// It pins the error, and that no connection is left open once the call has thrown. It does not
    /// pin that the deadline itself closes the connection: the call drops its response when it
    /// throws, and dropping a response closes the connection too, as the drop-mid-flight tests above
    /// show. `downloadTask_whenResourceTimeoutFiresWhileTheResponseIsHeld_closesTheConnection` below
    /// keeps the response alive, so that only the deadline can do it.
    @Test
    func dataTask_whenResourceTimeoutFiresMidFlightUnderRequiredURLSession_cancelsTheUnderlyingURLSessionTaskAndThrows()
        async throws
    {
        let connections = RawServerConnections()

        try await withPartialResponseServer(connections: connections) { port in
            // Given
            let content = TestProperty {
                BaseURL(.http, host: "127.0.0.1:\(port)")

                Session("com.requestdl.tests.7b5-resource-timeout.\(UUID())")
                    .requiredExecutor(.urlSession)
                Timeout(.milliseconds(200), for: .resource)
            }

            // When / Then: the server never finishes the body, so this can only complete by the
            // deadline actually firing.
            await #expect(throws: ResourceTimeoutError.self) {
                _ = try await DataTask { content }.extractPayload().result()
            }

            // Then: not just an error thrown at the caller. Any connection the request made is torn
            // down. Asked of the server, as in the drop-mid-flight tests: the client that ran the
            // request is not known from out here. Under load the deadline can pass before the
            // connection is made (it did not reach the server in a full run, even with 2 s), and then
            // there is nothing to tear down, so that is not asserted here: the next test requires the
            // connection. The teardown is asynchronous, so poll briefly rather than asserting
            // immediately.
            try await eventually(timeout: 15) { connections.open == 0 }
        }
    }

    /// What only the deadline can do: the caller keeps the response (`result`) alive, reads its body
    /// until the deadline ends it, and the connection must be closed anyway, while the response is
    /// still referenced. With the deadline's `seed?()` calls (`Internals.ResourceDeadline`) taken
    /// out, the connection stays open for as long as the response is held, and this fails.
    ///
    /// The connection has to exist: the deadline is wall-clock time, and a process starved by the
    /// rest of the suite can pass it before the first chunk arrives, so there is nothing to close.
    /// That attempt proves nothing and is made again, with a server of its own, up to three times;
    /// if none gets its first chunk in time, the test fails on that precondition instead of
    /// passing. Once the first chunk has arrived, everything after it is asserted at once.
    @Test
    func downloadTask_whenResourceTimeoutFiresWhileTheResponseIsHeld_closesTheConnection() async throws {
        #if DEBUG
        // Started now, so that a stalled runner can be told from a broken test even when no suite
        // that carries `.nonFatalWatchdog` has run before this one.
        PoolLagMonitor.shared.start()
        #endif

        for _ in 0..<3 {
            let connections = RawServerConnections()

            let reachedTheDeadlineMidFlight = try await withPartialResponseServer(connections: connections) {
                port in
                // Given
                let content = TestProperty {
                    BaseURL(.http, host: "127.0.0.1:\(port)")

                    Session("com.requestdl.tests.resource-timeout-held.\(UUID())")
                        .requiredExecutor(.urlSession)
                    Timeout(.seconds(3), for: .resource)

                    // See `downloadTask_whenResponseDroppedMidFlight_actuallyCancelsTheUnderlyingURLSessionClient`.
                    ReadingMode(length: 4)
                }

                guard let result = try? await DownloadTask(content: { content }).result() else {
                    return false
                }

                // When: the body is read until the deadline ends it.
                var chunks = 0
                var thrown: (any Error)?

                do {
                    for try await _ in result.payload {
                        chunks += 1
                    }
                } catch {
                    thrown = error
                }

                guard chunks > 0, connections.totalOpened > 0 else {
                    return false
                }

                // Then: the error, and the connection, while the response is still held, so that
                // what closes it is the deadline.
                #expect(thrown is ResourceTimeoutError)
                try await eventually(timeout: 15) { connections.open == 0 }
                #expect(result.head.status.code == 200)

                return true
            }

            if reachedTheDeadlineMidFlight {
                return
            }
        }

        // Nothing was tested. On a healthy machine that is a failure: the first chunk of a loopback
        // server has no reason to take 3 seconds. On a stalled one it says nothing about the code,
        // as the CI jobs that stop every test for 20 seconds at once show (the deadline is wall
        // clock, and passes while the process is not running), so there it is a warning, the way
        // the watchdog reports are.
        let message = "The first chunk never arrived before the 3 second deadline in 3 attempts: nothing was tested."

        #if DEBUG
        let lag = PoolLagMonitor.shared.worstLag(within: 60)

        Issue.record(
            Comment(rawValue: message + Self.stallNote(for: lag)),
            severity: Self.severityOfNothingTested(under: lag)
        )
        #else
        Issue.record(Comment(rawValue: message))
        #endif
    }

    #if DEBUG
    /// A warning when the runner was stalled for long enough to explain it, an error otherwise.
    static func severityOfNothingTested(under lag: PoolLagMonitor.Lag) -> Issue.Severity {
        lag.source != nil && lag.seconds > 3 ? .warning : .error
    }

    static func stallNote(for lag: PoolLagMonitor.Lag) -> String {
        guard let source = lag.source, lag.seconds > 3 else {
            return ""
        }

        return " This runner was stalled: its \(source.rawValue) was \(Int(lag.seconds.rounded())) s late."
    }

    @Test
    func nothingTested_onAStalledRunner_isAWarning() {
        let stalled = PoolLagMonitor.Lag(seconds: 20, source: .cooperativePool)

        #expect(Self.severityOfNothingTested(under: stalled) == .warning)
        #expect(Self.stallNote(for: stalled).contains("cooperative pool"))
    }

    @Test(arguments: [
        PoolLagMonitor.Lag.none,
        PoolLagMonitor.Lag(seconds: 1, source: .cooperativePool),
        PoolLagMonitor.Lag(seconds: 3, source: .filePool),
    ])
    func nothingTested_onAHealthyRunner_isAFailure(lag: PoolLagMonitor.Lag) {
        #expect(Self.severityOfNothingTested(under: lag) == .error)
        #expect(Self.stallNote(for: lag).isEmpty)
    }
    #endif

    /// Companion to the test above: confirms cancellation frees the throttle slot for real, not
    /// just that `isRunning` (a separate counter, released in the same completion callback but
    /// not the same value) happens to drop, the same bar `InternalsClientConcurrencyLimitTests`
    /// already holds the NIO path to, one layer up through the public API. `Internals.ThrottledExecutor`
    /// exposes no inspectable count of its own, so this proves it indirectly: with
    /// `maximumConcurrentConnections(1)`, a second request genuinely cannot proceed while the
    /// first still holds the only permit, and does proceed once the first is cancelled.
    @Test
    func downloadTask_whenCancelledWhileHoldingTheOnlyPermit_releasesItForAQueuedRequest() async throws {
        try await withPartialResponseServer { firstPort in
            try await withCompleteResponseServer { secondPort in
                // Given: both requests share one `Session` id/configuration (hence one pooled
                // `Internals.URLSessionClient`, hence one throttle) even though they hit two
                // different plain-HTTP servers.
                let sessionID = "com.requestdl.tests.7b4-throttle.\(UUID())"

                func content(port: Int) -> some Property {
                    TestProperty {
                        BaseURL(.http, host: "127.0.0.1:\(port)")

                        Session(sessionID)
                            .requiredExecutor(.urlSession)
                            .maximumConcurrentConnections(1)

                        // See the identical note on the test above: the default reading mode
                        // would wait forever for a 1024-byte chunk `withPartialResponseServer`
                        // never completes.
                        ReadingMode(length: 4)
                    }
                }

                let releaseSignal = ReleaseSignal()
                let secondRequestState = SecondRequestState()

                // When: holds the only permit until explicitly told to let go, so this test
                // controls the moment of cancellation directly instead of racing a timeout
                // against it.
                async let firstDownload: Void = {
                    let result = try await DownloadTask { content(port: firstPort) }.result()
                    for try await _ in result.payload {
                        await releaseSignal.wait()
                        break
                    }
                }()

                // Gives the first request time to actually acquire the (only) permit before the
                // second is attempted at all.
                try await _Concurrency.Task.sleep(nanoseconds: 200_000_000)

                async let secondDownload: Void = {
                    _ = try await DownloadTask { content(port: secondPort) }.result()
                    await secondRequestState.markCompleted()
                }()

                // Then: still queued behind the first request's held permit.
                try await _Concurrency.Task.sleep(nanoseconds: 200_000_000)
                #expect(await !secondRequestState.isCompleted)

                // Cancel the first (drop its response), releasing the permit.
                await releaseSignal.fire()
                try await firstDownload

                // The second request can now actually proceed and complete.
                try await secondDownload
                #expect(await secondRequestState.isCompleted)
            }
        }
    }
}

/// Lets a test hold a cancellation at an exact, chosen moment instead of racing a fixed delay
/// against it. Used by `downloadTask_whenCancelledWhileHoldingTheOnlyPermit_releasesItForAQueuedRequest`
/// to keep the first request's throttle permit held until the test is ready to observe the second
/// request still being blocked by it.
private actor ReleaseSignal {

    private var isFired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isFired else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func fire() {
        isFired = true
        continuation?.resume()
        continuation = nil
    }
}

private actor SecondRequestState {

    private(set) var isCompleted = false

    func markCompleted() {
        isCompleted = true
    }
}

// MARK: - Raw servers for deterministic mid-flight state

/// A server that answers with valid HTTP/1.1 headers, including a `Content-Length` far larger
/// than what it will ever actually send, plus a small amount of body, then goes silent. The
/// connection stays open, genuinely "mid-transfer," for as long as the test wants, until the
/// client cancels it or the test closes the server. `LocalServer` always answers a request fully
/// and immediately, so it cannot produce this state on its own.
private func withPartialResponseServer<Result>(
    connections: RawServerConnections? = nil,
    _ body: (Int) async throws -> Result
) async throws -> Result {
    let responseString =
        "HTTP/1.1 200 OK\r\n"
        + "Content-Type: application/octet-stream\r\n"
        + "Content-Length: 100000000\r\n"
        + "\r\n"
        + "partial-body-bytes"

    return try await withRawServer(response: Data(responseString.utf8), connections: connections, body)
}

/// How many connections a raw server has open: what the test can ask of the server instead of the
/// client, whose identity it cannot be sure of.
private final class RawServerConnections: Sendable {

    private let count = LockedValueBox(0)
    private let total = LockedValueBox(0)

    var open: Int {
        count.withLockedValue { $0 }
    }

    /// How many connections were ever opened.
    var totalOpened: Int {
        total.withLockedValue { $0 }
    }

    func opened() {
        count.withLockedValue { $0 += 1 }
        total.withLockedValue { $0 += 1 }
    }

    func closed() {
        count.withLockedValue { $0 -= 1 }
    }
}

/// A server that answers a request fully and immediately, over plain HTTP: the throttle test's
/// second, "should actually complete once let through" request.
private func withCompleteResponseServer<Result>(
    _ body: (Int) async throws -> Result
) async throws -> Result {
    let responseBody = "Hello World"

    let responseString =
        "HTTP/1.1 200 OK\r\n"
        + "Content-Type: text/plain\r\n"
        + "Content-Length: \(responseBody.utf8.count)\r\n"
        + "\r\n"
        + responseBody

    return try await withRawServer(response: Data(responseString.utf8), body)
}

#if canImport(NIOCore)

import NIOCore
import NIOPosix

/// NIOCore-backed `withRawServer(response:_:)`: writes `response` verbatim on the connection's
/// first `channelRead`, then does nothing further, so a response shorter than its own declared
/// `Content-Length` leaves the connection genuinely open rather than closing it.
private func withRawServer<Result>(
    response: Data,
    connections: RawServerConnections? = nil,
    _ body: (Int) async throws -> Result
) async throws -> Result {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    let bootstrap = ServerBootstrap(group: group)
        .childChannelInitializer { channel in
            channel.pipeline.addHandler(CannedResponseHandler(response: response, connections: connections))
        }

    let serverChannel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
    let port = serverChannel.localAddress!.port!

    do {
        let result = try await body(port)
        try? await serverChannel.close()
        try await group.shutdownGracefully()
        return result
    } catch {
        try? await serverChannel.close()
        try await group.shutdownGracefully()
        throw error
    }
}

private final class CannedResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let response: Data
    private let connections: RawServerConnections?

    init(response: Data, connections: RawServerConnections?) {
        self.response = response
        self.connections = connections
    }

    func channelActive(context: ChannelHandlerContext) {
        connections?.opened()
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        connections?.closed()
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = context.channel.allocator.buffer(capacity: response.count)
        buffer.writeBytes(response)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        // Deliberately writes nothing further; see `withPartialResponseServer`'s own doc comment
        // for why.
    }
}

#else

import Foundation
import Network
import SwiftAsyncStream

/// Network.framework-backed `withRawServer(response:_:)`: plain TCP, no TLS. Both callers speak
/// `http://127.0.0.1:<port>`, so there is nothing to terminate. Writes `response` verbatim as
/// soon as any bytes arrive (the client's own request line/headers, never actually parsed: a
/// canned response needs nothing from them), then does nothing further, exactly like the NIOCore
/// backend above.
private func withRawServer<Result>(
    response: Data,
    connections: RawServerConnections? = nil,
    _ body: (Int) async throws -> Result
) async throws -> Result {
    let listener = try NWListener(using: .tcp, on: .any)
    let queue = DispatchQueue(label: "com.requestdl.tests.raw-server")

    listener.newConnectionHandler = { connection in
        connection.stateUpdateHandler = { state in
            guard case .ready = state else { return }

            connections?.opened()

            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in })
                // Deliberately writes nothing further; see `withPartialResponseServer`'s own doc
                // comment for why a short response against a much larger declared `Content-Length`
                // needs the connection to stay open. It reads on only to see the client close.
                readUntilClosed(connection) { connections?.closed() }
            }
        }

        connection.start(queue: queue)
    }

    let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
        let box = RawServerContinuationBox(continuation)

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue else {
                    box.resume(throwing: MissingListenerPortError())
                    return
                }
                box.resume(returning: port)
            case .failed(let error):
                box.resume(throwing: error)
            default:
                break
            }
        }

        listener.start(queue: queue)
    }

    do {
        let result = try await body(Int(port))
        listener.cancel()
        return result
    } catch {
        listener.cancel()
        throw error
    }
}

/// Reads and drops whatever the client sends, until it closes the connection or the connection
/// fails, and then calls `onClosed` once.
private func readUntilClosed(_ connection: NWConnection, onClosed: @escaping @Sendable () -> Void) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, isComplete, error in
        if isComplete || error != nil {
            onClosed()
        } else {
            readUntilClosed(connection, onClosed: onClosed)
        }
    }
}

private struct MissingListenerPortError: Swift.Error {}

/// Bridges `NWListener.stateUpdateHandler` (called repeatedly) to a `CheckedContinuation` (usable
/// exactly once): resumes on the first `.ready`/`.failed`, ignores every later call. Mirrors
/// `InternalsSOCKSProxyDictionaryPlatformTests`'s own `ContinuationBox`.
private final class RawServerContinuationBox: @unchecked Sendable {

    private let lock = Lock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) { take()?.resume(returning: port) }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }

    private func take() -> CheckedContinuation<UInt16, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let continuation = self.continuation
        self.continuation = nil
        return continuation
    }
}

#endif

#endif
