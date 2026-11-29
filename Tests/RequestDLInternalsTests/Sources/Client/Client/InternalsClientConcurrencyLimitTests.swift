//
// See LICENSE for this package's licensing information.
//

// `Internals.Client` (AsyncHTTPClient-backed) only exists under `canImport(NIOCore)`;
// `.urlSession` has its own separate `Internals.URLSessionClient` with no equivalent
// `maximumConcurrentConnections` semaphore to test here.
#if canImport(NIOCore)

import AsyncHTTPClient
import NIOCore
import NIOPosix
@_spi(Testing) import SwiftAsyncStream
import SwiftAsyncTesting
import Testing

@testable @_spi(Testing) import RequestDLInternals
@testable import RequestDLTestSupport

@Suite(.concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct InternalsClientConcurrencyLimitTests {

    @Test
    func execute_whenMaximumConcurrentConnectionsSet_limitsInFlightRequests() async throws {
        try await withHangingServer { port in
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            let client = Internals.Client(
                eventLoopGroupProvider: .shared(group),
                configuration: .init(),
                maximumConcurrentConnections: 2
            )

            let startedCounter = StartedCounter()
            let requestCount = 5
            let releaseSignal = AsyncSignal()

            try await withThrowingTaskGroup(of: Void.self) { taskGroup in
                for _ in 0..<requestCount {
                    taskGroup.addTask {
                        let request = try HTTPClient.Request(url: "http://127.0.0.1:\(port)/")
                        let task = try await client.execute(request: request, logger: nil)
                        await startedCounter.increment()

                        // Holds the permit until the assertion below has observed the queue,
                        // then releases it the same way `InternalsUnsafeTaskTests` does: cancel
                        // the awaiting task, which drives `UnsafeTask`'s cancel path and, with
                        // it, the semaphore signal.
                        let responseTask = _Concurrency.Task { try? await task.response() }
                        try? await releaseSignal.wait()
                        responseTask.cancel()
                        _ = await responseTask.value
                    }
                }

                // Deterministic rather than sleep-based: waits until exactly
                // `requestCount - 2` requests are queued behind the semaphore, which can only
                // happen once the other 2 have already acquired a permit, i.e. once the
                // concurrency limit is actually in effect, not after a guessed wall-clock
                // delay that a loaded CI runner can blow through.
                try await client.connectionSemaphoreForTesting?.waitForWaiters(requestCount - 2, timeout: 5)

                // Then: only as many requests as the configured limit have actually acquired a
                // permit; the rest are still queued on the semaphore.
                #expect(client.connectionSemaphoreForTesting?.waitingCount == requestCount - 2)
                #expect(client.connectionSemaphoreForTesting?.availablePermits == 0)

                releaseSignal.signal()
                try await taskGroup.waitForAll()
            }

            // Then: every request eventually got its turn once earlier ones released theirs.
            #expect(await startedCounter.value == requestCount)

            _ = try? await client.shutdown()
            try await group.shutdownGracefully()
        }
    }

    /// The slot is held by a `ThrottlePermit` that only the completion of the request refers to, so a
    /// response that is dropped without being read or cancelled gives it back, and does so once: a
    /// second request of a session with a limit of one gets in, and the permits are not more than
    /// there were.
    ///
    /// What this cannot reach is the case the permit was made for: a request whose event loop was
    /// shut down, so that the closure that gives the slot back is dropped and never runs. A client
    /// whose loops are gone cannot be shut down (NIO traps on it), so that is only covered by the
    /// tests of `ThrottlePermit` itself.
    @Test
    func execute_whenTheResponseIsDropped_givesTheSlotBackOnce() async throws {
        try await withHangingServer { port in
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            let client = Internals.Client(
                eventLoopGroupProvider: .shared(group),
                configuration: .init(),
                maximumConcurrentConnections: 1
            )

            let semaphore = try #require(client.connectionSemaphoreForTesting)
            let url = "http://127.0.0.1:\(port)/"

            // Given: the only slot, taken by a request in flight.
            var holder: Internals.UnsafeTask<HTTPClient.Response>? = try await client.execute(
                request: try HTTPClient.Request(url: url),
                logger: nil
            )

            #expect(semaphore.availablePermits == 0)

            // When: nobody holds it any more.
            holder = nil
            _ = holder

            // Then: the slot comes back, and the next request can have it.
            try await eventually(timeout: 30) { semaphore.availablePermits == 1 }

            let next = try await client.execute(request: try HTTPClient.Request(url: url), logger: nil)
            #expect(semaphore.availablePermits == 0)

            let nextResponse = _Concurrency.Task { try? await next.response() }
            nextResponse.cancel()
            _ = await nextResponse.value

            #expect(semaphore.availablePermits == 1)

            _ = try? await client.shutdown()
            try await group.shutdownGracefully()
        }
    }

    /// A request that is cancelled while it waits for a slot is over: it must not stay queued behind
    /// requests that can be in flight for as long as the server cares to keep them, nor take a slot when
    /// its turn comes.
    @Test
    func execute_whenCancelledWhileWaitingForASlot_throwsAtOnceAndKeepsTheSlotsIntact() async throws {
        try await withHangingServer { port in
            // Given: a limit of one, and a request holding it.
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            let client = Internals.Client(
                eventLoopGroupProvider: .shared(group),
                configuration: .init(),
                maximumConcurrentConnections: 1
            )

            let semaphore = try #require(client.connectionSemaphoreForTesting)
            let url = "http://127.0.0.1:\(port)/"

            let holder = try await client.execute(request: try HTTPClient.Request(url: url), logger: nil)
            #expect(semaphore.availablePermits == 0)

            // And a second one, queued behind it.
            let queued = _Concurrency.Task {
                try await client.execute(request: try HTTPClient.Request(url: url), logger: nil)
            }

            try await semaphore.waitForWaiters(1, timeout: 30)

            // When
            queued.cancel()

            // Then: it leaves the queue without the holder having had to finish.
            try await semaphore.waitForWaiters(0, timeout: 30)

            await #expect(throws: CancellationError.self) {
                _ = try await queued.value
            }

            #expect(semaphore.availablePermits == 0)

            // And the holder's slot is still the only one, and comes back when the holder is done.
            let holderResponse = _Concurrency.Task { try? await holder.response() }
            holderResponse.cancel()
            _ = await holderResponse.value

            #expect(semaphore.availablePermits == 1)

            _ = try? await client.shutdown()
            try await group.shutdownGracefully()
        }
    }

    /// A caller queued for a slot counts the client as busy for as long as it waits, which is what
    /// keeps `Internals.ClientManager`'s sweep and its ceiling eviction from un-pooling a client
    /// that still has callers waiting on it. Registered after the wait instead, the client reads
    /// idle in the instant a slot is handed on, and a second client (with a semaphore of its own)
    /// can be created beside it.
    @Test
    func execute_whileWaitingForASlot_countsTheClientAsBusy() async throws {
        // Given: a limit of one, with its only slot taken by something that is not a request.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let client = Internals.Client(
            eventLoopGroupProvider: .shared(group),
            configuration: .init(),
            maximumConcurrentConnections: 1
        )

        let semaphore = try #require(client.connectionSemaphoreForTesting)
        try await semaphore.wait()
        #expect(!client.isRunning)

        // When
        let queued = _Concurrency.Task {
            try await client.execute(request: try HTTPClient.Request(url: "http://127.0.0.1:1/"), logger: nil)
        }

        try await semaphore.waitForWaiters(1, timeout: 30)

        // Then
        #expect(client.isRunning)

        // And a caller that gives up leaves the client idle again.
        queued.cancel()
        try await semaphore.waitForWaiters(0, timeout: 30)

        await #expect(throws: CancellationError.self) {
            _ = try await queued.value
        }

        #expect(!client.isRunning)

        semaphore.signal()

        _ = try? await client.shutdown()
        try await group.shutdownGracefully()
    }
}

private actor StartedCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

#endif
