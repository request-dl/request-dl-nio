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

/// A list of only `.gzip` and `.deflate`, which no executor needs RequestDL's own decoding for:
/// the system or `async-http-client` takes off the first encoding a response names. What that
/// leaves on the body, and what the caller is told about its size, is up to this package.
///
/// Against a raw socket server, like `CustomDecompressorIntegrationTests`, so what is on the wire
/// is exactly what the test says.
struct NativeOnlyDecompressionTests {

    private typealias Server = CustomDecompressorIntegrationTests.RawHTTPServer

    private static let original = String(repeating: "decoded once. ", count: 100)

    private func respond(with server: Server, encoding: String?, body: [UInt8]) {
        let encodingLine = encoding.map { "Content-Encoding: \($0)\r\n" } ?? ""

        server.respondOnce(
            headers: "HTTP/1.1 200 OK\r\n\(encodingLine)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n",
            body: body
        )
    }

    private func fetch(from server: Server, executor: TransferTestExecutor) async throws -> Data {
        try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            executor.pinnedSession.decompressionAlgorithms([.gzip, .deflate])
        }
        .extractPayload()
        .result()
    }

    // MARK: - What is left on the body

    @Test(arguments: TransferTestExecutor.allCases)
    private func aSingleGzip_isDecodedOnce(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try Server()
        respond(
            with: server,
            encoding: "gzip",
            body: try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        )

        // When
        let data = try await fetch(from: server, executor: executor)

        // Then
        #expect(String(decoding: data, as: UTF8.self) == Self.original)
    }

    /// One layer comes off. Returning the other as a `200` would hand the caller bytes that start
    /// with the gzip magic number, and nothing that tells them from a finished decode.
    @Test(arguments: TransferTestExecutor.allCases, ["gzip, gzip", "gzip,gzip"])
    private func aBodyCompressedTwice_failsAsUnsupported(
        _ executor: TransferTestExecutor,
        _ header: String
    ) async throws {
        // Given
        let server = try Server()
        let once = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        respond(with: server, encoding: header, body: try Self.gzipOfBytes(once))

        // Then
        await #expect(throws: UnsupportedContentEncodingError.self) {
            _ = try await fetch(from: server, executor: executor)
        }
    }

    /// Neither transport decodes behind an `identity`: the body is still compressed.
    @Test(arguments: TransferTestExecutor.allCases)
    private func aGzipBehindIdentity_failsAsUnsupported(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try Server()
        respond(
            with: server,
            encoding: "identity, gzip",
            body: try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        )

        // Then
        await #expect(throws: UnsupportedContentEncodingError.self) {
            _ = try await fetch(from: server, executor: executor)
        }
    }

    /// A response nobody decoded and whose header says so is the caller's to read: it asked for
    /// nothing else, and the label is true.
    @Test(arguments: TransferTestExecutor.allCases)
    private func anEncodingNoExecutorDecodes_isPassedThroughAsItIs(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try Server()
        respond(with: server, encoding: "x-unknown", body: Array("not really encoded".utf8))

        // When
        let data = try await fetch(from: server, executor: executor)

        // Then
        #expect(String(decoding: data, as: UTF8.self) == "not really encoded")
    }

    // MARK: - What the caller is told about the size

    /// `Content-Length` counts the encoded bytes. A reader that divides the bytes it has got by it
    /// would show 25600 %.
    @Test(arguments: TransferTestExecutor.allCases)
    private func theTotalSizeOfADecodedBody_isNotTheEncodedLength(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try Server()
        respond(
            with: server,
            encoding: "gzip",
            body: try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        )

        // When
        let result = try await DownloadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            executor.pinnedSession.decompressionAlgorithms([.gzip, .deflate])
        }
        .result()

        var received = 0
        for try await slice in result.payload {
            received += slice.count
        }

        // Then
        #expect(received == Self.original.utf8.count)
        #expect(result.payload.totalSize == 0)
    }

    @Test(arguments: TransferTestExecutor.allCases)
    private func theTotalSizeOfAPlainBody_isItsLength(_ executor: TransferTestExecutor) async throws {
        // Given
        let server = try Server()
        respond(with: server, encoding: nil, body: Array(Self.original.utf8))

        // When
        let result = try await DownloadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            executor.pinnedSession.decompressionAlgorithms([.gzip, .deflate])
        }
        .result()

        for try await _ in result.payload {}

        // Then
        #expect(result.payload.totalSize == Self.original.utf8.count)
    }

    /// The compressed form of bytes that are already compressed, which a `String` round trip would
    /// not keep.
    private static func gzipOfBytes(_ bytes: [UInt8]) throws -> [UInt8] {
        let compressor: any Compressor = GzipAlgorithm()
        var stream = try compressor()
        var output = try stream(compressing: bytes)
        output += try stream.finish()
        return output
    }
}
