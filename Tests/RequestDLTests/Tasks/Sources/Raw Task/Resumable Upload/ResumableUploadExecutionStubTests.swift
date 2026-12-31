//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream
import Testing

@_spi(Private) @testable import RequestDL
@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.Date
#endif

#if canImport(Darwin)
import struct Foundation.URLError
#endif

/// The execution of a resumable upload against a client that does what the test says, for what no
/// server can be made to do: an executor that fails to start a request, a cancellation that lands
/// at an exact point, a response body that breaks after its head.
struct ResumableUploadExecutionStubTests {

    // MARK: - Private types

    private struct StubError: Error, Equatable {}

    private struct ScriptedClient: RequestExecutingClient {

        let script: @Sendable (RequestConfiguration) async throws -> SessionTask

        func execute(
            configuration: RequestConfiguration,
            decompression: Internals.Decompression,
            cache: (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)?,
            logger: Internals.TaskLogger?,
            transferControl: Internals.TransferControl?
        ) async throws -> SessionTask {
            try await script(configuration)
        }

        func revalidationHead(
            configuration: RequestConfiguration,
            logger: Internals.TaskLogger?,
            metrics: Internals.RequestMetricsCollector?
        ) async throws -> Internals.ResponseHead {
            ResumableUploadExecutionStubTests.head(status: 304)
        }
    }

    // MARK: - Failing to start

    @Test
    func anExecutorThatFailsToStartARequest_failsTheUpload() async throws {
        // Given
        let execution = try await Self.execution(client: ScriptedClient { _ in throw StubError() })

        // When
        execution.start()

        // Then
        await #expect(throws: StubError.self) {
            for try await _ in execution.response {}
        }
    }

    // MARK: - Cancelling

    @Test
    func cancellingBeforeItStarts_sendsNothing() async throws {
        // Given
        let started = LockedValueBox(false)
        let execution = try await Self.execution(
            client: ScriptedClient { _ in
                started.withLockedValue { $0 = true }
                throw StubError()
            }
        )

        // When
        execution.makeSeed()()
        execution.start()

        // Then
        await #expect(throws: CancellationError.self) {
            for try await _ in execution.response {}
        }

        #expect(!started.withLockedValue { $0 })
    }

    @Test
    func droppingTheSeed_cancelsTheUpload() async throws {
        // Given
        let started = LockedValueBox(false)
        let execution = try await Self.execution(
            client: ScriptedClient { _ in
                started.withLockedValue { $0 = true }
                throw StubError()
            }
        )

        // When: whoever held the response lets go of it.
        var seed: Internals.TaskSeed? = execution.makeSeed()
        seed = nil
        _ = seed

        execution.start()

        // Then
        await #expect(throws: CancellationError.self) {
            for try await _ in execution.response {}
        }

        #expect(!started.withLockedValue { $0 })
    }

    @Test
    func cancellingWhileTheExecutorStartsARequest_cancelsThatRequest() async throws {
        // Given: an executor that takes its time, and a request that can be told it is cancelled.
        let entered = LockedValueBox(false)
        let cancelled = LockedValueBox(false)
        let gate = Gate()

        let execution = try await Self.execution(
            client: ScriptedClient { _ in
                entered.withLockedValue { $0 = true }
                await gate.wait()

                return await Self.sessionTask(
                    head: Self.head(status: 201, headers: [("Location", "/uploads/1")]),
                    seed: Internals.TaskSeed { cancelled.withLockedValue { $0 = true } }
                )
            }
        )

        execution.start()
        try await eventually { entered.withLockedValue { $0 } }

        // When
        execution.makeSeed()()
        gate.open()

        // Then
        await #expect(throws: (any Error).self) {
            for try await _ in execution.response {}
        }

        #expect(cancelled.withLockedValue { $0 })
    }

    // MARK: - Where the server puts the upload

    @Test(arguments: [false, true])
    func anUploadTheServerPutsOnAnotherOrigin_getsTheCredentialsOnlyWhenAskedTo(_ forwards: Bool) async throws {
        // Given: a creation answered with another origin, and a body that is being sent there.
        let sent = LockedValueBox<[String: String?]>([:])
        let gate = Gate()

        let execution = try await Self.execution(
            forwardsCredentialsToOtherOrigins: forwards,
            client: ScriptedClient { configuration in
                sent.withLockedValue {
                    $0[configuration.method ?? ""] = configuration.headers.first(name: "Authorization")
                }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(
                    head: Self.head(status: 201, headers: [("Location", "https://uploads.example.net/u/1")])
                )
            }
        )

        execution.start()
        try await eventually { sent.withLockedValue { $0 }.keys.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()

        // Then: the creation went to the server the caller named, so it always carries them.
        try await eventually { sent.withLockedValue { $0 }.keys.contains("DELETE") }

        let headers = sent.withLockedValue { $0 }
        let expected: String? = forwards ? "Bearer token" : nil

        #expect(headers["PUT"] == "Bearer token")
        #expect(headers["PATCH"] == expected)
        #expect(headers["DELETE"] == expected)
    }

    // MARK: - What the server is told when the upload is cancelled

    @Test
    func cancellingAnUploadThatWasCreated_terminatesIt() async throws {
        // Given: a creation that is answered, and a body that is being sent.
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()

        // Then: the server is told, with the upload's own URL.
        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH", "DELETE"])
    }

    @Test
    func aServerThatCannotBeToldTheUploadIsAbandoned_doesNotMatter() async throws {
        // Given: the executor fails to start the request that tells it.
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "DELETE" {
                    throw StubError()
                }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()

        // Then: it was tried, and that is all there is to it.
        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }
        await #expect(throws: (any Error).self) {
            for try await _ in execution.response {}
        }
    }

    /// The request that tells the server waits for a slot like any other (`maximumConcurrentConnections`),
    /// and a session full of requests that never end never gives one. It is given as long as the
    /// answer is worth, in all, and then stops waiting, instead of holding the client and the
    /// request's configuration for good.
    @Test
    func aTerminationThatNeverStarts_isGivenUpOn() async throws {
        // Given: the executor does not start the request that tells the server until it is cancelled.
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()
        let cancelled = LockedValueBox(false)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "DELETE" {
                    try await withTaskCancellationHandler {
                        try await _Concurrency.Task.sleep(nanoseconds: 600_000_000_000)
                    } onCancel: {
                        cancelled.withLockedValue { $0 = true }
                    }
                }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()

        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }

        // Then: it stops waiting once the budget for it is spent.
        try await eventually(timeout: 30) { cancelled.withLockedValue { $0 } }
    }

    @Test
    func aProtocolWithNoWayToAbandonAnUpload_isNeverTold() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            dialect: NoCancellationDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)

        // Then
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH"])
    }

    @Test
    func cancellingBeforeTheServerSaidWhereTheUploadIs_hasNothingToTerminate() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }
                await gate.wait()
                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PUT") }

        // When
        execution.makeSeed()()
        gate.open()
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)

        // Then
        #expect(methods.withLockedValue { $0 } == ["PUT"])
    }

    @Test
    func cancellingAnUploadThatIsComplete_doesNotTerminateIt() async throws {
        // Given: the response of the upload has arrived, and its body has not ended.
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "PATCH" {
                    return await Self.sessionTask(head: Self.head(status: 200), body: .endless)
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()

        var iterator = execution.response.makeAsyncIterator()
        var step = try await iterator.next()

        while case .upload = step {
            step = try await iterator.next()
        }

        // When
        execution.makeSeed()()
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)

        // Then: there is nothing on the server to free, it has the whole of it.
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH"])
    }

    @Test
    func cancellingWhenAskedToKeepTheUpload_doesNotTerminateIt() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            cancellation: .keepOnServer,
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When
        execution.makeSeed()()
        gate.open()
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)

        // Then
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH"])
    }

    // MARK: - A server whose offset does not hold still

    /// Two replicas behind one balancer that hold 10 and 5 bytes, and answer in turn. The offset
    /// that is adopted moves forward and back, and what counts as progress is getting past the
    /// furthest the server was ever said to be, not past where it last said it was.
    @Test
    func aServerWhoseOffsetKeepsMovingBackAndForth_isGivenUpOn() async throws {
        // Given
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                let count = patches.withLockedValue { value -> Int in
                    value += 1
                    return value
                }

                // A server that would be satisfied after enough of this, so that a client that
                // never gives up ends the test instead of hanging it.
                guard count <= 40 else {
                    return await Self.sessionTask(head: Self.head(status: 200))
                }

                return await Self.sessionTask(
                    head: Self.head(status: 409, headers: [("Upload-Offset", count.isMultiple(of: 2) ? "5" : "10")])
                )
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.conflictingOffsets)) {
            for try await _ in execution.response {}
        }

        // The first, and the three that were allowed after it, give or take the one that moved forward.
        #expect(patches.withLockedValue { $0 } <= 6)
    }

    @Test
    func attemptsThatMoveNothingNew_waitBeforeTheNextOne() async throws {
        // Given: a server that disagrees, and says it holds nothing, every time. The wait is recorded
        // among the requests instead of being waited for, so what is asserted is the order of what
        // happened, and not how long it took.
        let events = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            delay: 7,
            sleep: { delay in events.withLockedValue { $0.append("wait \(delay)") } },
            client: ScriptedClient { configuration in
                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                events.withLockedValue { $0.append("PATCH") }
                return await Self.sessionTask(head: Self.head(status: 409, headers: [("Upload-Offset", "0")]))
            }
        )

        // When
        execution.start()

        await #expect(throws: UploadResumptionError(.conflictingOffsets)) {
            for try await _ in execution.response {}
        }

        // Then: each attempt after the first waited, instead of asking again right away, and the one
        // that ends it did not wait for a failure that was already decided.
        #expect(events.withLockedValue { $0 } == ["PATCH", "wait 7", "PATCH", "wait 7", "PATCH", "wait 7", "PATCH"])
    }

    @Test
    func aServerThatMovesForwardOnEveryConflict_isNotMadeToWaitBetweenThem() async throws {
        // Given: each `PATCH` is answered with a conflict that is further along than the last, which is
        // progress, and no reason to wait.
        let patches = LockedValueBox(0)
        let waits = LockedValueBox<[UInt64]>([])

        let execution = try await Self.execution(
            delay: 5_000_000_000,
            sleep: { delay in waits.withLockedValue { $0.append(delay) } },
            client: ScriptedClient { configuration in
                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                let count = patches.withLockedValue { value -> Int in
                    value += 1
                    return value
                }

                guard count < 5 else {
                    return await Self.sessionTask(head: Self.head(status: 200))
                }

                return await Self.sessionTask(
                    head: Self.head(status: 409, headers: [("Upload-Offset", String(count * 100))])
                )
            }
        )

        // When
        execution.start()
        for try await _ in execution.response {}

        // Then: it never waited.
        #expect(patches.withLockedValue { $0 } == 5)
        #expect(waits.withLockedValue { $0 }.isEmpty)
    }

    /// tus: the server keeps part of every `PATCH`, loses data once (it held 600, and says 100 when
    /// it is asked), and then climbs back 100 at a time. Every `PATCH` after the loss moved the
    /// upload forward, so none of them is a reason to give up, though none passes 600.
    @Test
    func aPartialAnswerThatMovesForwardAfterTheServerLostData_isProgress() async throws {
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "POST":
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "100"), ("Upload-Length", "1000")])
                    )
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    let offset = Int(configuration.headers.first(name: "Upload-Offset") ?? "0") ?? 0

                    switch count {
                    case 1:
                        return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "600")]))
                    case 2:
                        return await Self.sessionTask(head: Self.head(status: 409))
                    default:
                        return await Self.sessionTask(
                            head: Self.head(status: 204, headers: [("Upload-Offset", String(min(offset + 100, 1_000)))])
                        )
                    }
                default:
                    return await Self.sessionTask(head: Self.head(status: 204))
                }
            }
        )

        execution.start()
        for try await _ in execution.response {}

        #expect(patches.withLockedValue { $0 } == 11)
    }

    /// The server held 600 once, lost data, and now keeps 100 bytes of each `PATCH`: until it is
    /// past 600 again, every answer is past where that attempt began and short of the 600 it once
    /// held. None is charged to the budget (the upload does finish), but each waits, or the number
    /// of attempts made back to back would depend on the size of the upload and each would resend
    /// the rest of the body.
    @Test
    func aPartialAnswerBelowTheFurthestTheServerHeld_waitsWithoutSpendingTheBudget() async throws {
        let events = LockedValueBox<[String]>([])
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            delay: 7,
            sleep: { delay in events.withLockedValue { $0.append("wait \(delay)") } },
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "POST":
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "100"), ("Upload-Length", "1000")])
                    )
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    let offset = Int(configuration.headers.first(name: "Upload-Offset") ?? "0") ?? 0
                    events.withLockedValue { $0.append("PATCH \(offset)") }

                    switch count {
                    case 1:
                        return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "600")]))
                    case 2:
                        return await Self.sessionTask(head: Self.head(status: 409))
                    default:
                        return await Self.sessionTask(
                            head: Self.head(status: 204, headers: [("Upload-Offset", String(min(offset + 100, 1_000)))])
                        )
                    }
                default:
                    return await Self.sessionTask(head: Self.head(status: 204))
                }
            }
        )

        execution.start()
        for try await _ in execution.response {}

        // The conflict that moved nothing waited, and so did each answer that climbed back up to the
        // 600 and no further. Past it, the upload moves, and does not wait.
        #expect(
            events.withLockedValue { $0 } == [
                "PATCH 0", "PATCH 600", "wait 7",
                "PATCH 100", "wait 7", "PATCH 200", "wait 7", "PATCH 300", "wait 7",
                "PATCH 400", "wait 7", "PATCH 500", "wait 7",
                "PATCH 600", "PATCH 700", "PATCH 800", "PATCH 900",
            ]
        )
    }

    /// tus: a partial answer that holds nothing new waits like any other attempt that moved nothing.
    @Test
    func aPartialAnswerThatHoldsNothingNew_waitsBeforeTheNextAttempt() async throws {
        let events = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            delay: 7,
            sleep: { delay in events.withLockedValue { $0.append("wait \(delay)") } },
            client: ScriptedClient { configuration in
                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                events.withLockedValue { $0.append("PATCH") }
                return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "0")]))
            }
        )

        execution.start()

        await #expect(throws: UploadResumptionError(.conflictingOffsets)) {
            for try await _ in execution.response {}
        }

        #expect(events.withLockedValue { $0 } == ["PATCH", "wait 7", "PATCH", "wait 7", "PATCH", "wait 7", "PATCH"])
    }

    @Test
    func aTusUploadWithAContentEncodingOnAnyLine_isRefused() async throws {
        var configuration = RequestConfiguration()
        configuration.headers.set(name: "Content-Encoding", value: "identity")
        configuration.headers.add(name: "Content-Encoding", value: "gzip")

        #expect(throws: UploadResumptionError(.contentEncodingNotSupported)) {
            try TUSResumableUploadDialect().validate(configuration)
        }

        configuration.headers.set(name: "Content-Encoding", value: "identity")
        #expect(throws: Never.self) {
            try TUSResumableUploadDialect().validate(configuration)
        }
    }

    // MARK: - Where the upload lives

    @Test
    func anUploadURLThatEndsInASlash_isSentToWithTheSlash() async throws {
        // Given
        let urls = LockedValueBox<[String: String]>([:])

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                urls.withLockedValue { $0[configuration.method ?? ""] = configuration.url }

                if configuration.method == "PATCH" {
                    return await Self.sessionTask(head: Self.head(status: 200))
                }

                return await Self.sessionTask(
                    head: Self.head(status: 201, headers: [("Location", "https://example.com/files/abc/")])
                )
            }
        )

        // When
        execution.start()
        for try await _ in execution.response {}

        // Then
        #expect(urls.withLockedValue { $0["PATCH"] } == "https://example.com/files/abc/")
    }

    // MARK: - Cancelling, again

    @Test
    func cancellingTwice_tellsTheServerOnce() async throws {
        // Given: a body that is being sent.
        let methods = LockedValueBox<[String]>([])
        let gate = Gate()

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                if configuration.method == "PATCH" {
                    await gate.wait()
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        execution.start()
        try await eventually { methods.withLockedValue { $0 }.contains("PATCH") }

        // When: whoever holds the response, and the seed it dropped, both end it.
        execution.cancel()
        execution.cancel()
        gate.open()

        // Then
        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }
        try await _Concurrency.Task.sleep(nanoseconds: 300_000_000)
        #expect(methods.withLockedValue { $0 }.filter { $0 == "DELETE" }.count == 1)
    }

    @Test
    func cancellingWhileTheResponseWaitsForItsReader_endsTheUpload() async throws {
        // Given: a response whose body nobody reads, so the execution is held back in front of
        // room that is never made.
        let delivered = LockedValueBox(false)
        let reference = WeakReference<ResumableUploadExecution>()

        do {
            let execution = try await Self.execution(
                client: ScriptedClient { configuration in
                    if configuration.method == "PATCH" {
                        delivered.withLockedValue { $0 = true }
                        return await Self.sessionTask(
                            head: Self.head(status: 200),
                            body: .piecesThenEndless(count: 8, size: 1_048_576)
                        )
                    }

                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            )

            reference.value = execution
            execution.start()

            try await eventually { delivered.withLockedValue { $0 } }
            try await _Concurrency.Task.sleep(nanoseconds: 500_000_000)

            // When
            execution.cancel()
        }

        // Then: nothing is left holding the execution.
        try await eventually(timeout: 10) { reference.value == nil }
    }

    // MARK: - A body that breaks

    @Test
    func aResponseBodyThatBreaksAfterItsHead_failsTheBody() async throws {
        // Given
        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                if configuration.method == "PATCH" {
                    return await Self.sessionTask(
                        head: Self.head(status: 200),
                        body: .failure(StubError())
                    )
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()

        // Then: the head is handed over, and the body is what fails.
        var iterator = execution.response.makeAsyncIterator()
        var step = try await iterator.next()

        while case .upload = step {
            step = try await iterator.next()
        }

        guard case .download(let download) = step else {
            Issue.record("Expected the response of the upload")
            return
        }

        #expect(download.head.status.code == 200)

        await #expect(throws: StubError.self) {
            for try await _ in download.bytes {}
        }
    }

    /// The response body of the upload is relayed piece by piece and in order, whatever shape the
    /// pieces have: empty, and a slice of a larger `Data`, which does not start at zero.
    ///
    /// Behavior only: the relay used to wrap each piece in an `Internals.DataBuffer` and now hands
    /// it over as an `Internals.Chunk`, which nothing here can tell apart.
    @Test
    func theResponseBodyOfTheUpload_isRelayedInOrder() async throws {
        // Given
        let whole = Data("0123456789abcdef".utf8)
        let pieces = [Data("first".utf8), Data(), whole[4..<10], Data("last".utf8)]

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                if configuration.method == "PATCH" {
                    return await Self.sessionTask(head: Self.head(status: 200), body: .pieces(pieces))
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()

        var iterator = execution.response.makeAsyncIterator()
        var step = try await iterator.next()

        while case .upload = step {
            step = try await iterator.next()
        }

        guard case .download(let download) = step else {
            Issue.record("Expected the response of the upload")
            return
        }

        var body = Data()
        for try await piece in download.bytes {
            body.append(piece)
        }

        // Then
        #expect(body == Data("first".utf8) + whole[4..<10] + Data("last".utf8))
    }

    // MARK: - A server that fails after it kept everything

    /// The application answered the `PATCH` that completed the upload, after the server stored
    /// every byte of it, with a `500` and a body of its own, and said the upload is complete. That is
    /// what the caller is owed, as it was before a `5xx` on a `PATCH` was retried, and it is handed
    /// over at once: the upload may be gone from the server by the time it is asked, and the draft
    /// says not to resume after such an answer.
    @Test
    func anIETFFailureThatSaysTheUploadIsComplete_isTheResponseOfTheUploadWithoutAskingTheServer() async throws {
        // Given: the server removed the upload once it was complete.
        let methods = LockedValueBox<[String]>([])
        let failure = Data(#"{"error":"validation failed"}"#.utf8)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 500, headers: [("Upload-Complete", "?1")]),
                        body: .pieces([failure])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.head(status: 404))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then: what the application said, and the server was not asked anything.
        #expect(status == 500)
        #expect(body == failure)
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH"])
    }

    /// The server says the upload is complete, so what it answered is the application's, whichever
    /// the status: a `409` for a name that is taken, a `404` for a folder that is not there. Neither is
    /// an offset that disagrees (which has to say `?0`) or an upload that is lost.
    @Test(arguments: [409, 404, 410] as [UInt])
    func anIETFAnswerThatSaysTheUploadIsComplete_isTheResponseWhateverItsStatus(_ status: UInt) async throws {
        // Given: the upload is gone from the server once it is complete.
        let methods = LockedValueBox<[String]>([])
        let answer = Data(#"{"error":"conflict"}"#.utf8)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: status, headers: [("Upload-Complete", "?1")]),
                        body: .pieces([answer])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.head(status: 404))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (code, body) = try await Self.response(of: execution)

        // Then: handed over at once, with the server asked nothing and nothing sent again.
        #expect(code == status)
        #expect(body == answer)
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH"])
    }

    /// An IETF failure that does not say the upload is complete may be anything in front of the
    /// server: it is not handed over, and when the server then says it holds everything there is
    /// no answer of the application to give.
    @Test
    func anIETFFailureThatDoesNotSayTheUploadIsComplete_isNotTheResponseOfTheUpload() async throws {
        // Given
        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 504),
                        body: .pieces([Data("<html>gateway timeout</html>".utf8)])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.completeHead)
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.completedWithoutResponse)) {
            for try await _ in execution.response {}
        }
    }

    /// A tus server failed after it stored everything (a hook that refuses the finished upload, say):
    /// the answer is the server's, as `Tus-Resumable` says, so it is what the caller is owed.
    @Test
    func aTusFailureOfTheTusServer_whenItHoldsTheWholeBody_isTheResponseOfTheUpload() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])
        let failure = Data(#"{"error":"validation failed"}"#.utf8)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 500, headers: [("Tus-Resumable", "1.0.0")]),
                        body: .pieces([failure])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.completeHead)
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 500)
        #expect(body == failure)
        #expect(methods.withLockedValue { $0 } == ["POST", "PATCH", "HEAD"])
    }

    /// A load balancer timed out after the tus server stored the last byte. The page it answered is
    /// not the server's, and the upload did succeed: the caller must not read a 504 and send it all
    /// again.
    @Test
    func aTusFailureOfAGateway_whenTheServerHoldsTheWholeBody_endsWithWhatTheServerSays() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 504),
                        body: .pieces([Data("<html>gateway timeout</html>".utf8)])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.completeHead)
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 204)
        #expect(body.isEmpty)
    }

    /// The same, for the answer that tus does keep: the `PATCH` was failed by the tus server, which
    /// then says it holds only part of the body, so what it answered was not the end of the upload.
    @Test
    func aTusFailureOfTheTusServer_whenItHoldsPartOfTheBody_isSentAgainAndNotHandedOver() async throws {
        // Given
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(
                            head: Self.head(status: 503, headers: [("Tus-Resumable", "1.0.0")]),
                            body: .pieces([Data("try later".utf8)])
                        )
                    }

                    return await Self.sessionTask(
                        head: Self.head(status: 204, headers: [("Upload-Offset", "1000")])
                    )
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "0"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 204)
        #expect(body.isEmpty)
        #expect(patches.withLockedValue { $0 } == 2)
    }

    #if canImport(Darwin)
    /// What was kept from an attempt does not outlive it. The first attempt is failed by the tus
    /// server and the server holds part of the body; the second loses its connection and the server
    /// then holds all of it. The answer of the first is not the answer to the request that completed
    /// the upload, so it is not what the caller gets: the answer to the offset query is.
    @Test
    func aKeptTusFailure_doesNotOutliveTheAttemptItAnswered() async throws {
        // Given
        let patches = LockedValueBox(0)
        let heads = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(
                            head: Self.head(status: 503, headers: [("Tus-Resumable", "1.0.0")]),
                            body: .pieces([Data("stale".utf8)])
                        )
                    }

                    throw URLError(.networkConnectionLost)
                case "HEAD":
                    let count = heads.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    let offset = count == 1 ? "500" : "1000"

                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", offset), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 200)
        #expect(body.isEmpty)
    }
    #endif

    @Test
    func aFailedPatchOfAnUploadTheServerHoldsPartOf_isSentAgainAndTheFailureIsNotHandedOver() async throws {
        // Given: the first `PATCH` fails, and the server says it holds nothing.
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(
                            head: Self.head(status: 503),
                            body: .pieces([Data("try later".utf8)])
                        )
                    }

                    return await Self.sessionTask(head: Self.head(status: 200), body: .pieces([Data("done".utf8)]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(
                            status: 204,
                            headers: [("Upload-Offset", "0"), ("Upload-Length", "1000"), ("Upload-Complete", "?0")]
                        )
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 200)
        #expect(body == Data("done".utf8))
        #expect(patches.withLockedValue { $0 } == 2)
    }

    /// A body that is longer than what is kept is not the sort of thing an application answers with,
    /// and the upload ends as it does when the answer is lost.
    @Test
    func aTusFailureWithABodyTooLongToKeep_endsWithWhatTheServerSays() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 500, headers: [("Tus-Resumable", "1.0.0")]),
                        body: .pieces([Data(repeating: 1, count: 2_000_000)])
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.completeHead)
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then: the answer that was not kept is not given, the server's own answer is.
        #expect(status == 204)
        #expect(body.isEmpty)
    }

    @Test
    func aTusFailureWhoseBodyBreaks_endsWithWhatTheServerSays() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 500, headers: [("Tus-Resumable", "1.0.0")]),
                        body: .failure(StubError())
                    )
                case "HEAD":
                    return await Self.sessionTask(head: Self.completeHead)
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then: the body that broke is a reason not to keep it, and not one to fail.
        #expect(status == 204)
        #expect(body.isEmpty)
    }

    // MARK: - A server that holds every byte and has not been told it is the last

    /// IETF: every byte stored is not the upload complete. The `PATCH` that says it is the last has
    /// to be sent, with nothing to carry, and its answer is the response of the upload.
    @Test
    func anIETFUploadHeldWholeButNotComplete_isCompletedWithAnEmptyPatch() async throws {
        // Given
        let patches = LockedValueBox<[(offset: String?, complete: String?)]>([])

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value.append(
                            (
                                configuration.headers.first(name: "Upload-Offset"),
                                configuration.headers.first(name: "Upload-Complete")
                            )
                        )

                        return value.count
                    }

                    return await Self.sessionTask(head: Self.head(status: count == 1 ? 503 : 200))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(
                            status: 204,
                            headers: [("Upload-Offset", "1000"), ("Upload-Length", "1000"), ("Upload-Complete", "?0")]
                        )
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, _) = try await Self.response(of: execution)

        // Then
        #expect(status == 200)

        let sent = patches.withLockedValue { $0 }
        #expect(sent.map(\.offset) == ["0", "1000"])
        #expect(sent.map(\.complete) == ["?1", "?1"])
    }

    // MARK: - A tus answer that is not one

    /// A gateway answers the `PATCH` in the place of the server, with a `200` and no offset. What
    /// the server holds is asked, and the upload goes on from there.
    @Test
    func aTusSuccessWithoutAnOffset_isNotTakenForTheEndOfTheUpload() async throws {
        // Given
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(
                            head: Self.head(status: 200),
                            body: .pieces([Data("<html>login</html>".utf8)])
                        )
                    }

                    return await Self.sessionTask(
                        head: Self.head(status: 204, headers: [("Upload-Offset", "1000")])
                    )
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "0"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then: the answer that is handed over is the one of the server.
        #expect(status == 204)
        #expect(body.isEmpty)
        #expect(patches.withLockedValue { $0 } == 2)
    }

    /// The server did get all of it, though what answered did not say so: the answer to the offset
    /// query is tus's own, and is what is handed over, not the page of the gateway.
    @Test
    func aTusSuccessWithoutAnOffset_whenTheServerHoldsEverything_endsWithWhatTheServerSays() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(
                        head: Self.head(status: 200),
                        body: .pieces([Data("<html>login</html>".utf8)])
                    )
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "1000"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, body) = try await Self.response(of: execution)

        // Then
        #expect(status == 200)
        #expect(body.isEmpty)
    }

    @Test
    func aTusServerThatKeepsAnsweringSuccessWithoutAnOffset_failsWithTheOffsetItNeverGave() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 200))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "0"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.offsetRejected(status: 200))) {
            for try await _ in execution.response {}
        }
    }

    // MARK: - Statuses that mean "not now", and the ones that mean "gone" (tus)

    /// A server that locks an upload while another request holds it (tusd before 2.0) answers `423`
    /// until that request ends. tus clients retry it; this one gave the `423` as the response.
    @Test
    func aTusPatchAnswered423_isAskedAboutAndSentAgain() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(
                            head: Self.head(status: 423, headers: [("Tus-Resumable", "1.0.0")])
                        )
                    }

                    return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "1000")]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "0"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, _) = try await Self.response(of: execution)

        // Then
        #expect(status == 204)
        #expect(methods.withLockedValue { $0 } == ["POST", "PATCH", "HEAD", "PATCH"])
    }

    @Test
    func aTusHeadAnswered423_isAskedAgain() async throws {
        // Given: a `PATCH` that is answered without saying what the server holds is asked about, and
        // the first time the server is asked it is locked.
        let heads = LockedValueBox(0)

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 204))
                case "HEAD":
                    let count = heads.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(head: Self.head(status: 423))
                    }

                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "1000"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        let (status, _) = try await Self.response(of: execution)

        // Then
        #expect(status == 200)
        #expect(heads.withLockedValue { $0 } == 2)
    }

    @Test
    func aTusUploadThatStaysLocked_failsAsUnavailableOnceTheBudgetIsSpent() async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH", "HEAD":
                    return await Self.sessionTask(head: Self.head(status: 423, headers: [("Tus-Resumable", "1.0.0")]))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.serverUnavailable(status: 423))) {
            for try await _ in execution.response {}
        }
    }

    /// The IETF draft has no `423`: it is an answer of the application, and stays the response.
    @Test
    func anIETFPatchAnswered423_isTheResponse() async throws {
        // Given
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                patches.withLockedValue { $0 += 1 }
                return await Self.sessionTask(head: Self.head(status: 423))
            }
        )

        // When
        execution.start()
        let (status, _) = try await Self.response(of: execution)

        // Then
        #expect(status == 423)
        #expect(patches.withLockedValue { $0 } == 1)
    }

    /// A `HEAD` answered `403` is final, as it is for the `PATCH`: tus lets a server say "not found"
    /// that way, and a caller who matches `uploadLost` to start over has to see it.
    @Test(arguments: [403, 404, 410] as [UInt])
    func aTusHeadAnsweredWithAStatusOfAnUploadThatIsGone_isUploadLost(status: UInt) async throws {
        // Given
        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 503, headers: [("Tus-Resumable", "1.0.0")]))
                case "HEAD":
                    return await Self.sessionTask(head: Self.head(status: status))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.uploadLost(status: status))) {
            for try await _ in execution.response {}
        }
    }

    /// The draft lists 404 and 410 only: a `403` is a refusal, which is what it was.
    @Test
    func anIETFHeadAnswered403_isOffsetRejected() async throws {
        // Given
        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 503))
                case "HEAD":
                    return await Self.sessionTask(head: Self.head(status: 403))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.offsetRejected(status: 403))) {
            for try await _ in execution.response {}
        }
    }

    // MARK: - Retry-After

    /// What an upload waits for when its first `PATCH` is answered `status` with `headers`, the
    /// `HEAD` that follows says the server holds nothing and the second `PATCH` succeeds.
    private static func waits(
        afterPatchAnswered status: UInt,
        headers: [(String, String)],
        delay: UInt64 = 1_000_000
    ) async throws -> [UInt64] {
        let patches = LockedValueBox(0)
        let waits = LockedValueBox<[UInt64]>([])

        let execution = try await execution(
            delay: delay,
            sleep: { wait in waits.withLockedValue { $0.append(wait) } },
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await sessionTask(head: head(status: status, headers: headers))
                    }

                    return await sessionTask(head: head(status: 200))
                case "HEAD":
                    return await sessionTask(head: head(status: 204, headers: [("Upload-Offset", "0")]))
                default:
                    return await sessionTask(head: head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        execution.start()
        _ = try await response(of: execution)

        return waits.withLockedValue { $0 }
    }

    @Test(arguments: [(429, "5"), (503, "5"), (503, " 5 ")] as [(UInt, String)])
    func aRetriedAnswerThatSaysHowLongToWait_isWaitedFor(status: UInt, retryAfter: String) async throws {
        let waits = try await Self.waits(afterPatchAnswered: status, headers: [("Retry-After", retryAfter)])

        #expect(waits == [5_000_000_000])
    }

    @Test
    func aRetriedAnswerThatSaysNothing_isWaitedForTheDelay() async throws {
        let waits = try await Self.waits(afterPatchAnswered: 503, headers: [])

        #expect(waits == [1_000_000])
    }

    @Test(arguments: ["soon", "-5", "1.5", "5s"])
    func aRetryAfterThatIsNotUnderstood_isIgnored(value: String) async throws {
        let waits = try await Self.waits(afterPatchAnswered: 503, headers: [("Retry-After", value)])

        #expect(waits == [1_000_000])
    }

    @Test
    func aRetryAfterShorterThanTheDelay_doesNotShortenIt() async throws {
        let waits = try await Self.waits(
            afterPatchAnswered: 503,
            headers: [("Retry-After", "0")],
            delay: 2_000_000_000
        )

        #expect(waits == [2_000_000_000])
    }

    @Test
    func aRetryAfterThatIsTooLong_isCapped() async throws {
        let waits = try await Self.waits(afterPatchAnswered: 503, headers: [("Retry-After", "3600")])

        #expect(waits == [60_000_000_000])
    }

    @Test
    func aRetryAfterThatIsADate_isTheTimeUntilIt() {
        // Given: a date half a minute from a fixed now, so that how long the test takes to run
        // is not part of the answer.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var headers = HTTPHeaders()
        headers.set(name: "Retry-After", value: now.addingTimeInterval(30).toHTTPDateString())

        // When
        let wait = ResumableUploadTransientResponse.retryAfter(in: headers, now: now)

        // Then
        #expect(wait == 30_000_000_000)
    }

    @Test
    func aRetryAfterThatIsADate_isObeyed() async throws {
        // Given: a date far beyond the cap. The execution reads the real clock, and a slow runner
        // can put many seconds between writing the date and reading it.
        let date = Date().addingTimeInterval(3_600).toHTTPDateString()

        // When
        let waits = try await Self.waits(afterPatchAnswered: 429, headers: [("Retry-After", date)])

        // Then
        #expect(waits == [60_000_000_000])
    }

    @Test
    func aRetryAfterThatIsADateInThePast_isNoWaitAtAll() async throws {
        let date = Date().addingTimeInterval(-3_600).toHTTPDateString()
        let waits = try await Self.waits(afterPatchAnswered: 503, headers: [("Retry-After", date)])

        #expect(waits == [1_000_000])
    }

    @Test
    func aRetryAfterOfTheOffsetQuery_isWaitedForBeforeAskingAgain() async throws {
        // Given: the `PATCH` is answered `503`, and the first `HEAD` asks for a wait.
        let heads = LockedValueBox(0)
        let patches = LockedValueBox(0)
        let waits = LockedValueBox<[UInt64]>([])

        let execution = try await Self.execution(
            sleep: { wait in waits.withLockedValue { $0.append(wait) } },
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    return await Self.sessionTask(head: Self.head(status: count > 1 ? 200 : 503))
                case "HEAD":
                    let count = heads.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    guard count > 1 else {
                        return await Self.sessionTask(head: Self.head(status: 503, headers: [("Retry-After", "7")]))
                    }

                    return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "0")]))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        _ = try await Self.response(of: execution)

        // Then: the first wait is the delay, the second what the `HEAD` asked for.
        #expect(waits.withLockedValue { $0 } == [1_000_000, 7_000_000_000])
    }

    // MARK: - The offset a server states

    /// `+1000` is not a number that tus or the draft write. It is not taken for 1000: the server is
    /// asked what it holds, which is what happens with an answer that says nothing.
    @Test(arguments: ["+1000", "1000;x", "1e3", "-0", "0x3e8"])
    func aTusPatchThatStatesAnOffsetInAnotherForm_isNotBelieved(offset: String) async throws {
        // Given
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", offset)]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "1000"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()
        _ = try await Self.response(of: execution)

        // Then
        #expect(methods.withLockedValue { $0 } == ["POST", "PATCH", "HEAD"])
    }

    @Test
    func aTusPatchThatStatesTheOffsetAsDigits_isBelieved() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                guard configuration.method == "PATCH" else {
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }

                return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", "01000")]))
            }
        )

        // When
        execution.start()
        _ = try await Self.response(of: execution)

        // Then
        #expect(methods.withLockedValue { $0 } == ["POST", "PATCH"])
    }

    @Test(arguments: ["+500", "-1", "5 5", "500;x"])
    func anOffsetQueryThatStatesAnOffsetInAnotherForm_isRejected(offset: String) async throws {
        // Given
        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 503))
                case "HEAD":
                    return await Self.sessionTask(head: Self.head(status: 204, headers: [("Upload-Offset", offset)]))
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.offsetRejected(status: 204))) {
            for try await _ in execution.response {}
        }
    }

    // MARK: - An upload that is given up on

    /// The draft asks the client that gives up to cancel the upload, if it can still reach it.
    @Test
    func anUploadThatIsGivenUpOn_isTerminatedOnTheServer() async throws {
        // Given: a server that answers `503` to everything after the creation.
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                guard configuration.method == "PUT" else {
                    return await Self.sessionTask(head: Self.head(status: 503))
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()

        await #expect(throws: UploadResumptionError(.serverUnavailable(status: 503))) {
            for try await _ in execution.response {}
        }

        // Then
        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }
        #expect(methods.withLockedValue { $0 } == ["PUT", "PATCH", "HEAD", "HEAD", "HEAD", "DELETE"])
    }

    @Test
    func aTusUploadThatIsGivenUpOn_isTerminatedOnTheServer() async throws {
        // Given: a server that holds more than the body has.
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            dialect: TUSResumableUploadDialect(),
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                switch configuration.method {
                case "PATCH":
                    return await Self.sessionTask(head: Self.head(status: 503, headers: [("Tus-Resumable", "1.0.0")]))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 200, headers: [("Upload-Offset", "2000"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                }
            }
        )

        // When
        execution.start()

        await #expect(throws: UploadResumptionError.self) {
            for try await _ in execution.response {}
        }

        // Then
        try await eventually { methods.withLockedValue { $0 }.contains("DELETE") }
    }

    @Test
    func anUploadThatIsGivenUpOn_isLeftOnTheServerWhenTheCallerAskedToKeepIt() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            cancellation: .keepOnServer,
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                guard configuration.method == "PUT" else {
                    return await Self.sessionTask(head: Self.head(status: 503))
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()

        await #expect(throws: UploadResumptionError(.serverUnavailable(status: 503))) {
            for try await _ in execution.response {}
        }

        // Then
        try await _Concurrency.Task.sleep(nanoseconds: 100_000_000)
        #expect(!methods.withLockedValue { $0 }.contains("DELETE"))
    }

    @Test
    func anUploadTheServerNoLongerHas_isNotTerminated() async throws {
        // Given
        let methods = LockedValueBox<[String]>([])

        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                methods.withLockedValue { $0.append(configuration.method ?? "") }

                guard configuration.method == "PUT" else {
                    return await Self.sessionTask(head: Self.head(status: 404))
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()

        await #expect(throws: UploadResumptionError(.uploadLost(status: 404))) {
            for try await _ in execution.response {}
        }

        // Then
        try await _Concurrency.Task.sleep(nanoseconds: 100_000_000)
        #expect(!methods.withLockedValue { $0 }.contains("DELETE"))
    }

    @Test
    func aTerminationThatFails_doesNotChangeTheFailureOfTheUpload() async throws {
        // Given: the `DELETE` itself cannot be sent.
        let execution = try await Self.execution(
            client: ScriptedClient { configuration in
                switch configuration.method {
                case "PUT":
                    return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
                case "DELETE":
                    throw StubError()
                default:
                    return await Self.sessionTask(head: Self.head(status: 503))
                }
            }
        )

        // When
        execution.start()

        // Then
        await #expect(throws: UploadResumptionError(.serverUnavailable(status: 503))) {
            for try await _ in execution.response {}
        }
    }

    // MARK: - Headers the caller marked not to follow a redirect

    @Test(arguments: [false, true], [false, true])
    func anUploadTheServerPutsOnAnotherOrigin_leavesBehindWhatTheCallerMarkedNotToFollowARedirect(
        _ forwards: Bool,
        _ anyRedirect: Bool
    ) async throws {
        // Given: a key that must not follow the server to another origin, whichever the scope.
        var hidden = Internals.RedirectHiddenHeaders()
        hidden.insert(name: "X-Api-Key", onAnyRedirect: anyRedirect)

        let sent = LockedValueBox<[String: [String: String]]>([:])
        let patches = LockedValueBox(0)

        let execution = try await Self.execution(
            forwardsCredentialsToOtherOrigins: forwards,
            headers: [("X-Api-Key", "secret"), ("X-Plain", "kept")],
            redirectHiddenHeaders: hidden,
            client: ScriptedClient { configuration in
                let method = configuration.method ?? ""

                sent.withLockedValue {
                    $0[method, default: [:]]["key"] = configuration.headers.first(name: "X-Api-Key") ?? "absent"
                    $0[method, default: [:]]["plain"] = configuration.headers.first(name: "X-Plain") ?? "absent"
                    $0[method, default: [:]]["authorization"] =
                        configuration.headers.first(name: "Authorization") ?? "absent"
                }

                switch method {
                case "PATCH":
                    let count = patches.withLockedValue { value -> Int in
                        value += 1
                        return value
                    }

                    return await Self.sessionTask(head: Self.head(status: count == 1 ? 503 : 200))
                case "HEAD":
                    return await Self.sessionTask(
                        head: Self.head(status: 204, headers: [("Upload-Offset", "0"), ("Upload-Length", "1000")])
                    )
                default:
                    return await Self.sessionTask(
                        head: Self.head(status: 201, headers: [("Location", "https://uploads.example.net/u/1")])
                    )
                }
            }
        )

        // When
        execution.start()
        _ = try await Self.response(of: execution)

        // Then: the creation went to the origin the caller named, so it has the key. Nothing that
        // went to the other one does, though the credentials do when the caller asked.
        let requests = sent.withLockedValue { $0 }

        #expect(requests["PUT"]?["key"] == "secret")

        for method in ["HEAD", "PATCH"] {
            #expect(requests[method]?["key"] == "absent")
            #expect(requests[method]?["plain"] == "kept")
            #expect(requests[method]?["authorization"] == (forwards ? "Bearer token" : "absent"))
        }
    }

    @Test
    func anUploadOnTheOriginOfTheRequest_keepsWhatTheCallerMarkedNotToFollowARedirect() async throws {
        // Given: the upload is on the same origin, which is not a redirect to another one.
        var hidden = Internals.RedirectHiddenHeaders()
        hidden.insert(name: "X-Api-Key", onAnyRedirect: false)
        hidden.insert(name: "X-Other-Key", onAnyRedirect: true)

        let sent = LockedValueBox<[String?]>([])

        let execution = try await Self.execution(
            headers: [("X-Api-Key", "secret"), ("X-Other-Key", "secret")],
            redirectHiddenHeaders: hidden,
            client: ScriptedClient { configuration in
                if configuration.method == "PATCH" {
                    sent.withLockedValue {
                        $0 = [
                            configuration.headers.first(name: "X-Api-Key"),
                            configuration.headers.first(name: "X-Other-Key"),
                        ]
                    }

                    return await Self.sessionTask(head: Self.head(status: 200))
                }

                return await Self.sessionTask(head: Self.head(status: 201, headers: [("Location", "/uploads/1")]))
            }
        )

        // When
        execution.start()
        _ = try await Self.response(of: execution)

        // Then
        #expect(sent.withLockedValue { $0 } == ["secret", "secret"])
    }

    // MARK: - The client

    @Test
    func theClient_asksTheClientItWrapsToRevalidate() async throws {
        // Given
        let client = ResumableUploadClient(
            base: ScriptedClient { _ in throw StubError() },
            setup: ResumableUploadSetup(dialect: IETFResumableUploadDialect())
        )

        // When
        let head = try await client.revalidationHead(
            configuration: RequestConfiguration(),
            logger: nil,
            metrics: nil
        )

        // Then
        #expect(head.status.code == 304)
    }

    @Test
    func theClient_refusesABodyWhoseEncodingTheProtocolCannotCarry() async throws {
        // Given: a body that was compressed, which says so in `Content-Encoding`, for a protocol that
        // sends the request that carries the bytes without it.
        let sent = LockedValueBox(false)

        let client = ResumableUploadClient(
            base: ScriptedClient { _ in
                sent.withLockedValue { $0 = true }
                throw StubError()
            },
            setup: ResumableUploadSetup(dialect: TUSResumableUploadDialect())
        )

        var configuration = RequestConfiguration()
        configuration.baseURL = "https://example.com"
        configuration.method = "PUT"
        configuration.headers.set(name: "Content-Encoding", value: "gzip")
        configuration.body = await RequestBody(buffers: [Internals.DataBuffer(Data(repeating: 1, count: 100))])

        // Then: nothing was sent, and the caller is told why.
        await #expect(throws: UploadResumptionError(.contentEncodingNotSupported)) {
            _ = try await client.execute(
                configuration: configuration,
                decompression: .disabled,
                cache: nil,
                logger: nil,
                transferControl: nil
            )
        }

        #expect(!sent.withLockedValue { $0 })
    }

    @Test
    func theClient_doesNotRefuseAnEncodedBodyWhereTheProtocolCarriesTheEncoding() async throws {
        // Given: the IETF protocol creates the upload with the request that was written.
        let client = ResumableUploadClient(
            base: ScriptedClient { _ in throw StubError() },
            setup: ResumableUploadSetup(dialect: IETFResumableUploadDialect())
        )

        var configuration = RequestConfiguration()
        configuration.baseURL = "https://example.com"
        configuration.method = "PUT"
        configuration.headers.set(name: "Content-Encoding", value: "gzip")
        configuration.body = await RequestBody(buffers: [Internals.DataBuffer(Data(repeating: 1, count: 100))])

        // When
        let task = try await client.execute(
            configuration: configuration,
            decompression: .disabled,
            cache: nil,
            logger: nil,
            transferControl: nil
        )

        // Then: it ran, and failed only because the executor did.
        await #expect(throws: StubError.self) {
            for try await _ in task.response {}
        }
    }

    // MARK: - Helpers

    private final class WeakReference<Object: AnyObject>: @unchecked Sendable {
        weak var value: Object?
    }

    private final class Gate: @unchecked Sendable {

        private let lock = Lock()
        private var _isOpen = false
        private var _waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                let isOpen = lock.withLock { () -> Bool in
                    guard !_isOpen else {
                        return true
                    }

                    _waiting.append(continuation)
                    return false
                }

                if isOpen {
                    continuation.resume()
                }
            }
        }

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                _isOpen = true
                defer { _waiting = [] }
                return _waiting
            }

            for continuation in waiting {
                continuation.resume()
            }
        }
    }

    private static func head(status: UInt, headers: [(String, String)] = []) -> Internals.ResponseHead {
        Internals.ResponseHead(
            url: "https://example.com",
            status: .init(code: status, reason: ""),
            version: .init(minor: 1, major: 1),
            headers: headers.map { .init(name: $0.0, value: $0.1) },
            isKeepAlive: true
        )
    }

    /// What a server that holds the whole upload and has finished with it says when asked.
    private static var completeHead: Internals.ResponseHead {
        head(
            status: 204,
            headers: [("Upload-Offset", "1000"), ("Upload-Length", "1000"), ("Upload-Complete", "?1")]
        )
    }

    /// The head and the whole body of the response of an execution.
    private static func response(of execution: ResumableUploadExecution) async throws -> (status: UInt, body: Data) {
        var iterator = execution.response.makeAsyncIterator()
        var step = try await iterator.next()

        while case .upload = step {
            step = try await iterator.next()
        }

        guard case .download(let download) = step else {
            throw StubError()
        }

        var body = Data()

        for try await piece in download.bytes {
            body.append(piece)
        }

        return (download.head.status.code, body)
    }

    private enum Body {
        case success(Data)
        case failure(Error)

        /// A body that has begun and never ends.
        case endless

        /// A body that gives `count` pieces of `size` bytes and then never ends.
        case piecesThenEndless(count: Int, size: Int)

        /// A body of these pieces, which then ends.
        case pieces([Data])
    }

    private static func sessionTask(
        head: Internals.ResponseHead,
        body: Body = .success(Data()),
        seed: Internals.TaskSeed = .withoutCancellation
    ) async -> SessionTask {
        let upload = Internals.AsyncStream<Int>()
        let heads = Internals.AsyncStream<Internals.ResponseHead>()
        let download = Internals.AsyncStream<Internals.Chunk>()

        upload.close()
        heads.append(.success(head))
        heads.close()

        switch body {
        case .success:
            download.close()
        case .failure(let error):
            download.append(.failure(error))
        case .endless:
            break
        case .pieces(let pieces):
            for piece in pieces {
                download.append(.success(Internals.Chunk(piece)))
            }
            download.close()
        case .piecesThenEndless(let count, let size):
            for _ in 0..<count {
                download.append(.success(Internals.Chunk(Data(repeating: 7, count: size))))
            }
        }

        return SessionTask(
            seed: seed,
            response: Internals.AsyncResponse(
                logger: nil,
                uploadingBytes: 0,
                upload: upload,
                decompressionDispatch: .skip,
                readingMode: .passthrough,
                head: heads,
                download: download
            )
        )
    }

    private static func execution(
        dialect: any ResumableUploadDialect = IETFResumableUploadDialect(),
        cancellation: UploadCancellation = .terminate,
        forwardsCredentialsToOtherOrigins: Bool = false,
        delay: UInt64 = 1_000_000,
        sleep: (@Sendable (UInt64) async throws -> Void)? = nil,
        headers: [(String, String)] = [],
        redirectHiddenHeaders: Internals.RedirectHiddenHeaders = .init(),
        client: ScriptedClient
    ) async throws -> ResumableUploadExecution {
        var request = RequestConfiguration()
        request.baseURL = "https://example.com"
        request.pathComponents = ["files"]
        request.method = "PUT"
        request.headers.set(name: "Authorization", value: "Bearer token")

        for (name, value) in headers {
            request.headers.set(name: name, value: value)
        }

        let source = try await ResumableUploadSource(
            RequestBody(buffers: [Internals.DataBuffer(Data(repeating: 1, count: 1_000))])
        )

        return await ResumableUploadExecution(
            client: client,
            setup: ResumableUploadSetup(
                dialect: dialect,
                delay: delay,
                cancellation: cancellation,
                forwardsCredentialsToOtherOrigins: forwardsCredentialsToOtherOrigins,
                sleep: sleep ?? { try await Task.sleep(nanoseconds: $0) }
            ),
            request: request,
            source: source,
            decompression: .disabled,
            logger: nil,
            control: nil,
            redirectHiddenHeaders: redirectHiddenHeaders
        )
    }
}

/// The IETF dialect, for a protocol that has no way to tell a server an upload is abandoned.
private struct NoCancellationDialect: ResumableUploadDialect {

    private let base = IETFResumableUploadDialect()

    var requiresKnownLength: Bool { base.requiresKnownLength }

    func creation(for request: RequestConfiguration, length: Int64?) -> RequestConfiguration {
        base.creation(for: request, length: length)
    }

    func resource(from head: ResponseHead, createdFor request: RequestConfiguration) throws -> UploadResource {
        try base.resource(from: head, createdFor: request)
    }

    func offsetQuery(for resource: UploadResource, like request: RequestConfiguration) -> RequestConfiguration {
        base.offsetQuery(for: resource, like: request)
    }

    func report(from head: ResponseHead) throws -> UploadOffsetReport {
        try base.report(from: head)
    }

    func append(
        to resource: UploadResource,
        from offset: Int64,
        like request: RequestConfiguration
    ) -> RequestConfiguration {
        base.append(to: resource, from: offset, like: request)
    }

    func outcome(of head: ResponseHead, offset: Int64, length: Int64?) -> UploadAppendOutcome {
        base.outcome(of: head, offset: offset, length: length)
    }

    func completionResponse(from head: ResponseHead) -> ResponseHead? {
        base.completionResponse(from: head)
    }

    func cancellation(of resource: UploadResource, like request: RequestConfiguration) -> RequestConfiguration? {
        nil
    }
}
