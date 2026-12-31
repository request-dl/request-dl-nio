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

/// A body that is read by a task that is cancelled is not a body that ended: the read throws, and
/// what was read before is not a whole response.
struct DownloadTaskCancellationTests {

    private enum Outcome: Sendable, CustomStringConvertible {
        case ended(bytes: Int)
        case threw(String, bytes: Int)

        var description: String {
            switch self {
            case .ended(let bytes): return "ended after \(bytes) bytes"
            case .threw(let name, let bytes): return "threw \(name) after \(bytes) bytes"
            }
        }
    }

    /// Reads the body of `/resource`, and cancels its own task after the first chunk, while the
    /// server holds the rest back.
    private func readCancellingAfterTheFirstChunk(
        executor: TransferTestExecutor,
        server: TransferServer
    ) async -> Outcome {
        let cancelled = AsyncSignal()
        let reading = _Concurrency.Task { () -> Outcome in
            var total = 0

            do {
                let result = try await DownloadTask {
                    BaseURL(.http, host: "127.0.0.1:\(server.port)")
                    Path("/resource")
                    executor.pinnedSession
                }
                .result()

                for try await chunk in result.payload {
                    total += chunk.count

                    if total > 0 {
                        withUnsafeCurrentTask { $0?.cancel() }
                        cancelled.signal()
                    }
                }

                return .ended(bytes: total)
            } catch {
                return .threw(String(describing: type(of: error)), bytes: total)
            }
        }

        // The server holds the body back, so a read that does not end when it is cancelled
        // waits until the server gives up, two minutes later. The limit is counted from the
        // cancellation: a full run can leave this test waiting its turn for longer than the
        // read itself takes.
        let outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask { await reading.value }

            group.addTask {
                // Throws when the read ended without ever being cancelled, and there is then
                // nothing to time.
                guard (try? await cancelled.wait()) != nil else {
                    return nil
                }

                try? await _Concurrency.Task.sleep(nanoseconds: 60_000_000_000)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .threw("NeverReturned", bytes: 0)
        }

        return outcome
    }

    @Test(arguments: TransferTestExecutor.allCases)
    func aReadCancelledAfterTheFirstChunk_throwsAndDoesNotEndAsIfItWasWhole(
        executor: TransferTestExecutor
    ) async throws {
        try await withTransferServer(.init(length: 2_000_000, isChunked: true)) { server in
            // Given: the body stops at 100 000 bytes, with the connection open.
            server.holdsDownloadAt = 100_000

            // When
            let outcome = await readCancellingAfterTheFirstChunk(executor: executor, server: server)
            server.holdsDownloadAt = nil

            // Then
            guard case .threw(let name, _) = outcome else {
                Issue.record("The read \(outcome) and was given as a response")
                return
            }

            #expect(name == "CancellationError" || name == "TaskCancelledError", "\(name)")
        }
    }
}
