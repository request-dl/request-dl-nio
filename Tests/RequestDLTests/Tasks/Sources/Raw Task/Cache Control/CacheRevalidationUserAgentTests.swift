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

/// The `HEAD` that `reloadAndValidateCachedData` sends goes to the client without passing through
/// the step that gives a request its `User-Agent`, so it has to be given the same one: a server that
/// refuses a request with none (the GitHub API answers `403`) would turn every revalidation into a
/// full download.
struct CacheRevalidationUserAgentTests {

    // MARK: - Private methods

    /// Stores a response with an `ETag` for `/item`, asks for it with `reloadAndValidateCachedData`,
    /// and gives the `HEAD` the server received.
    private func revalidationHead(
        executor: TransferTestExecutor,
        userAgent: UserAgentHeader?
    ) async throws -> ScriptedServer.Received {
        let server = try await ScriptedServer { _ in
            .init(status: 304, headers: [("ETag", "\"v1\"")], body: "")
        }

        let cache = DataCache(suiteName: UUID().uuidString)
        await cache.removeAll()
        cache.memoryCapacity = 8 * 1_024 * 1_024
        cache.diskCapacity = 8 * 1_024 * 1_024

        let body = "stored"

        await cache.setCachedData(
            CachedData(
                cachedResponse: CachedResponse(
                    response: .init(
                        url: "",
                        status: .init(code: 200, reason: "OK"),
                        version: .init(minor: 1, major: 1),
                        headers: [
                            .init(name: "ETag", value: "\"v1\""),
                            .init(name: "Cache-Control", value: "max-age=600"),
                            .init(name: "Content-Length", value: String(body.utf8.count)),
                        ],
                        isKeepAlive: true
                    ),
                    policy: .all,
                    date: Date()
                ),
                buffer: await Internals.DataBuffer(Data(body.utf8))
            ),
            forKey: server.origin + "/item"
        )

        let result = try await completing(within: 30) {
            try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/item")

                if let userAgent {
                    userAgent
                }

                executor.pinnedSession
                    .cachePolicy(.all)
                    .cacheStrategy(.reloadAndValidateCachedData)
                    .cache(memoryCapacity: 0, diskCapacity: 0, url: cache.directoryURL)
            }
            .result()
        }

        await cache.waitUntilIdle()

        let requests = server.requests
        await server.shutdown()

        // The stored response was confirmed by the `HEAD` and given: nothing else went out.
        #expect(String(decoding: result.payload, as: UTF8.self) == body)
        #expect(requests.map(\.method) == ["HEAD"])

        return try #require(requests.first)
    }

    // MARK: - Tests

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func revalidationHead_whenTheRequestHasNoUserAgent_nioSendsTheDefault(executor: TransferTestExecutor) async throws {
        let head = try await revalidationHead(executor: executor, userAgent: nil)

        #expect(head.header("User-Agent") == ProcessInfo.processInfo.userAgent)
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func revalidationHead_whenTheCallerSetsAUserAgent_nioKeepsIt(executor: TransferTestExecutor) async throws {
        let head = try await revalidationHead(executor: executor, userAgent: UserAgentHeader("MyApp/3.2"))

        #expect(head.header("User-Agent") == "MyApp/3.2")
    }

    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func revalidationHead_whenTheCallerAsksForTheDefault_nioSendsItOnce(executor: TransferTestExecutor) async throws {
        let head = try await revalidationHead(executor: executor, userAgent: UserAgentHeader())

        #expect(head.header("User-Agent") == ProcessInfo.processInfo.userAgent)
        #expect(head.headers.filter { $0.name.lowercased() == "user-agent" }.count == 1)
    }

    #if canImport(Darwin)
    /// `.urlSession` sends the system's own report with the request, so it does with the `HEAD`:
    /// not RequestDL's default, which `UserAgentHeader()` would otherwise have put there.
    @Test
    func revalidationHead_whenTheCallerAsksForTheDefault_urlSessionSendsTheSystemsOwn() async throws {
        let head = try await revalidationHead(executor: .urlSession, userAgent: UserAgentHeader())

        #expect(head.header("User-Agent") != ProcessInfo.processInfo.userAgent)
        #expect(head.header("User-Agent")?.contains("CFNetwork") == true)
    }

    @Test
    func revalidationHead_whenTheCallerSetsAUserAgent_urlSessionKeepsIt() async throws {
        let head = try await revalidationHead(executor: .urlSession, userAgent: UserAgentHeader("MyApp/3.2"))

        #expect(head.header("User-Agent") == "MyApp/3.2")
    }
    #endif
}

#endif
