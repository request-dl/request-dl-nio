//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// How many writes an upload costs on the executors built on AsyncHTTPClient, where each write
/// has a fixed cost and is reported as one `UploadStep`.
@Suite(.serialized, .nonFatalWatchdog)
struct UploadChunkSizeTests {

    private static let bodySize = 16 * 1_048_576

    static let executors = TransferTestExecutor.allCases.filter(\.isNIO)

    /// Sixty-four writes of 256 KiB, the whole body once. Before 4.7.0 the same body went out in
    /// 1,024 writes of 16 KiB.
    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenNoChunkSizeIsSet_aSixteenMebibyteBodyGoesOutInSixtyFourWrites(
        executor: TransferTestExecutor
    ) async throws {
        let server = try await UploadScenarioServer()

        do {
            // Given
            var steps: [Int] = []
            var status: UInt?

            // When
            let response = try await UploadTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/sink")
                RequestMethod(.post)
                executor.pinnedSession
                Payload(data: Data(repeating: 0x2A, count: Self.bodySize))
            }
            .result()

            for try await step in response {
                switch step {
                case .upload(let step):
                    steps.append(step.chunkSize)
                case .download(let step):
                    status = step.head.status.code
                    for try await _ in step.bytes {}
                }
            }

            // Then
            #expect(status == 200)
            #expect(server.sinkBytes == Self.bodySize)
            #expect(steps.count == 64)
            #expect(steps.allSatisfy { $0 == 256 * 1_024 })
        } catch {
            await server.stop()
            throw error
        }

        await server.stop()
    }
}

#endif
