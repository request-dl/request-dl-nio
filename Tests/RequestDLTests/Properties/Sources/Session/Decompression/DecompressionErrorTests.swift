//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A body that cannot be decoded, or that expands past the limit, fails with one error whichever
/// executor read it. Against a raw socket server, so what is on the wire is exactly what each test
/// says.
struct DecompressionErrorTests {

    private typealias Server = CustomDecompressorIntegrationTests.RawHTTPServer

    private static let megabyte = 1_048_576

    /// The gzip form of `megabytes` MiB of zeros: a few kilobytes on the wire.
    private static func zeros(megabytes: Int) throws -> [UInt8] {
        let compressor: any Compressor = GzipAlgorithm()
        var stream = try compressor()
        var output: [UInt8] = []
        let slice = [UInt8](repeating: 0, count: megabyte)

        for _ in 0..<megabytes {
            output += try stream(compressing: slice)
        }

        output += try stream.finish()
        return output
    }

    private func serve(encoding: String?, body: [UInt8]) throws -> Server {
        let server = try Server()
        let encodingLine = encoding.map { "Content-Encoding: \($0)\r\n" } ?? ""

        server.respondOnce(
            headers: "HTTP/1.1 200 OK\r\n\(encodingLine)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n",
            body: body
        )

        return server
    }

    /// What reading the body of `server` fails with, or `nil` when it was read whole.
    private func failure(
        of server: Server,
        executor: TransferTestExecutor,
        limit: Session.DecompressionLimit
    ) async -> (any Error)? {
        do {
            _ = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                executor.pinnedSession.decompressionAlgorithms([.gzip, .deflate], limit: limit)
            }
            .extractPayload()
            .result()

            return nil
        } catch {
            return error
        }
    }

    // MARK: - Limit

    @Test(arguments: TransferTestExecutor.allCases)
    private func aBodyPastASizeLimit_failsWithTheLimitReason(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try serve(encoding: "gzip", body: try Self.zeros(megabytes: 8))

        // When
        let error = await failure(of: server, executor: executor, limit: .size(Self.megabyte))

        // Then
        #expect(error as? DecompressionError == DecompressionError(.limit))
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    private func aBodyPastARatioLimit_failsWithTheLimitReason(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try serve(encoding: "gzip", body: try Self.zeros(megabytes: 8))

        // When
        let error = await failure(of: server, executor: executor, limit: .ratio(10))

        // Then
        #expect(error as? DecompressionError == DecompressionError(.limit))
    }

    @Test(arguments: TransferTestExecutor.allCases)
    private func aBodyWithinASizeLimit_isDelivered(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try serve(encoding: "gzip", body: try Self.zeros(megabytes: 1))

        // When
        let error = await failure(of: server, executor: executor, limit: .size(2 * Self.megabyte))

        // Then
        #expect(error == nil)
    }

    /// `countOfBytesReceived` counts a plain body as well, and `.size` is about what a body
    /// expands to.
    @Test(arguments: TransferTestExecutor.allCases)
    private func aPlainBodyPastASizeLimit_isDelivered(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try serve(encoding: nil, body: [UInt8](repeating: 7, count: 256 * 1_024))

        // When
        let error = await failure(of: server, executor: executor, limit: .size(64 * 1_024))

        // Then
        #expect(error == nil)
    }

    #if canImport(Darwin)
    /// A `.ratio` cannot be told on `.urlSession`, which does not say how much came over the wire.
    @Test
    private func aRatioLimit_isNotEnforcedUnderURLSession() async throws {
        // Given
        let server = try serve(encoding: "gzip", body: try Self.zeros(megabytes: 8))

        // When
        let error = await failure(of: server, executor: .urlSession, limit: .ratio(10))

        // Then
        #expect(error == nil)
    }

    /// What the limit bounds on `.urlSession` is what is delivered: the body is cut at the limit,
    /// not read to the end and refused.
    @Test
    private func aBodyPastASizeLimit_isCutOffUnderURLSession() async throws {
        // Given
        let limit = Self.megabyte
        let server = try serve(encoding: "gzip", body: try Self.zeros(megabytes: 64))

        // When
        let result = try await DownloadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            TransferTestExecutor.urlSession.pinnedSession.decompressionAlgorithms([.gzip], limit: .size(limit))
        }
        .result()

        var received = 0
        var failure: (any Error)?

        do {
            for try await slice in result.payload {
                received += slice.count
            }
        } catch {
            failure = error
        }

        // Then: the limit and no more, not the 64 MiB the body decodes to.
        #expect(failure as? DecompressionError == DecompressionError(.limit))
        #expect(received == limit)
    }
    #endif

    // MARK: - Damaged data

    @Test(arguments: TransferTestExecutor.allCases)
    private func aBodyThatIsNotGzip_failsAsMalformed(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try serve(encoding: "gzip", body: [UInt8](repeating: 0x41, count: 4_096))

        // When
        let error = await failure(of: server, executor: executor, limit: .none)

        // Then
        #expect(error as? DecompressionError == DecompressionError(.malformed), "\(String(describing: error))")
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    private func aBodyCutShort_failsAsTruncated(_ executor: TransferTestExecutor) async throws {
        // Given
        let body = try Self.zeros(megabytes: 1)
        let server = try serve(encoding: "gzip", body: Array(body.dropLast(12)))

        // When
        let error = await failure(of: server, executor: executor, limit: .none)

        // Then
        #expect(error as? DecompressionError == DecompressionError(.truncated))
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    private func aBodyWithBytesAfterIt_failsAsTrailingData(_ executor: TransferTestExecutor) async throws {
        // Given
        let body = try Self.zeros(megabytes: 1) + [UInt8](repeating: 7, count: 24)
        let server = try serve(encoding: "gzip", body: body)

        // When
        let error = await failure(of: server, executor: executor, limit: .none)

        // Then
        #expect(error as? DecompressionError == DecompressionError(.trailingData))
    }

    // MARK: - Description

    @Test(arguments: [
        DecompressionError.Reason.limit, .malformed, .truncated, .trailingData,
    ])
    private func everyReasonHasADescription(_ reason: DecompressionError.Reason) {
        let error = DecompressionError(reason)

        #expect(error.reason == reason)
        #expect(!error.description.isEmpty)
    }
}
