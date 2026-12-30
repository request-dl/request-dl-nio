//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Dispatch
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// What an upload reports on the executors built on AsyncHTTPClient when the body is sent more
/// than once (a `307` or `308`) or keeps going after the head of the answer came in.
@Suite(.serialized, .nonFatalWatchdog)
struct UploadHopAndProgressTests {

    private static let bodySize = 4 * 1_024 * 1_024

    /// The server reads this at 3.3 MB/s for 4.5 seconds, which is more than twice the read
    /// timeout of two seconds, and the rest at once. What the kernel buffers of the two sockets
    /// hold (up to about 4 MiB on the sending side on Linux) is sent without the server reading
    /// it, so the body is much bigger than the 15 MB the server reads slowly: the client is still
    /// writing when the slow part ends, on any buffer size up to about 17 MB.
    private static let slowBodySize = 32 * 1_024 * 1_024

    static let executors = TransferTestExecutor.allCases.filter(\.isNIO)

    // MARK: - A failure on the hop that sends the body again

    /// The first hop takes the whole body and answers `307` later; the second resets the
    /// connection after a MiB. The reset used to be appended to the upload stream, closed by the
    /// end of the first hop, and was lost.
    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenTheHopAfterA307FailsMidBody_theTaskThrowsThatFailure(executor: TransferTestExecutor) async throws {
        try await withServer { server in
            for _ in 0..<5 {
                // When
                let error = await #expect(throws: (any Error).self) {
                    try await Self.upload(to: server, path: "/redirect-after-body/reset", executor: executor)
                        .collectData()
                        .result()
                }

                // Then
                #expect(!(error is RequestFailureError), "got \(String(describing: error))")
            }
        }
    }

    // MARK: - An answer that comes before the body is all sent

    /// The server answers `200` and its headers at once and reads the body slowly, 16 KiB every
    /// 5 ms, for longer than twice the read timeout. What goes out after the head is activity:
    /// the read timeout must not end an upload that is moving.
    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenTheHeadComesFirstAndTheBodyIsReadSlowly_theUploadIsNotTimedOut(
        executor: TransferTestExecutor
    ) async throws {
        try await withServer { server in
            // Given
            let monitor = RecordingMonitor()
            let start = DispatchTime.now().uptimeNanoseconds

            // When
            let result = try await UploadTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/early-head")
                RequestMethod(.post)
                executor.pinnedSession
                Timeout(.seconds(2), for: .read)
                Payload(data: Data(repeating: 0x2A, count: Self.slowBodySize))
            }
            .monitor(monitor)
            .collectData()
            .result()

            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000

            try await eventually(timeout: 10) { monitor.hasEnded }

            // Then
            #expect(result.head.status.code == 200)
            #expect(elapsed >= 4, "the slow read ended after \(elapsed) s, before twice the read timeout")
            #expect(server.earlyHeadBytes == Self.slowBodySize)
            #expect(monitor.uploads.last?.total == Self.slowBodySize)
        }
    }

    // MARK: - Progress across a redirect that keeps the body

    /// The first hop takes the whole body, then `307`. A monitor counts the second send from zero,
    /// and never past the size of the body.
    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenA307ComesAfterTheWholeBody_theMonitorCountsTheSecondSendFromZero(
        executor: TransferTestExecutor
    ) async throws {
        try await withServer { server in
            // Given
            let monitor = RecordingMonitor()

            // When
            let result = try await Self.upload(to: server, path: "/redirect-after-body/sink", executor: executor)
                .monitor(monitor)
                .collectData()
                .result()

            try await eventually(timeout: 10) { monitor.hasEnded }

            // Then
            #expect(result.head.status.code == 200)
            #expect(server.sinkBytes == Self.bodySize)
            #expect(monitor.uploads.allSatisfy { $0.total <= Self.bodySize })
            #expect(monitor.uploads.last?.total == Self.bodySize)
        }
    }

    /// The first hop is cut by a `308` before the server read anything. The steps add up to the
    /// size of the body, not to both hops, and so does the monitor.
    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenA308CutsTheFirstHop_theStepsAddUpToTheBody(executor: TransferTestExecutor) async throws {
        try await withServer { server in
            // Given
            let monitor = RecordingMonitor()
            var steps = 0
            var status: UInt?

            // When
            let response = try await Self.upload(to: server, path: "/redirect", executor: executor)
                .monitor(monitor)
                .result()

            for try await step in response {
                switch step {
                case .upload(let step):
                    steps += step.chunkSize
                case .download(let step):
                    status = step.head.status.code
                    for try await _ in step.bytes {}
                }
            }

            try await eventually(timeout: 10) { monitor.hasEnded }

            // Then
            #expect(status == 200)
            #expect(server.sinkBytes == Self.bodySize)
            #expect(steps == Self.bodySize)
            #expect(monitor.uploads.allSatisfy { $0.total <= Self.bodySize })
            #expect(monitor.uploads.last?.total == Self.bodySize)
        }
    }

    // MARK: - Private methods

    private static func upload(
        to server: UploadScenarioServer,
        path: String,
        executor: TransferTestExecutor
    ) -> UploadTask<some Property> {
        UploadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path(path)
            RequestMethod(.post)
            executor.pinnedSession
            Payload(data: Data(repeating: 0x2A, count: Self.bodySize))
        }
    }

    private func withServer(_ body: (UploadScenarioServer) async throws -> Void) async throws {
        let server = try await UploadScenarioServer()

        do {
            try await body(server)
        } catch {
            await server.stop()
            throw error
        }

        await server.stop()
    }
}

#endif
