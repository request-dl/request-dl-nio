//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// What `.urlSession` does with a gzip body that is not whole, which is the system's doing and not
/// this package's: CFNetwork decodes it before RequestDL reads a byte, and does not check the
/// trailer. `.nio` fails each of these.
///
/// These pin what the system does today, and document it in `Session.decompressionAlgorithms`. A
/// system that starts to fail them is the better outcome: change what is expected here, and the
/// paragraph of that documentation, when that happens.
struct URLSessionDamagedGzipTests {

    private typealias Server = CustomDecompressorIntegrationTests.RawHTTPServer

    private static let original = String(repeating: "damaged on purpose. ", count: 2_000)

    private func fetch(_ body: [UInt8]) async throws -> Data {
        let server = try Server()

        server.respondOnce(
            headers:
                "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n",
            body: body
        )

        return try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Session().requiredExecutor(.urlSession).decompressionAlgorithms([.gzip, .deflate])
        }
        .extractPayload()
        .result()
    }

    @Test
    func aBodyWithBytesAfterTheMember_isDeliveredAsASuccess() async throws {
        let body = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original) + Array(repeating: 7, count: 24)

        let data = try await fetch(body)

        #expect(String(decoding: data, as: UTF8.self) == Self.original)
    }

    @Test
    func aBodyWithAWrongChecksum_isDeliveredAsASuccess() async throws {
        var body = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        body[body.count - 8] ^= 0xFF

        let data = try await fetch(body)

        #expect(String(decoding: data, as: UTF8.self) == Self.original)
    }

    @Test
    func aBodyWithoutItsTrailer_isDeliveredAsASuccess() async throws {
        let body = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)

        let data = try await fetch(Array(body.dropLast(8)))

        #expect(String(decoding: data, as: UTF8.self) == Self.original)
    }

    /// Valid under RFC 1952 §2.2, and a different result from the other executors: only the
    /// first member comes back.
    @Test
    func aBodyOfTwoMembers_isDeliveredWithOnlyTheFirst() async throws {
        let first = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)
        let second = try CustomDecompressorIntegrationTests.gzipCompressed("second member")

        let data = try await fetch(first + second)

        #expect(String(decoding: data, as: UTF8.self) == Self.original)
    }
}

#endif
