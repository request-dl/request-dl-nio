//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// What a `DownloadTask` hands out when no ``ReadingMode`` is set, on every executor.
///
/// Before 4.7.0 the default was `ReadingMode(length: 1_024)`: the body was cut into pieces of
/// exactly 1 KiB, a piece was held back until its 1 KiB were there, and every piece cost an
/// element of the stream. The default is now the pieces the client received, with no cutting and
/// no waiting, and `ReadingMode(length:)` still cuts to exact sizes.
@Suite(.serialized, .concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct DownloadTaskReadingModeDefaultTests {

    /// Reads the whole body of `/resource` and returns the size of every piece, in order.
    private func pieceSizes(
        executor: TransferTestExecutor,
        server: TransferServer,
        readingMode: Int?
    ) async throws -> [Int] {
        let result = try await DownloadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/resource")
            executor.session

            if let readingMode {
                ReadingMode(length: readingMode)
            }
        }
        .result()

        var sizes: [Int] = []

        for try await piece in result.payload {
            sizes.append(piece.count)
        }

        return sizes
    }

    // MARK: - The old size, and the new default

    /// The size the default had before: a body of 4 MiB with `ReadingMode(length: 1_024)` is 4,096
    /// pieces of exactly 1 KiB. Written with the property, so it keeps passing when the default
    /// changes, and it is what a caller who needs the old sizes writes.
    @Test(arguments: TransferTestExecutor.allCases)
    func explicitLength_of1KiB_cutsEveryPieceToExactly1KiB(executor: TransferTestExecutor) async throws {
        try await withTransferServer(.init(length: 4 * 1_048_576)) { server in
            // When
            let sizes = try await pieceSizes(executor: executor, server: server, readingMode: 1_024)

            // Then
            #expect(sizes.reduce(0, +) == 4 * 1_048_576)
            #expect(sizes.count == 4_096)
            #expect(sizes.allSatisfy { $0 == 1_024 })
        }
    }

    /// An explicit length keeps cutting to exact sizes, whatever the default is: every piece is
    /// the length, and the last one is what is left over.
    @Test(arguments: TransferTestExecutor.allCases, [1, 777, 65_536, 200_000])
    func explicitLength_cutsEveryPieceButTheLastToExactlyThatLength(
        executor: TransferTestExecutor,
        length: Int
    ) async throws {
        // 300,000 bytes: 1-byte pieces are slow, so the body is small for that length.
        let bodyLength = length == 1 ? 3_000 : 300_000

        try await withTransferServer(.init(length: bodyLength)) { server in
            // When
            let sizes = try await pieceSizes(executor: executor, server: server, readingMode: length)

            // Then
            #expect(sizes.reduce(0, +) == bodyLength)
            #expect(sizes.dropLast().allSatisfy { $0 == length })
            #expect(sizes.last == (bodyLength % length == 0 ? length : bodyLength % length))
        }
    }

    /// The default no longer cuts to 1 KiB: on a 4 MiB body the pieces are the ones the client
    /// received, and the reader sees pieces larger than the old size. With the old default every
    /// piece is exactly 1,024 bytes and this fails.
    @Test(arguments: TransferTestExecutor.allCases)
    func defaultReadingMode_deliversPiecesLargerThanTheOldDefault(executor: TransferTestExecutor) async throws {
        try await withTransferServer(.init(length: 4 * 1_048_576)) { server in
            // When
            let sizes = try await pieceSizes(executor: executor, server: server, readingMode: nil)

            // Then
            #expect(sizes.reduce(0, +) == 4 * 1_048_576)
            #expect(try #require(sizes.max()) > 1_024)
            #expect(sizes.count < 4_096)
        }
    }

    // MARK: - A piece is not held for its size

    /// The server writes the first 100 bytes of a larger body and then holds. With the default the
    /// reader gets those 100 bytes while the rest is still held back, as it would from a stream
    /// that sends a line now and the next one later. With the old default (and with any
    /// `ReadingMode(length:)`) they sit in the buffer until 1 KiB has arrived, so the reader never
    /// sees them and this fails.
    @Test(arguments: TransferTestExecutor.allCases)
    func defaultReadingMode_deliversWhatArrivedWithoutWaitingForAFullPiece(
        executor: TransferTestExecutor
    ) async throws {
        try await withTransferServer(.init(length: 256 * 1_024)) { server in
            // Given: the server writes 100 bytes, then holds before the next write.
            server.downloadPieceSize = 100
            server.holdsDownloadAt = 100

            let received = LockedValueBox(0)

            let reading = _Concurrency.Task { () -> Int in
                let result = try await DownloadTask {
                    BaseURL(.http, host: "127.0.0.1:\(server.port)")
                    Path("/resource")
                    executor.session
                }
                .result()

                var total = 0

                for try await piece in result.payload {
                    total += piece.count
                    received.withLockedValue { $0 = total }
                }

                return total
            }

            // Whatever happens, the server is let go and the read ends.
            defer {
                server.holdsDownloadAt = nil
                reading.cancel()
            }

            // Then: the 100 bytes reach the reader while the server still holds the other
            // 262,044.
            try await eventually(timeout: 30) { received.withLockedValue { $0 } == 100 }

            // And the rest follows once the server lets go.
            server.holdsDownloadAt = nil

            let total = try await reading.value
            #expect(total == 256 * 1_024)
        }
    }
}
