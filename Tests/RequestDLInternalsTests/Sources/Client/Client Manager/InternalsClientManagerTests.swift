//
// See LICENSE for this package's licensing information.
//

// `Internals.ClientManager.client(provider:sessionConfiguration:)` (and the `Internals.Client`
// it returns) only exist under `canImport(NIOCore)`; `.urlSession` goes through
// `resolvedClient(provider:sessionConfiguration:)` instead, covered by
// `InternalsClientManagerExecutorTests`.
#if canImport(NIOCore)

import AsyncHTTPClient
import NIOCore
import NIOPosix
import SwiftAsyncTesting
import Testing

#if canImport(FoundationEssentials)
import struct FoundationEssentials.UUID
#else
import struct Foundation.UUID
#endif

@testable import RequestDLInternals
@testable import RequestDLTestSupport

// `ContinuousClock` needs macOS 13/iOS 16/tvOS 16/watchOS 9, newer than this package's macOS
// 12/iOS 15/tvOS 15/watchOS 8 floor, same reasoning as `Internals.ResourceDeadline`.
#if canImport(Darwin)
import struct Foundation.DispatchTime
#endif

@Suite(.concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct InternalsClientManagerTests {

    @Test
    func manager_whenRegister_shouldBeEqual() async throws {
        // Given: this manager's own table, not `.shared`. What is under test is that one
        // configuration reuses its own client, and `.shared` is a process-wide pool every other
        // suite writes into concurrently (`LocalServerConcurrencyTests` alone pushes 200 distinct
        // providers through it), enough to evict this entry between the two calls below.
        let manager = Internals.ClientManager(lifetime: Internals.ClientManager.lifetime)
        let provider = Internals.SharedSessionProvider()
        let sessionConfiguration = Internals.Session.Configuration()

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        // Then
        #expect(sut1 === sut2)
    }

    @Test
    func manager_whenRegisterWithDifferentConfiguration_shouldBeNotEqual() async throws {
        // Given: an isolated table, same reason as the test above.
        let manager = Internals.ClientManager(lifetime: Internals.ClientManager.lifetime)
        let provider = Internals.SharedSessionProvider()

        let sessionConfiguration1 = Internals.Session.Configuration()

        var sessionConfiguration2 = Internals.Session.Configuration()
        sessionConfiguration2.timeout.connect = 1_000_000_000_000

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration1
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration2
        )

        // Then
        #expect(sut1 !== sut2)
    }

    /// A pooled-client cache collision: `Internals.Proxy.connectHeaders` must be part of
    /// `Hashable`, otherwise `Internals.Session.Configuration.==` (this manager's cache key)
    /// would treat two sessions whose proxy differed only in CONNECT headers as
    /// interchangeable. `connectHeaders` is commonly where proxy-auth secrets distinct per
    /// session live, so sharing a pooled client here would silently carry one session's proxy
    /// credentials into a request meant for a different one's.
    @Test
    func manager_whenRegisterWithDifferentProxyConnectHeaders_shouldBeNotEqual() async throws {
        // Given
        let manager = Internals.ClientManager.shared
        let provider = Internals.SharedSessionProvider()

        var firstConnectHeaders = Internals.HTTPHeaders()
        firstConnectHeaders.add(name: "Proxy-Authorization", value: "Bearer first-session-token")

        var secondConnectHeaders = Internals.HTTPHeaders()
        secondConnectHeaders.add(name: "Proxy-Authorization", value: "Bearer second-session-token")

        var sessionConfiguration1 = Internals.Session.Configuration()
        sessionConfiguration1.proxy = .init(
            host: "proxy.example.com",
            port: 8_080,
            connection: .http,
            authorization: nil,
            connectHeaders: firstConnectHeaders
        )

        var sessionConfiguration2 = Internals.Session.Configuration()
        sessionConfiguration2.proxy = .init(
            host: "proxy.example.com",
            port: 8_080,
            connection: .http,
            authorization: nil,
            connectHeaders: secondConnectHeaders
        )

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration1
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration2
        )

        // Then
        #expect(sut1 !== sut2)
    }

    /// A pooled-client cache collision: `Internals.Decompression.==` must not compare only the
    /// set of `Content-Encoding` values, otherwise a session configured with a custom algorithm
    /// declaring `"gzip"` would be indistinguishable from one configured with the built-in
    /// placeholder for `async-http-client`'s own gzip decoding. The two need opposite
    /// `HTTPClient.Decompression` settings, which `Internals.Session.Configuration.build()` bakes
    /// into the client at construction, so sharing one here would either double-decode the custom
    /// session's body or leave the native session's body compressed.
    @Test
    func manager_whenRegisterWithDifferentDecompressionAlgorithmKinds_shouldBeNotEqual() async throws {
        // Given
        let manager = Internals.ClientManager.shared
        let provider = Internals.SharedSessionProvider()

        var sessionConfiguration1 = Internals.Session.Configuration()
        sessionConfiguration1.decompression = .enabled(
            algorithms: [InternalsDecompressionTests.MockGzipAlgorithm()],
            limit: .none
        )

        var sessionConfiguration2 = Internals.Session.Configuration()
        sessionConfiguration2.decompression = .enabled(
            algorithms: [InternalsDecompressionTests.MockCustomAlgorithmNamedGzip()],
            limit: .none
        )

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration1
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration2
        )

        // Then
        #expect(sut1 !== sut2)
    }

    @Test
    func manager_expiringClients() async throws {
        // Given
        let lifetime: Int64 = 2_500_000_000
        let manager = Internals.ClientManager(lifetime: lifetime)
        let provider = Internals.SharedSessionProvider()
        let sessionConfiguration = Internals.Session.Configuration()

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        try await _Concurrency.Task.sleep(nanoseconds: UInt64(lifetime) * 3)

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        // Then
        #expect(sut1 !== sut2)
    }

    // MARK: - Table bounds

    /// `_table` has a ceiling: a workload producing configurations that never compare equal to a
    /// pooled one would otherwise grow it forever, and make every `_reusableItem` scan, which is
    /// linear, walk the whole accumulated list on the way to finding nothing.
    @Test
    func manager_whenManyDistinctConfigurationsAreRegistered_shouldNotGrowPastMaximumCount() async throws {
        // Given
        let maximumCount = 8
        let manager = Internals.ClientManager(
            lifetime: 5 * 60 * 1_000_000_000,
            maximumCount: maximumCount
        )
        let provider = Internals.SharedSessionProvider()

        // When: every configuration differs, so none of them can ever reuse another's client.
        for index in 0..<(maximumCount * 4) {
            var sessionConfiguration = Internals.Session.Configuration()
            sessionConfiguration.timeout.connect = Int64(1_000_000_000 + index)

            _ = try await manager.client(
                provider: provider,
                sessionConfiguration: sessionConfiguration
            )
        }

        // Then
        #expect(manager.count <= maximumCount)
    }

    /// The ceiling is a bound on bookkeeping, never a gate on service.
    ///
    /// Only an idle client is ever a candidate for eviction, so a table whose every entry is
    /// mid-request has nothing to give up. What must *not* happen then is the caller waiting for
    /// one to free up, being refused, or having a live request's connections torn down to make
    /// room: a request in hand always wins over the ceiling, which the periodic `lifetime` sweep
    /// and the next idle insert bring back down anyway.
    @Test
    func manager_whenEveryPooledClientIsBusy_shouldStillHandOutANewClientImmediately() async throws {
        try await withHangingTCPServer { port in
            // Given: a table filled to its ceiling, with every single entry mid-request.
            let maximumCount = 2
            let manager = Internals.ClientManager(
                lifetime: 5 * 60 * 1_000_000_000,
                maximumCount: maximumCount
            )
            let provider = Internals.SharedSessionProvider()

            var busy = [Internals.Client]()

            // Held for the duration: dropping the handle releases the request's `TaskSeed`, which
            // tears the request down and makes its client idle again, the very state this test
            // needs never to happen.
            var inFlight = [Internals.UnsafeTask<HTTPClient.Response>]()

            for index in 0..<maximumCount {
                var sessionConfiguration = Internals.Session.Configuration()
                sessionConfiguration.timeout.connect = Int64(60_000_000_000 + index)

                let client = try await manager.client(
                    provider: provider,
                    sessionConfiguration: sessionConfiguration
                )

                // The server accepts and then says nothing, so this stays in flight for the rest
                // of the test rather than racing it.
                inFlight.append(
                    try await client.execute(
                        request: try HTTPClient.Request(url: "http://127.0.0.1:\(port)/"),
                        logger: nil
                    )
                )

                busy.append(client)
            }

            #expect(busy.allSatisfy { $0.isRunning })
            #expect(manager.count == maximumCount)

            // When: one more distinct configuration arrives with no room left for it.
            var overflowing = Internals.Session.Configuration()
            overflowing.timeout.connect = 90_000_000_000

            #if canImport(Darwin)
            let start = DispatchTime.now().uptimeNanoseconds
            #else
            let start = ContinuousClock.now
            #endif

            let overflow = try await manager.client(
                provider: provider,
                sessionConfiguration: overflowing
            )

            // Then: served without waiting for a busy client, the ceiling overshot rather than
            // enforced, and nothing in flight was torn down to get there. The bound is not a
            // speed claim: a caller that waited for a client to free up would wait for the 60 s
            // request that holds it, or for ever, and a loaded runner takes a second or more
            // over a call that does nothing but bookkeeping.
            #if canImport(Darwin)
            #expect(DispatchTime.now().uptimeNanoseconds - start < 30_000_000_000)
            #else
            #expect(ContinuousClock.now - start < .seconds(30))
            #endif
            #expect(manager.count == maximumCount + 1)
            #expect(busy.allSatisfy { $0.isRunning })
            #expect(!overflow.isRunning)

            for task in inFlight {
                task().callAsFunction()
            }
        }
    }

    /// A client handed out but not yet used looks exactly like an idle pooled one: `isRunning`
    /// only becomes `true` once a request is actually asked of it. Evicting *and shutting down*
    /// on that basis would race every caller in the gap between resolving a client and
    /// executing through it, which a 200-session burst hit for real (`LocalServerConcurrencyTests`,
    /// `HTTPClientError.alreadyShutdown`).
    ///
    /// Un-caching it is fine: the caller's own reference keeps it alive, and
    /// `Internals.Client.deinit` retires it afterwards.
    @Test
    func manager_whenEvictingAnIdleClientSomeoneStillHolds_shouldNotShutItDown() async throws {
        // Given: a client resolved but not yet used (idle, and the oldest entry in the table,
        // so the first thing any eviction reaches for).
        let maximumCount = 2
        let manager = Internals.ClientManager(
            lifetime: 5 * 60 * 1_000_000_000,
            maximumCount: maximumCount
        )
        let provider = Internals.SharedSessionProvider()

        var resolved = Internals.Session.Configuration()
        resolved.timeout.connect = 60_000_000_000

        let held = try await manager.client(provider: provider, sessionConfiguration: resolved)
        #expect(!held.isRunning)

        // When: enough other configurations arrive to push it out of the table.
        for index in 0..<(maximumCount * 3) {
            var sessionConfiguration = Internals.Session.Configuration()
            sessionConfiguration.timeout.connect = Int64(1_000_000_000 + index)

            _ = try await manager.client(
                provider: provider,
                sessionConfiguration: sessionConfiguration
            )
        }

        #expect(manager.count <= maximumCount)

        // A shutdown started by the eviction would run detached, so give one time to land rather
        // than racing it to the assertion below.
        try await _Concurrency.Task.sleep(nanoseconds: 500_000_000)

        // Then: nothing closed it behind the caller's back. `shutdown()` answers `true` only when
        // *this* call is what actually closed the client.
        #expect(try await held.shutdown())
    }

    /// `Internals.RedirectConfiguration.==` answers `false` for `.strategy` against everything,
    /// itself included, so a `.strategy` entry could never be handed back to anyone: the linear
    /// scan looking for one is guaranteed to walk the whole list and find nothing, and the entry
    /// itself would only sit in the table, with its whole connection pool and TLS context, until
    /// the idle sweep or the ceiling got to it. So it is neither searched for nor stored; the
    /// caller owns the client, and the client shuts itself down once nothing refers to it.
    @Test
    func manager_whenConfigurationCarriesARedirectStrategy_shouldNotBeReusedNorTracked() async throws {
        // Given
        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)
        let provider = Internals.SharedSessionProvider()

        var sessionConfiguration = Internals.Session.Configuration()
        sessionConfiguration.redirectConfiguration = .strategy(NeverFollowingRedirectStrategy())

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        // Then
        #expect(sut1 !== sut2)
        #expect(manager.count == 0)
    }

    /// The case the table used to cover for: nothing but the request keeps the client alive once
    /// the caller has its response, and the request has to be enough, however it ends.
    @Test
    func manager_whenRequestWithRedirectStrategyCompletes_shouldNotAccumulateClients() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        localServer.insert(try LocalServer.ResponseConfiguration(jsonObject: "ok"), at: uri)
        defer { localServer.cleanup(at: uri) }

        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)
        let provider = Internals.SharedSessionProvider()

        var sessionConfiguration = Internals.Session.Configuration()
        sessionConfiguration.redirectConfiguration = .strategy(NeverFollowingRedirectStrategy())
        sessionConfiguration.secureConnection = {
            var secureConnection = Internals.SecureConnection()
            secureConnection.certificateVerification = .some(.none)
            return secureConnection
        }()

        let requests = 10
        var weakClients = [WeakClient]()

        // When
        for _ in 0..<requests {
            let weakClient = try await {
                let client = try await manager.client(
                    provider: provider,
                    sessionConfiguration: sessionConfiguration
                )

                let response = try await client.execute(
                    request: try HTTPClient.Request(url: "https://\(localServer.baseURL)\(uri)"),
                    logger: nil
                ).response()

                #expect(response.status == .ok)

                return WeakClient(client)
            }()

            weakClients.append(weakClient)
        }

        // Then
        #expect(manager.count == 0)
        #expect(await WeakClient.allReleased(weakClients))
    }

    @Test
    func manager_whenRequestWithRedirectStrategyIsCancelled_shouldReleaseTheClient() async throws {
        try await withHangingTCPServer { port in
            // Given
            let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)

            var sessionConfiguration = Internals.Session.Configuration()
            sessionConfiguration.redirectConfiguration = .strategy(NeverFollowingRedirectStrategy())

            // When: a request that is still waiting for an answer is cancelled.
            let weakClient = try await {
                let client = try await manager.client(
                    provider: Internals.SharedSessionProvider(),
                    sessionConfiguration: sessionConfiguration
                )

                let task = try await client.execute(
                    request: try HTTPClient.Request(url: "http://127.0.0.1:\(port)/"),
                    logger: nil
                )

                #expect(client.isRunning)

                task()()

                await #expect(throws: (any Error).self) {
                    _ = try await task.response()
                }

                return WeakClient(client)
            }()

            // Then
            #expect(manager.count == 0)
            #expect(await WeakClient.allReleased([weakClient]))
        }
    }

    @Test
    func manager_whenRequestWithRedirectStrategyFails_shouldReleaseTheClient() async throws {
        // Given: nothing listens on the port the listener was just bound to.
        let port = try await withHangingTCPServer { $0 }
        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)

        var sessionConfiguration = Internals.Session.Configuration()
        sessionConfiguration.redirectConfiguration = .strategy(NeverFollowingRedirectStrategy())
        // A refused connection is only reported once the connect window (10s by default) is over.
        sessionConfiguration.timeout.connect = 500_000_000

        // When
        let weakClient = try await {
            let client = try await manager.client(
                provider: Internals.SharedSessionProvider(),
                sessionConfiguration: sessionConfiguration
            )

            let task = try await client.execute(
                request: try HTTPClient.Request(url: "http://127.0.0.1:\(port)/"),
                logger: nil
            )

            await #expect(throws: (any Error).self) {
                _ = try await task.response()
            }

            return WeakClient(client)
        }()

        // Then
        #expect(manager.count == 0)
        #expect(await WeakClient.allReleased([weakClient]))
    }

    /// The ordinary configuration still pools, so the short-circuit above can't have been written
    /// too broadly.
    @Test
    func manager_whenConfigurationCarriesNoRedirectStrategy_shouldStillBePooled() async throws {
        // Given
        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)
        let provider = Internals.SharedSessionProvider()

        var sessionConfiguration = Internals.Session.Configuration()
        sessionConfiguration.redirectConfiguration = .follow(max: 5, allowCycles: false)

        // When
        let sut1 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        let sut2 = try await manager.client(
            provider: provider,
            sessionConfiguration: sessionConfiguration
        )

        // Then
        #expect(sut1 === sut2)
        #expect(manager.count == 1)
    }

    /// `cleanupIfNeeded()` decides first and shuts down after, so that several expired clients
    /// drain concurrently instead of one `await` at a time inside `lock`, which every client
    /// resolution in the process also has to take.
    ///
    /// Whether the drains genuinely overlap isn't crisply observable from here (nothing lets a
    /// test hold one client's shutdown open), so this pins the behaviour that has to be
    /// preserved: a backlog of expired clients is still fully retired in one sweep.
    @Test
    func manager_whenSeveralClientsExpire_shouldRetireAllOfThemInOneSweep() async throws {
        // Given: a lifetime long enough that creating the clients cannot itself outlast it, even
        // on a machine busy running the rest of the suite. Shorter ones (250ms, then 2s) both let
        // the first sweep fire mid-setup under a full-suite run.
        let lifetime: Int64 = 5_000_000_000
        let manager = Internals.ClientManager(lifetime: lifetime)
        let provider = Internals.SharedSessionProvider()

        let clientCount = 4

        for index in 0..<clientCount {
            var sessionConfiguration = Internals.Session.Configuration()
            sessionConfiguration.timeout.connect = Int64(1_000_000_000 + index)

            _ = try await manager.client(
                provider: provider,
                sessionConfiguration: sessionConfiguration
            )
        }

        // Not asserted to be all of them: creating four clients can itself outlast the lifetime on a
        // runner starved enough, and the sweep that fires meanwhile retires the ones that had
        // already gone idle. That is not what is under test, and the clients created after it are
        // retired by the next sweep, which the wait below is long enough to see.
        #expect(manager.count <= clientCount)

        // When: the scheduled sweep fires, once everything has been idle past `lifetime`. Polled
        // rather than slept through: the sweep is a detached `.utility` task, so when exactly it
        // gets to run is up to the scheduler, and a fixed sleep only ever encodes a guess about
        // how contended the machine is.
        //
        // Up to two minutes, not the twenty seconds this once waited: on a CI runner starved enough
        // that the sweep's `.utility` task doesn't get to run for that long, the clients were all
        // still there when the wait ended. Waiting costs nothing when the sweep does run, which
        // ends the loop at once.
        var remaining = manager.count
        for _ in 0..<1_200 where remaining > 0 {
            try await _Concurrency.Task.sleep(nanoseconds: 100_000_000)
            remaining = manager.count
        }

        // Then
        #expect(remaining == 0)
    }

    @Test
    func manager_whenCallingTaskIsCancelledBeforeItRuns_shouldThrowCancellationError() async throws {
        // Given
        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)
        let provider = Internals.SharedSessionProvider()
        let sessionConfiguration = Internals.Session.Configuration()

        // When
        // `AsyncLock` never aborts acquisition, so this only fails if `client(provider:
        // sessionConfiguration:)` checks cancellation itself once inside the lock. The task waits
        // for the cancellation before it asks, or it can run past the check before `cancel()` is
        // called, which a stalled runner makes likely.
        let task = _Concurrency.Task<Internals.Client, Error> {
            while !_Concurrency.Task.isCancelled {
                try? await _Concurrency.Task.sleep(nanoseconds: 1_000_000)
            }

            return try await manager.client(
                provider: provider,
                sessionConfiguration: sessionConfiguration
            )
        }
        task.cancel()

        // Then
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    // MARK: - Sweep

    /// A client with nothing in flight reads as idle, and so does one between two calls a caller makes in a
    /// row (cache revalidation's `HEAD`, then the real `GET`): `isRunning` is `false` for the whole gap. What
    /// tells them apart is `operationGeneration`, bumped by every operation that finishes. A client that
    /// finished one since the sweep last looked was in use more recently than its `readAt` says, so the
    /// sweep refreshes it instead of un-pooling it, however old `readAt` is.
    ///
    /// The sweep is run by hand, at an instant chosen to be past `lifetime` for everything in the table, so
    /// the age of the client is a fact of the test rather than a wait for it.
    @Test
    func manager_whenAnOperationCompletedSinceTheClientWasLastTouched_sweepShouldKeepItPooledOnce() async throws {
        try await withHangingTCPServer { port in
            // Given: a pooled client, recorded at generation zero.
            let lifetime: Int64 = 5 * 60 * 1_000_000_000
            let manager = Internals.ClientManager(lifetime: lifetime)
            let provider = Internals.SharedSessionProvider()
            let sessionConfiguration = Internals.Session.Configuration()

            let client = try await manager.client(provider: provider, sessionConfiguration: sessionConfiguration)
            let generation = client.operationGeneration
            #expect(manager.count == 1)

            // And an operation that starts and finishes on it: a request that is cancelled while it waits.
            let task = try await client.execute(
                request: try HTTPClient.Request(url: "http://127.0.0.1:\(port)/"),
                logger: nil
            )

            #expect(client.isRunning)
            task()()

            await #expect(throws: (any Error).self) {
                _ = try await task.response()
            }

            // Polled: the operation is closed from the event loop, after the caller already has its answer.
            for _ in 0..<6_000 where client.isRunning {
                try await _Concurrency.Task.sleep(nanoseconds: 10_000_000)
            }

            try #require(!client.isRunning)
            try #require(client.operationGeneration != generation)

            // When: the sweep runs with the client idle and, by age alone, long expired.
            let afterLifetime = Self.instant(after: lifetime)
            await manager.cleanupIfNeeded(at: afterLifetime)

            // Then: it was active since it was last looked at, so it stays, and is still the one handed out.
            #expect(manager.count == 1)

            let again = try await manager.client(provider: provider, sessionConfiguration: sessionConfiguration)
            #expect(again === client)

            // And that grace is for the operation that earned it. With nothing completed since, the same
            // client, once it is past `lifetime` again, is un-pooled by the next sweep. A new instant: handing it
            // out just now refreshed `readAt`.
            await manager.cleanupIfNeeded(at: Self.instant(after: lifetime))
            #expect(manager.count == 0)
        }
    }

    /// The sweep takes its instant when it is asked to run, so a client resolved between that and the sweep
    /// looking at the table is stamped *after* that instant. `now - readAt` is then negative, which on the unsigned
    /// Darwin clock traps (`arithmetic overflow` in `isExpired`) and took the whole test process down once.
    /// An item newer than the instant being judged is simply not expired.
    @Test
    func manager_whenAClientIsNewerThanTheSweepInstant_sweepShouldKeepItAndNotTrap() async throws {
        // Given: an instant taken before the client exists, as a sweep that has not looked at the table
        // yet has, and a client resolved after it.
        let manager = Internals.ClientManager(lifetime: 5 * 60 * 1_000_000_000)
        let provider = Internals.SharedSessionProvider()
        let sessionConfiguration = Internals.Session.Configuration()

        let before = Internals.ClientManager.monotonicNow()

        let client = try await manager.client(provider: provider, sessionConfiguration: sessionConfiguration)
        #expect(manager.count == 1)

        // When
        await manager.cleanupIfNeeded(at: before)

        // Then
        #expect(manager.count == 1)

        let again = try await manager.client(provider: provider, sessionConfiguration: sessionConfiguration)
        #expect(again === client)
    }

    /// The sweep only reads and edits the table, which `tableLock` already makes atomic, so it has no reason
    /// to queue behind the lock client resolution holds. It runs at a low priority, and `AsyncLock` does not
    /// raise the priority of whoever holds it or is next in line: a resolver waiting on that lock while a
    /// low priority sweep sits in the queue ahead of it waits for the sweep to be scheduled, which under low
    /// power mode or thermal pressure can take a long time.
    ///
    /// Run here with the resolution lock held, as it is for as long as a resolution builds a client.
    @Test
    func manager_sweepShouldNotWaitForTheResolutionLock() async throws {
        // Given: a pooled client, past `lifetime` by the instant the sweep is run at, and the resolution lock
        // held, as in the middle of another resolution.
        let lifetime: Int64 = 5 * 60 * 1_000_000_000
        let manager = Internals.ClientManager(lifetime: lifetime)
        let provider = Internals.SharedSessionProvider()
        let sessionConfiguration = Internals.Session.Configuration()

        _ = try await manager.client(provider: provider, sessionConfiguration: sessionConfiguration)
        try #require(manager.count == 1)

        await manager.lock.lock()
        let afterLifetime = Self.instant(after: lifetime)

        // When
        let remaining: Int

        do {
            remaining = try await completing(within: 60) {
                await manager.cleanupIfNeeded(at: afterLifetime)
                return manager.count
            }
        } catch {
            manager.lock.unlock()
            throw error
        }

        manager.lock.unlock()

        // Then: it finished with the lock still held, and did its job.
        #expect(remaining == 0)
    }

    /// A moment `nanoseconds` past now, on the clock the sweep reads.
    private static func instant(after nanoseconds: Int64) -> Internals.ClientManager.MonotonicInstant {
        #if canImport(Darwin)
        DispatchTime.now().uptimeNanoseconds + UInt64(nanoseconds) + 1
        #else
        ContinuousClock.now.advanced(by: .nanoseconds(nanoseconds + 1))
        #endif
    }
}

/// Runs `body` against a TCP listener that accepts connections and then says nothing at all.
///
/// A request sent here stays genuinely in flight (`Internals.Client.isRunning` stays `true`)
/// for as long as the test needs, instead of racing it to completion the way a request to a
/// real or an unreachable endpoint would.
func withHangingTCPServer<Result>(
    _ body: (Int) async throws -> Result
) async throws -> Result {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    let channel = try await ServerBootstrap(group: group)
        .serverChannelOption(ChannelOptions.backlog, value: 256)
        // No handlers at all: whatever arrives is simply never answered.
        .childChannelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
        .bind(host: "127.0.0.1", port: 0)
        .get()

    do {
        let result = try await body(channel.localAddress?.port ?? 0)
        try? await channel.close()
        try? await group.shutdownGracefully()
        return result
    } catch {
        try? await channel.close()
        try? await group.shutdownGracefully()
        throw error
    }
}

/// Observes a client without keeping it alive, so a test can tell when the last reference to it
/// (the one a request holds until it finishes included) is gone.
private struct WeakClient {

    private weak var client: Internals.Client?

    init(_ client: Internals.Client) {
        self.client = client
    }

    /// Polled, since a request releases its client from the event loop, after the result the
    /// caller was waiting on has already been delivered.
    static func allReleased(_ clients: [WeakClient]) async -> Bool {
        for _ in 0..<200 {
            if clients.allSatisfy({ $0.client == nil }) {
                return true
            }

            try? await _Concurrency.Task.sleep(nanoseconds: 50_000_000)
        }

        return false
    }
}

/// Only has to exist: `Internals.RedirectConfiguration.==` never looks at what a `.strategy`
/// carries, it answers `false` for the case itself.
private struct NeverFollowingRedirectStrategy: Internals.RedirectStrategy {

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        .doNotFollow
    }
}

#endif
