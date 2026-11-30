//
// See LICENSE for this package's licensing information.
//

import Logging
@_spi(Testing) import RequestDLInternals
import SwiftAsyncStream
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.Date
import struct Foundation.URL
import struct Foundation.UUID
#endif

/// What `Internals.CacheControl` does with an entry that is stale, or that is being revalidated:
/// whether the freshness a response declares is read the way RFC 9111 says, and what the
/// conditional request confirms, and for whom.
///
/// These go through `Internals.CacheControl` with a client that answers the conditional request
/// itself, so each one decides the entry from what it was given and nothing else: no server, no
/// sleeping past a `max-age`, and a revalidation that can be held half way.
struct CacheRevalidationTests {

    /// Opened once, and stays open: a wait that comes after it does not block.
    private actor Gate {

        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else {
                return
            }

            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            for waiter in waiters {
                waiter.resume()
            }

            waiters = []
        }
    }

    /// Holds everyone who arrives until `count` of them have: the revalidations below are all
    /// in flight before any of them gets its answer, whatever the scheduler does.
    private actor Barrier {

        private let count: Int
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(count: Int) {
            self.count = count
        }

        func arrive() async {
            if waiters.count + 1 == count {
                for waiter in waiters {
                    waiter.resume()
                }

                waiters = []
                return
            }

            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// Answers the conditional request with `head`, after `onRequest` has run (and, with it, after
    /// whatever the test does at that point), and counts them.
    private final class Client: RequestExecutingClient, @unchecked Sendable {

        let head: Internals.ResponseHead?
        let onRequest: (@Sendable () async -> Void)?

        var requests: Int {
            lock.withLock { _requests }
        }

        /// The `If-None-Match` of each conditional request, in the order they were sent.
        var ifNoneMatch: [String?] {
            lock.withLock { _ifNoneMatch }
        }

        private let lock = SwiftAsyncStream.Lock()
        private var _requests = 0
        private var _ifNoneMatch: [String?] = []

        init(head: Internals.ResponseHead?, onRequest: (@Sendable () async -> Void)? = nil) {
            self.head = head
            self.onRequest = onRequest
        }

        func execute(
            configuration: RequestConfiguration,
            decompression: Internals.Decompression,
            cache: (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)?,
            logger: Internals.TaskLogger?,
            transferControl: Internals.TransferControl?
        ) async throws -> SessionTask {
            fatalError("These only look at what is decided before a request goes out")
        }

        func revalidationHead(
            configuration: RequestConfiguration,
            logger: Internals.TaskLogger?,
            metrics: Internals.RequestMetricsCollector?
        ) async throws -> Internals.ResponseHead {
            lock.withLock {
                _requests += 1
                _ifNoneMatch.append(configuration.headers["If-None-Match"]?.first)
            }

            await onRequest?()

            // What each executor records for the conditional request it sends.
            let now = Date()

            metrics?.append(
                Internals.TransactionMetrics(
                    source: .revalidation,
                    url: nil,
                    fetchStart: now,
                    responseStart: now,
                    responseEnd: now
                )
            )

            guard let head else {
                throw Internals.TaskCancelledError()
            }

            return head
        }
    }

    // MARK: - Fixtures

    private func makeCache() -> DataCache {
        DataCache(
            memoryCapacity: 8 * 1_024 * 1_024,
            diskCapacity: 8 * 1_024 * 1_024,
            suiteName: UUID().uuidString
        )
    }

    private func makeConfiguration(
        strategy: CacheStrategy,
        policy: DataCache.Policy.Set = .all,
        headers: [(String, String)] = []
    ) -> RequestConfiguration {
        var configuration = RequestConfiguration()
        configuration.baseURL = "https://example.com/" + UUID().uuidString
        configuration.cachePolicy = policy
        configuration.cacheStrategy = strategy

        for (name, value) in headers {
            configuration.headers.add(name: name, value: value)
        }

        return configuration
    }

    private func response(
        _ headers: [(String, String)],
        status: UInt = 200,
        varyRequestHeaders: [String: String]? = nil,
        policy: DataCache.Policy.Set = .all,
        age seconds: Double = 0,
        entryID: UUID? = nil
    ) -> CachedResponse {
        CachedResponse(
            response: .init(
                url: "",
                status: .init(code: status, reason: ""),
                version: .init(minor: 1, major: 1),
                headers: headers.map { .init(name: $0.0, value: $0.1) },
                isKeepAlive: true
            ),
            policy: policy,
            varyRequestHeaders: varyRequestHeaders,
            date: Date().addingTimeInterval(-seconds),
            entryID: entryID
        )
    }

    private func store(
        _ cachedResponse: CachedResponse,
        body: String = "body",
        key: String,
        in dataCache: DataCache
    ) async {
        await dataCache.setCachedData(
            CachedData(cachedResponse: cachedResponse, buffer: await Internals.DataBuffer(Data(body.utf8))),
            forKey: key
        )
    }

    private func head(status: UInt, _ headers: [(String, String)]) -> Internals.ResponseHead {
        .init(
            url: "",
            status: .init(code: status, reason: ""),
            version: .init(minor: 1, major: 1),
            headers: headers.map { .init(name: $0.0, value: $0.1) },
            isKeepAlive: true
        )
    }

    private func decide(
        _ configuration: RequestConfiguration,
        in dataCache: DataCache,
        client: Client = Client(head: nil)
    ) async -> Internals.CacheControl.Output {
        await Internals.CacheControl(
            requestConfiguration: configuration,
            dataCache: dataCache,
            logger: nil
        )(client)
    }

    private func isServed(_ output: Internals.CacheControl.Output) -> Bool {
        if case .task = output {
            return true
        }

        return false
    }

    private func sources(_ output: Internals.CacheControl.Output) -> [Internals.TransactionMetrics.Source]? {
        guard case .task(let task) = output else {
            return nil
        }

        return task.metrics?.transactions().map(\.source)
    }

    private func httpDate(_ offset: Double) -> String {
        Date().addingTimeInterval(offset).toHTTPDateString()
    }

    // MARK: - A 304 renews the entry, whether or not it repeats the headers

    /// The conditional request was redirected, and the jar sent the hop cookies the request did not
    /// carry: that 304 is about another set of credentials than the entry was stored for.
    @Test
    func revalidation_whenARedirectHopWasSentCookies_doesNotRenewTheEntry() async throws {
        // Given
        let dataCache = makeCache()
        var configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)
        let headers = [("ETag", "\"v1\""), ("Cache-Control", "public, max-age=3600")]

        await store(response(headers, age: 7_200), key: configuration.url, in: dataCache)

        let storage = Internals.CookieStorage()
        let target = try #require(URL(string: configuration.url))
        storage.store(setCookieValues: ["session=1"], for: target)

        let context = Internals.CookieContext(storage: storage, managesHeader: true, initialCookieHeader: nil)
        configuration.cookies = context

        // The server redirects the conditional request, and the jar fills the hop in.
        let client = Client(head: head(status: 304, [("Cache-Control", "public, max-age=3600")])) {
            _ = context.cookieHeaderForHop(to: target)
        }

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then: the entry was not served on the strength of that 304.
        #expect(sources(output) != [.revalidation, .cache])
    }

    @Test
    func revalidation_whenA304RepeatsTheSameCacheControl_servesTheEntryInsteadOfGoingToTheNetwork() async throws {
        // Given: a stale entry (stored two hours ago with a `max-age` of one hour), and a server
        // that answers the conditional request with a 304 that says the same thing again.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)
        let headers = [("ETag", "\"v1\""), ("Cache-Control", "public, max-age=3600")]

        await store(response(headers, age: 7_200), key: configuration.url, in: dataCache)

        let client = Client(head: head(status: 304, [("Cache-Control", "public, max-age=3600")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then: it is the cached entry, after the revalidation and nothing else (RFC 9111 §4.3.4).
        #expect(sources(output) == [.revalidation, .cache])
        #expect(client.requests == 1)
    }

    @Test
    func revalidation_whenA304RepeatsTheSameCacheControl_theEntryIsFreshAfterwards() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)
        let headers = [("ETag", "\"v1\""), ("Cache-Control", "public, max-age=3600")]

        await store(response(headers, age: 7_200), key: configuration.url, in: dataCache)

        let client = Client(head: head(status: 304, [("Cache-Control", "public, max-age=3600")]))
        _ = await decide(configuration, in: dataCache, client: client)

        // When: the next request takes what is stored without asking the origin again.
        var again = configuration
        again.cacheStrategy = .returnCachedDataElseLoad
        let reused = await decide(again, in: dataCache, client: client)

        #expect(sources(reused) == [.cache])
        #expect(client.requests == 1)
    }

    /// What the stored `Cache-Control` says, as one string.
    private func storedCacheControl(_ configuration: RequestConfiguration, in dataCache: DataCache) async -> String {
        let stored = await dataCache.getCachedData(forKey: configuration.url, policy: .all)

        return stored?.cachedResponse.response.headers
            .filter { $0.name.lowercased() == "cache-control" }
            .map(\.value)
            .joined(separator: ", ") ?? ""
    }

    /// RFC 9111 §4.3.4: the `Cache-Control` of a `304` replaces the stored one. A requirement to
    /// revalidate that the server stopped sending is not kept.
    @Test(arguments: ["no-cache", "must-revalidate", "proxy-revalidate"])
    func revalidation_whenA304DropsARevalidationDirective_theEntryNoLongerHasIt(directive: String) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "\(directive), max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        // When
        _ = await decide(
            configuration,
            in: dataCache,
            client: Client(head: head(status: 304, [("Cache-Control", "max-age=3600")]))
        )

        // Then
        let stored = await storedCacheControl(configuration, in: dataCache)
        #expect(!stored.contains(directive), "\(stored)")
        #expect(stored.contains("max-age=3600"), "\(stored)")
    }

    /// The probe of the review: a `304` says `no-cache`, a later one `max-age=3600`: the entry is
    /// then fresh for an hour, and `.returnCachedDataElseLoad` serves it without the network.
    @Test
    func revalidation_whenALater304NoLongerSaysNoCache_theEntryIsFreshAgain() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        let noCache = Client(head: head(status: 304, [("Cache-Control", "no-cache")]))
        _ = await decide(configuration, in: dataCache, client: noCache)
        #expect(await storedCacheControl(configuration, in: dataCache).contains("no-cache"))

        // When
        let freshAgain = Client(head: head(status: 304, [("Cache-Control", "max-age=3600")]))
        _ = await decide(configuration, in: dataCache, client: freshAgain)

        // Then
        #expect(await storedCacheControl(configuration, in: dataCache) == "max-age=3600")

        var again = configuration
        again.cacheStrategy = .returnCachedDataElseLoad
        let reused = await decide(again, in: dataCache, client: freshAgain)

        #expect(sources(reused) == [.cache])
        #expect(freshAgain.requests == 1)
    }

    /// A `304` that repeats the requirement keeps it.
    @Test
    func revalidation_whenA304RepeatsAMustRevalidate_theEntryKeepsIt() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "must-revalidate, max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        // When
        _ = await decide(
            configuration,
            in: dataCache,
            client: Client(head: head(status: 304, [("Cache-Control", "must-revalidate, max-age=7200")]))
        )

        // Then
        let stored = await storedCacheControl(configuration, in: dataCache)
        #expect(stored.contains("must-revalidate"), "\(stored)")
        #expect(stored.contains("max-age=7200"), "\(stored)")
        #expect(!stored.contains("max-age=3600"), "\(stored)")
    }

    /// The `Cache-Control` of a `304` is the field of the stored response from then on, as a whole
    /// (RFC 9111 §4.3.4): what it does not repeat is not kept.
    @Test
    func revalidation_whenA304CarriesOnlyPublic_itReplacesTheCacheControlAsAWhole() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "no-cache, max-age=3600, immutable")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        // When
        _ = await decide(
            configuration,
            in: dataCache,
            client: Client(head: head(status: 304, [("Cache-Control", "public")]))
        )

        // Then
        #expect(await storedCacheControl(configuration, in: dataCache) == "public")
    }

    /// A `max-age` that stays outranks the `Expires` of the `304` (RFC 9111 §5.3), so the server
    /// could shorten a lifetime only by repeating it: the review's probe, a day cut to a minute.
    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func revalidation_whenA304ShortensTheLifetimeWithExpires_theStoredMaxAgeDoesNotOutrankIt(
        _ policy: DataCache.Policy.Set
    ) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData, policy: policy)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=86400")], policy: policy, age: 100),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(
            head: head(status: 304, [("Cache-Control", "public"), ("Expires", httpDate(-1))])
        )

        // When
        _ = await decide(configuration, in: dataCache, client: client)

        // Then: nothing of the day is left, so the entry is stale by the `Expires` it was given.
        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: policy))
        #expect(stored.response.headers["Cache-Control"] == ["public"])
        #expect(stored.response.headers["Expires"]?.count == 1)

        // And it is stale, not fresh for the day that was left: it is not served without the network.
        var again = configuration
        again.cacheStrategy = .returnCachedDataElseLoad
        let reused = await decide(again, in: dataCache, client: client)

        #expect(isServed(reused) == false)
    }

    /// RFC 9111 §3.2: the validators and the date of the `304` are the ones the entry has from
    /// then on, and the next conditional request carries them.
    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func revalidation_whenA304CarriesNewValidators_theEntryTakesThemAndTheNextRequestSendsThem(
        _ policy: DataCache.Policy.Set
    ) async throws {
        // Given: an entry of a write that has an identity of its own, as the ones that are stored.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData, policy: policy)
        let id = UUID()

        await store(
            response(
                [
                    ("ETag", "\"v1\""), ("Last-Modified", "Mon, 01 Jan 2024 00:00:00 GMT"),
                    ("Date", "Mon, 01 Jan 2024 00:00:00 GMT"), ("Cache-Control", "max-age=5"),
                    ("Content-Type", "text/plain"), ("Content-Length", "4"),
                ],
                policy: policy,
                age: 10,
                entryID: id
            ),
            key: configuration.url,
            in: dataCache
        )

        let retagged = Client(
            head: head(
                status: 304,
                [
                    ("ETag", "W/\"v1\""), ("Last-Modified", "Tue, 02 Jan 2024 00:00:00 GMT"),
                    ("Date", "Tue, 02 Jan 2024 00:00:00 GMT"), ("Cache-Control", "max-age=7200"),
                    // About the body, which a `304` does not carry: not taken.
                    ("Content-Type", "application/json"), ("Content-Length", "0"),
                ]
            )
        )

        // When
        let first = await decide(configuration, in: dataCache, client: retagged)
        let second = await decide(configuration, in: dataCache, client: retagged)

        // Then
        #expect(sources(first) == [.revalidation, .cache])
        #expect(sources(second) == [.revalidation, .cache])
        #expect(retagged.ifNoneMatch == ["\"v1\"", "W/\"v1\""])

        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: policy))
        #expect(stored.response.headers["ETag"] == ["W/\"v1\""])
        #expect(stored.response.headers["Last-Modified"] == ["Tue, 02 Jan 2024 00:00:00 GMT"])
        #expect(stored.response.headers["Date"] == ["Tue, 02 Jan 2024 00:00:00 GMT"])
        #expect(stored.response.headers["Content-Type"] == ["text/plain"])
        #expect(stored.response.headers["Content-Length"] == ["4"])
        #expect(stored.cachedResponse.entryID == id)
        #expect(await stored.data == Data("body".utf8))
    }

    @Test
    func revalidation_whenA304CarriesNoCacheControlAtAll_stillRenewsTheEntry() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "public, max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache, client: Client(head: head(status: 304, [])))

        // Then
        #expect(sources(output) == [.revalidation, .cache])
    }

    /// RFC 9111 §4.3.3: the validated response may answer the request that triggered the
    /// validation even when its freshness lifetime is already over.
    @Test
    func revalidation_whenA304ConfirmsAnEntryThatIsAlwaysStale_stillServesIt() async throws {
        // Given: `max-age=0`, the usual "revalidate every time", and the strategy that does.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=0")]),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(head: head(status: 304, [("Cache-Control", "max-age=0")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then: the cached body, after the one conditional request, not a second trip.
        #expect(sources(output) == [.revalidation, .cache])
        #expect(client.requests == 1)
    }

    @Test
    func revalidation_whenA304ConfirmsAnEntryWhoseExpiresIsPast_stillServesIt() async throws {
        // Given: only an `Expires` that has gone by, which the 304 does not repeat.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Expires", httpDate(-3_600))]),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(head: head(status: 304, []))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then
        #expect(sources(output) == [.revalidation, .cache])
    }

    @Test
    func revalidation_whenA304ConfirmsAnEntryThatTheAgeUsedUp_stillServesIt() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=60")]),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(head: head(status: 304, [("Cache-Control", "max-age=60"), ("Age", "120")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then
        #expect(sources(output) == [.revalidation, .cache])
    }

    @Test
    func revalidation_whenAnEntryIsServedWithoutRevalidating_stillHonoursItsFreshness() async throws {
        // Given: what skipping the freshness check must not leak into the other strategies.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=0")]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    // MARK: - Freshness that is there but cannot be read is stale

    @Test(arguments: ["0", "-1", "", "yesterday", "Sun 06 Nov 1994"])
    func freshness_whenExpiresIsNotADate_isStale(_ expires: String) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(response([("Expires", expires)]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then: not served, and the request goes out.
        #expect(isServed(output) == false)
    }

    /// RFC 9111 §5.3: with a `max-age` there is no `Expires` to read. Stacks that add the one for
    /// old clients next to the other (`Expires: 0`, `-1`) are common, and they are not asking for
    /// a request per use.
    @Test(arguments: ["0", "-1", "Thu, 01 Jan 1970 00:00:00 GMT"])
    func freshness_whenMaxAgeIsValid_expiresIsNotRead(_ expires: String) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600"), ("Expires", expires)]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    /// The `max-age` that is there and cannot be read is a stale response on its own account,
    /// whatever `Expires` says.
    @Test
    func freshness_whenMaxAgeIsNotANumber_aFutureExpiresDoesNotMakeItFresh() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=abc"), ("Expires", httpDate(3_600))]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    /// RFC 9110 §5.6.7: the obsolete RFC 850 and asctime formats are dates too, so an `Expires`
    /// in one of them is read, not taken for an unreadable one (which is stale).
    @Test(arguments: ["Sunday, 06-Nov-2999 08:49:37 GMT", "Sun Nov  6 08:49:37 2999"])
    func freshness_whenExpiresIsInAnObsoleteDateFormat_isRead(_ expires: String) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(response([("Expires", expires)]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    /// The zone was never looked at, so a far future `Expires` in `PST` was read as GMT. An
    /// abbreviation names more than one offset: unreadable, hence stale.
    @Test
    func freshness_whenExpiresHasAZoneAbbreviation_isStale() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Expires", "Sun, 06 Nov 2999 08:49:37 PST")]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    /// A numeric zone shifts the instant. The wall clock of half an hour from now, written in
    /// `+0100`, is half an hour ago: it used to be read as GMT and served.
    @Test
    func freshness_whenExpiresHasANumericZone_itShiftsTheInstant() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)
        let wallClock = httpDate(1_800).replacing(" GMT", with: " +0100")

        await store(response([("Expires", wallClock)]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test
    func freshness_whenExpiresIsInTheFuture_isStillServed() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(response([("Expires", httpDate(3_600))]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    @Test
    func freshness_whenTwoExpiresDisagree_theEarlierOneWins() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Expires", httpDate(-60)), ("Expires", httpDate(3_600))]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test(arguments: ["max-age=abc", "max-age=-1", "max-age=", "max-age", "max-age=1.5", "max-age=1e3"])
    func freshness_whenMaxAgeIsNotANumberOfSeconds_isStale(_ directive: String) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(response([("Cache-Control", "public, " + directive)]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test
    func freshness_whenTwoMaxAgesDisagree_theSmallerOneWins() async throws {
        // Given: stored ten seconds ago, so `max-age=5` has run out and `max-age=3600` has not.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600"), ("Cache-Control", "max-age=5")], age: 10),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test
    func freshness_whenMaxAgeIsBeyondWhatAnIntHolds_isStillAValidMaxAge() async throws {
        // Given: RFC 9111 §1.2.2 reads it as 2^31 seconds, which is not a malformed header.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=99999999999999999999")]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    @Test
    func freshness_whenMaxAgeIsBeyondTheCeiling_readsAsInt32Max() async throws {
        // Given: the ceiling is `Int32.max`, so that the constant fits an `Int` on watchOS
        // arm64_32. An `Age` equal to it uses the whole `max-age` up (RFC 9111 §4.2.3), leaving no
        // time: with the RFC's 2^31 it would leave one second and the entry would be served.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=99999999999999999999"), ("Age", "\(Int32.max)")]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test
    func freshness_whenMaxAgeIsQuoted_isRead() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(response([("Cache-Control", "max-age=\"3600\"")]), key: configuration.url, in: dataCache)

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    // MARK: - Age

    @Test
    func freshness_whenAgeUsesUpTheMaxAge_isStale() async throws {
        // Given: a response that was already 3500 s old when it arrived, and a `max-age` of 3600
        // that is counted from when it was made, not from when it arrived. 100 s left; 200 s
        // have gone by since it was stored.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600"), ("Age", "3500")], age: 200),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test(arguments: [["10", "3500"], ["3500", "10"]])
    func freshness_whenThereAreSeveralAges_theGreatestOneCounts(_ ages: [String]) async throws {
        // Given: the same response as above, but its age is said twice, and only the greater of
        // the two uses up the `max-age`.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600")] + ages.map { ("Age", $0) }, age: 200),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output) == false)
    }

    @Test
    func freshness_whenAgeLeavesRoomInTheMaxAge_isStillServed() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600"), ("Age", "3500")], age: 10),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    @Test
    func freshness_whenAgeIsNotANumber_countsAsNone() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .returnCachedDataElseLoad)

        await store(
            response([("Cache-Control", "max-age=3600"), ("Age", "old")]),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(configuration, in: dataCache)

        // Then
        #expect(isServed(output))
    }

    @Test
    func revalidation_whenA304ComesWithoutAge_theEntryDoesNotKeepTheOldOne() async throws {
        // Given: an entry that arrived through a cache that had held it for 3500 s, and has since
        // run out; revalidating confirms it, and the origin says nothing of an age.
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=3600"), ("Age", "3500")], age: 200),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(head: head(status: 304, [("Cache-Control", "max-age=3600")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then: it is fresh for as long as the origin said, and the old age is not held against it.
        #expect(sources(output) == [.revalidation, .cache])

        let stored = await dataCache.getCachedData(forKey: configuration.url, policy: .all)
        #expect(stored?.response.headers["Age"] == nil)
    }

    // MARK: - The conditional HEAD

    /// With neither `ETag` nor `Last-Modified` the `HEAD` has nothing to say, and nothing it
    /// answers is taken as a confirmation: the request that follows is the same without it.
    @Test
    func revalidation_whenTheEntryHasNoValidator_noHeadIsSent() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(response([("Cache-Control", "max-age=3600")]), key: configuration.url, in: dataCache)

        let client = Client(head: head(status: 304, [("Cache-Control", "max-age=3600")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then
        #expect(client.requests == 0)
        #expect(isServed(output) == false)
    }

    /// RFC 9111 §4.3.5: a `HEAD` that matches the validators and reports another size is not the
    /// same representation.
    @Test(arguments: [("4", true), ("999", false)])
    func revalidation_whenTheHeadAnswers200_itsContentLengthHasToBeTheStoredOne(
        _ length: String,
        isServedFromCache: Bool
    ) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Content-Length", "4"), ("Cache-Control", "max-age=3600")]),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(
            head: head(
                status: 200,
                [("ETag", "\"v1\""), ("Content-Length", length), ("Cache-Control", "max-age=3600")]
            )
        )

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then
        #expect(client.requests == 1)
        #expect(isServed(output) == isServedFromCache)
    }

    /// A `HEAD` that says nothing of the size (some servers leave it out) is not a disagreement.
    @Test
    func revalidation_whenTheHeadAnswers200WithoutAContentLength_theEntryIsConfirmed() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Content-Length", "4"), ("Cache-Control", "max-age=3600")]),
            key: configuration.url,
            in: dataCache
        )

        let client = Client(head: head(status: 200, [("ETag", "\"v1\""), ("Cache-Control", "max-age=3600")]))

        // When
        let output = await decide(configuration, in: dataCache, client: client)

        // Then
        #expect(isServed(output))
    }

    /// RFC 9111 §4.3.4: a `304` that names another entity than the stored one does not update it,
    /// and is not a confirmation of it: the response is loaded.
    @Test
    func revalidation_whenA304NamesAnotherETag_theEntryIsNotUpdatedAndTheResponseIsLoaded() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(
            configuration,
            in: dataCache,
            client: Client(head: head(status: 304, [("ETag", "\"v2\""), ("Cache-Control", "max-age=60")]))
        )

        // Then
        #expect(isServed(output) == false)

        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: .all))
        #expect(stored.response.headers["ETag"] == ["\"v1\""])
        #expect(stored.response.headers["Cache-Control"] == ["max-age=3600"])
    }

    /// A `304` does not carry what belongs to the exchange it came on into the stored response.
    @Test
    func revalidation_whenA304CarriesACookieAChallengeOrAHopHeader_theEntryDoesNotTakeThem() async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=3600")], age: 7_200),
            key: configuration.url,
            in: dataCache
        )

        let confirmation = head(
            status: 304,
            [
                ("Set-Cookie", "session=A"), ("Set-Cookie2", "session=A"), ("WWW-Authenticate", "Basic"),
                ("Authentication-Info", "x"), ("Proxy-Authentication-Info", "y"),
                ("Connection", "X-Hop"), ("X-Hop", "1"), ("X-Revision", "2"),
            ]
        )

        // When
        _ = await decide(configuration, in: dataCache, client: Client(head: confirmation))

        // Then
        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: .all))

        for name in ["Set-Cookie", "Set-Cookie2", "WWW-Authenticate", "Authentication-Info", "X-Hop"] {
            #expect(stored.response.headers[name] == nil, "\(name)")
        }

        #expect(stored.response.headers["Proxy-Authentication-Info"] == nil)
        #expect(stored.response.headers["X-Revision"] == ["2"])
    }

    // MARK: - A revalidation does not touch an entry written meanwhile

    /// `DataCache` keys an entry by URL, so another account's request for the same URL replaces
    /// the entry while the first is waiting for the origin's answer. What the origin confirmed is
    /// the first account's entry, which is no longer there.
    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func revalidation_whenAnotherAccountStoresTheKeyMeanwhile_doesNotGiveItTheFirstAccountsResponse(
        _ policy: DataCache.Policy.Set
    ) async throws {
        // Given: an entry stored for user1, and user1 revalidating it.
        let dataCache = makeCache()
        let configuration = makeConfiguration(
            strategy: .reloadAndValidateCachedData,
            policy: policy,
            headers: [("Authorization", "Bearer user1")]
        )

        let credentials = { (token: String) -> [String: String] in
            [
                "authorization": Internals.CacheControl.digest(ofCredential: token, field: "authorization"),
                "cookie": "",
                "proxy-authorization": "",
            ]
        }

        let headers = [("ETag", "\"v1\""), ("Cache-Control", "max-age=3600")]

        await store(
            response(headers, varyRequestHeaders: credentials("Bearer user1"), policy: policy),
            body: "user1's body",
            key: configuration.url,
            in: dataCache
        )

        let started = Gate()
        let release = Gate()

        let client = Client(
            // The 304 carries a different `Cache-Control`, so the stored response has to change.
            head: head(status: 304, [("Cache-Control", "max-age=7200")]),
            onRequest: {
                await started.open()
                await release.wait()
            }
        )

        let revalidation = _Concurrency.Task {
            await decide(configuration, in: dataCache, client: client)
        }

        await started.wait()

        // When: user2 misses on credentials and stores the key while the origin has not answered.
        await store(
            response(headers, varyRequestHeaders: credentials("Bearer user2"), policy: policy),
            body: "user2's body",
            key: configuration.url,
            in: dataCache
        )

        await release.open()
        let output = await revalidation.value

        // Then: user1 is not given what is stored for user2: the request goes out instead.
        #expect(isServed(output) == false)

        // And what is stored is still user2's, with user2's digests.
        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: policy))
        #expect(await stored.data == Data("user2's body".utf8))
        #expect(stored.cachedResponse.varyRequestHeaders == credentials("Bearer user2"))
        #expect(stored.response.headers.first(name: "Cache-Control") == "max-age=3600")
    }

    /// Several requests revalidate the same entry together, each with a 304 of its own, and the one
    /// the others find rewritten is as good as the one they would have written: all of them are
    /// served from the cache, and the entry is still there afterwards. On disk each rewrite moves
    /// the body to a new directory, so a repeated run is what would catch an update that takes the
    /// entry down with it.
    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func revalidation_whenTheSameEntryIsRevalidatedConcurrently_everyRequestIsServedFromTheCache(
        _ policy: DataCache.Policy.Set
    ) async throws {
        let revalidations = 4

        for _ in 0..<12 {
            // Given
            let dataCache = makeCache()
            let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData, policy: policy)

            await store(
                response([("ETag", "\"v1\""), ("Cache-Control", "max-age=5")], policy: policy, age: 10),
                body: "the body",
                key: configuration.url,
                in: dataCache
            )

            let barrier = Barrier(count: revalidations)
            let client = Client(
                head: head(status: 304, [("Cache-Control", "max-age=7200")]),
                onRequest: { await barrier.arrive() }
            )

            // When: all of them have sent their conditional request before any gets an answer.
            let outputs = await withTaskGroup(of: Internals.CacheControl.Output.self) { group in
                for _ in 0..<revalidations {
                    group.addTask { await decide(configuration, in: dataCache, client: client) }
                }

                return await group.reduce(into: []) { $0.append($1) }
            }

            // Then
            #expect(outputs.count == revalidations)
            #expect(outputs.allSatisfy { sources($0) == [.revalidation, .cache] })

            let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: policy))
            #expect(await stored.data == Data("the body".utf8))
            #expect(stored.response.headers.first(name: "Cache-Control") == "max-age=7200")
        }
    }

    @Test(arguments: [DataCache.Policy.Set.memory, .disk, .all])
    func revalidation_whenNothingIsStoredMeanwhile_stillRenewsTheEntry(_ policy: DataCache.Policy.Set) async throws {
        // Given
        let dataCache = makeCache()
        let configuration = makeConfiguration(strategy: .reloadAndValidateCachedData, policy: policy)

        await store(
            response([("ETag", "\"v1\""), ("Cache-Control", "max-age=5")], policy: policy, age: 10),
            body: "the body",
            key: configuration.url,
            in: dataCache
        )

        // When
        let output = await decide(
            configuration,
            in: dataCache,
            client: Client(head: head(status: 304, [("Cache-Control", "max-age=7200")]))
        )

        // Then
        #expect(sources(output) == [.revalidation, .cache])

        let stored = try #require(await dataCache.getCachedData(forKey: configuration.url, policy: policy))
        #expect(await stored.data == Data("the body".utf8))
        #expect(stored.response.headers.first(name: "Cache-Control") == "max-age=7200")
    }
}
