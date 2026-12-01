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

/// `.resumingDownloads(_:)` over HTTP/2 on the executors built on AsyncHTTPClient, where losing
/// the body is not always a closed connection.
///
/// A stream reset mid-body (`RST_STREAM`) is what a reverse proxy sends when its upstream dies,
/// and over HTTP/1.1 the same loss is a closed connection, which continues. A closed connection
/// with `delay: 0` sends the continuation at once, and AsyncHTTPClient may hand it the connection
/// that just closed, which fails it with `HTTPClientError.cancelled` though nobody cancelled it.
@Suite(.serialized, .nonFatalWatchdog)
struct ResumingDownloadsHTTP2Tests {

    static let executors = TransferTestExecutor.allCases.filter(\.isNIO)

    /// More than one run for the closed connection: the continuation reaches the connection that
    /// closed only when it is sent before the pool has seen the close.
    private static let runs = 5

    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenTheServerResetsTheStreamMidBody_theDownloadContinues(executor: TransferTestExecutor) async throws {
        try await withServer(cut: .resetStream) { server in
            // When
            let data = try await Self.download(from: server, executor: executor)

            // Then
            #expect(Array(data) == HTTP2CuttingServer.body)
            #expect(server.ranges.count == 2)
            #expect(server.ranges.last == "bytes=10-")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: executors)
    func whenTheConnectionClosesMidBody_theDownloadContinuesWithNoDelay(executor: TransferTestExecutor) async throws {
        for _ in 0..<Self.runs {
            try await withServer(cut: .closeConnection) { server in
                // When
                let data = try await Self.download(from: server, executor: executor)

                // Then
                #expect(Array(data) == HTTP2CuttingServer.body)
                #expect(server.ranges.last == "bytes=10-")
            }
        }
    }

    // MARK: - Private methods

    private static func download(from server: HTTP2CuttingServer, executor: TransferTestExecutor) async throws -> Data {
        let certificate = Certificates().server()
        let trustedCertificate = certificate.certificateURL.absolutePath(percentEncoded: false)

        return try await DataTask {
            BaseURL(.https, host: "localhost:\(server.port)")
            Path("/resource")
            executor.pinnedSession

            SecureConnection {
                TrustRoots(trustedCertificate)
            }
        }
        .extractPayload()
        .resumingDownloads(.enabled(delay: 0))
        .result()
    }

    private func withServer(
        cut: HTTP2CuttingServer.Cut,
        _ body: (HTTP2CuttingServer) async throws -> Void
    ) async throws {
        let server = try await HTTP2CuttingServer(cut: cut)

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
