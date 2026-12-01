//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(NIOCore)

/// A write that succeeded makes the stored response of its URL out of date (RFC 9111 §4.4): the
/// next read of that URL goes to the origin. An error says nothing about the resource, so it
/// leaves the entry where it is.
struct CacheUnsafeMethodTests {

    // MARK: - Private methods

    private func makeCache() async -> DataCache {
        let cache = DataCache(suiteName: UUID().uuidString)
        await cache.removeAll()
        cache.memoryCapacity = 8 * 1_024 * 1_024
        cache.diskCapacity = 8 * 1_024 * 1_024
        return cache
    }

    private func get(
        _ path: String,
        from server: ScriptedServer,
        cache: DataCache,
        executor: TransferTestExecutor
    ) async throws -> String {
        let data = try await completing(within: 30) {
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path(path)
                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(.returnCachedDataElseLoad)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .extractPayload()
            .result()
        }

        await cache.waitUntilIdle()
        return String(decoding: data, as: UTF8.self)
    }

    private func write(
        _ method: HTTPMethod,
        _ path: String,
        from server: ScriptedServer,
        cache: DataCache,
        executor: TransferTestExecutor,
        withCache: Bool = true
    ) async throws {
        _ = try await completing(within: 30) {
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path(path)
                RequestMethod(method)

                if withCache {
                    executor.pinnedSession
                        .cachePolicy(.all)
                        .cacheStrategy(.returnCachedDataElseLoad)
                        .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
                } else {
                    executor.pinnedSession
                }
            }
            .extractPayload()
            .result()
        }

        await cache.waitUntilIdle()
    }

    /// `GET` answers with a fresh entry; any other method answers with `status`.
    private func server(writeStatus: Int) async throws -> ScriptedServer {
        try await ScriptedServer { received in
            if received.method == "GET" {
                return .init(status: 200, headers: [("Cache-Control", "max-age=600")], body: "stored")
            }

            return .init(status: writeStatus, headers: [], body: "")
        }
    }

    // MARK: - Tests

    @Test(arguments: TransferTestExecutor.allCases, [HTTPMethod.post, .put, .patch, .delete])
    func aWriteThatSucceeded_removesTheStoredResponseOfItsURL(
        executor: TransferTestExecutor,
        method: HTTPMethod
    ) async throws {
        // Given
        let server = try await server(writeStatus: 200)
        let cache = await makeCache()

        _ = try await get("/item", from: server, cache: cache, executor: executor)
        _ = try await get("/item", from: server, cache: cache, executor: executor)

        // When
        try await write(method, "/item", from: server, cache: cache, executor: executor)
        _ = try await get("/item", from: server, cache: cache, executor: executor)

        let wire = server.requests.map { "\($0.method) \($0.uri)" }
        await server.shutdown()

        // Then: the second read was the cache's, the one after the write was not.
        #expect(wire == ["GET /item", "\(method.rawValue) /item", "GET /item"])
    }

    @Test(arguments: TransferTestExecutor.allCases, [204, 301])
    func aWriteWithAnotherSuccessfulStatus_removesItToo(executor: TransferTestExecutor, status: Int) async throws {
        // Given: a 301 with no `Location` is not followed, and is a non-error response.
        let server = try await server(writeStatus: status)
        let cache = await makeCache()

        _ = try await get("/item", from: server, cache: cache, executor: executor)

        // When
        try await write(.delete, "/item", from: server, cache: cache, executor: executor)
        _ = try await get("/item", from: server, cache: cache, executor: executor)

        let gets = server.requests.filter { $0.method == "GET" }.count
        await server.shutdown()

        // Then
        #expect(gets == 2)
    }

    @Test(arguments: TransferTestExecutor.allCases, [400, 404, 500])
    func aWriteThatFailed_leavesTheStoredResponse(executor: TransferTestExecutor, status: Int) async throws {
        // Given
        let server = try await server(writeStatus: status)
        let cache = await makeCache()

        _ = try await get("/item", from: server, cache: cache, executor: executor)

        // When
        try? await write(.post, "/item", from: server, cache: cache, executor: executor)
        let again = try await get("/item", from: server, cache: cache, executor: executor)

        let gets = server.requests.filter { $0.method == "GET" }.count
        await server.shutdown()

        // Then
        #expect(again == "stored")
        #expect(gets == 1)
    }

    /// Only the URL the write was made to: another path keeps its entry.
    @Test(arguments: TransferTestExecutor.allCases)
    func aWrite_leavesTheStoredResponseOfAnotherURL(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await server(writeStatus: 200)
        let cache = await makeCache()

        _ = try await get("/other", from: server, cache: cache, executor: executor)

        // When
        try await write(.post, "/item", from: server, cache: cache, executor: executor)
        _ = try await get("/other", from: server, cache: cache, executor: executor)

        let gets = server.requests.filter { $0.method == "GET" }.count
        await server.shutdown()

        // Then
        #expect(gets == 1)
    }

    /// A write sent with no cache configured does not touch the cache: there is nothing it was
    /// told to look after, and the documentation says so.
    @Test(arguments: TransferTestExecutor.allCases)
    func aWriteWithNoCacheConfigured_leavesTheStoredResponse(executor: TransferTestExecutor) async throws {
        // Given
        let server = try await server(writeStatus: 200)
        let cache = await makeCache()

        _ = try await get("/item", from: server, cache: cache, executor: executor)

        // When
        try await write(.post, "/item", from: server, cache: cache, executor: executor, withCache: false)
        _ = try await get("/item", from: server, cache: cache, executor: executor)

        let gets = server.requests.filter { $0.method == "GET" }.count
        await server.shutdown()

        // Then
        #expect(gets == 1)
    }
}

#endif
