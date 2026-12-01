//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(NIOCore)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.UUID
#endif

/// Two sessions that share a cache and a URL, and that do not decode the same encodings: a body is
/// stored as it reached the caller, so what one session stored is only the other's answer when both
/// would have got those bytes from the network.
///
/// Against a raw socket server that answers once per `respondOnce`, so a request the cache
/// answered is one the server never sees.
struct CacheBodyEncodingTests {

    private typealias Server = CustomDecompressorIntegrationTests.RawHTTPServer

    private static let original = String(repeating: "stored once. ", count: 100)

    /// What a fresh `max-age` response with this body and this `Vary` looks like on the wire.
    private func respond(
        with server: Server,
        compressed: [UInt8],
        vary: Bool
    ) {
        server.respondOnce(
            headers:
                "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nCache-Control: max-age=600\r\n\(vary ? "Vary: Accept-Encoding\r\n" : "")Content-Length: \(compressed.count)\r\nConnection: close\r\n\r\n",
            body: compressed
        )
    }

    private func fetch(
        from server: Server,
        suite: String,
        algorithms: [any Decompressor]
    ) async throws -> Data {
        try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/resource")
            Session()
                .requiredExecutor(.nio)
                .decompressionAlgorithms(algorithms)
                .cachePolicy(.all)
                .cacheStrategy(.returnCachedDataElseLoad)
                .cache(
                    memoryCapacity: 8 * 1_024 * 1_024,
                    diskCapacity: 64 * 1_024 * 1_024,
                    url: DataCache(suiteName: suite).directoryURL
                )
        }
        .extractPayload()
        .result()
    }

    /// Until the first response is in the cache: the write finishes after the body was read, and
    /// a request made before it would go to the network whatever the cache decides.
    private func waitUntilStored(at server: Server, suite: String) async throws {
        let cache = DataCache(url: DataCache(suiteName: suite).directoryURL)
        let key = "http://127.0.0.1:\(server.port)/resource"

        for _ in 0..<200 {
            if await cache.getCachedData(forKey: key, policy: .all) != nil {
                return
            }

            try await Task.sleep(for: .milliseconds(25))
        }

        Issue.record("The first response was never stored")
    }

    /// A session with decompression off stored the compressed bytes. A session that decodes would
    /// be given them, labelled gzip, where the network gives it the decoded body.
    @Test(arguments: [false, true])
    func aBodyStoredCompressed_isNotGivenToASessionThatDecodes(_ vary: Bool) async throws {
        // Given
        let suite = UUID().uuidString
        let server = try Server()
        let compressed = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)

        respond(with: server, compressed: compressed, vary: vary)
        respond(with: server, compressed: compressed, vary: vary)

        // When
        let stored = try await fetch(from: server, suite: suite, algorithms: [])
        try await waitUntilStored(at: server, suite: suite)
        let decoded = try await fetch(from: server, suite: suite, algorithms: [.gzip, .deflate])

        // Then
        #expect(stored == Data(compressed))
        #expect(String(decoding: decoded, as: UTF8.self) == Self.original)
    }

    /// The other way round: the decoded body is not what a session that decodes nothing would have
    /// got, and code that decodes it by hand would fail on it.
    @Test(arguments: [false, true])
    func aBodyStoredDecoded_isNotGivenToASessionThatDoesNotDecode(_ vary: Bool) async throws {
        // Given
        let suite = UUID().uuidString
        let server = try Server()
        let compressed = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)

        respond(with: server, compressed: compressed, vary: vary)
        respond(with: server, compressed: compressed, vary: vary)

        // When
        let stored = try await fetch(from: server, suite: suite, algorithms: [.gzip, .deflate])
        try await waitUntilStored(at: server, suite: suite)
        let raw = try await fetch(from: server, suite: suite, algorithms: [])

        // Then
        #expect(String(decoding: stored, as: UTF8.self) == Self.original)
        #expect(raw == Data(compressed))
    }

    /// Nothing changes for the same session: the second request is the cache's.
    @Test
    func aBodyStoredDecoded_isStillGivenToTheSameSession() async throws {
        // Given
        let suite = UUID().uuidString
        let server = try Server()
        let compressed = try CustomDecompressorIntegrationTests.gzipCompressed(Self.original)

        // Once: a second request that reached the server would find nobody to answer it.
        respond(with: server, compressed: compressed, vary: false)

        // When
        let first = try await fetch(from: server, suite: suite, algorithms: [.gzip, .deflate])
        try await waitUntilStored(at: server, suite: suite)
        let second = try await fetch(from: server, suite: suite, algorithms: [.gzip, .deflate])

        // Then
        #expect(String(decoding: first, as: UTF8.self) == Self.original)
        #expect(second == first)
    }
}

#endif
