//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(Darwin)
import Foundation
#else
import FoundationEssentials
#endif

#if canImport(NIOCore)

/// What a redirect carries and does, the same on every executor, end to end through the public API.
///
/// `ScriptedServer`s are the origins (two ports are two origins) and say what reached the wire:
/// the method, the path and the headers of every request, which is what a divergence between
/// `URLSession` and AsyncHTTPClient is about.
struct RedirectExecutorParityTests {

    // MARK: - Inner types

    /// How redirects are followed: the session's own default, the fixed limits, or a strategy that
    /// answers with what it was handed.
    enum Mode: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case standard
        case follow
        case strategy

        var testDescription: String { rawValue }

        func apply(to session: Session) -> Session {
            switch self {
            case .standard:
                return session
            case .follow:
                return session.enableRedirectFollow(max: 5, allowCycles: false)
            case .strategy:
                return session.onRedirect { context in .follow(context.redirectRequest) }
            }
        }
    }

    // MARK: - Tests

    /// A session that says nothing about redirects follows them with the default configuration,
    /// which is where an explicit `Host` is kept from the origin it was not addressed to. AsyncHTTPClient's
    /// own redirect handling, which a session with no configuration used to get, knows nothing of it.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenRedirectedToAnotherOrigin_doesNotForwardTheExplicitHostHeader(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let destination = try await ScriptedServer { _ in .ok() }
        let target = "\(destination.origin)/final"
        let origin = try await ScriptedServer { _ in .redirect(to: target) }

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(origin.port)")
            Path("/start")
            HostHeader("api.internal")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let received = try #require(destination.requests.first)

        await origin.shutdown()
        await destination.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(received.uri == "/final")
        #expect(received.header("Host") != nil)
        #expect(received.header("Host") != "api.internal")
    }

    /// `Authorization` and `Proxy-Authorization` stay with a redirect that does not leave the
    /// origin they were sent to. `URLSession` takes them off every redirect on its own.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenRedirectedWithinTheSameOrigin_keepsTheCredentials(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let server = try await ScriptedServer { received in
            received.uri == "/start" ? .redirect(to: "/next") : .ok()
        }

        let seenByStrategy = LockedValueBox<[String: String?]>([:])

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/start")
            CustomHeader(name: "Authorization", value: "Bearer secret")
            CustomHeader(name: "Proxy-Authorization", value: "Basic c2VjcmV0")

            if mode == .strategy {
                executor.pinnedSession.onRedirect { context in
                    seenByStrategy.withLockedValue {
                        $0["Authorization"] = context.redirectRequest.headers.first(name: "Authorization")
                        $0["Proxy-Authorization"] = context.redirectRequest.headers.first(name: "Proxy-Authorization")
                    }
                    return .follow(context.redirectRequest)
                }
            } else {
                mode.apply(to: executor.pinnedSession)
            }
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(requests.map(\.uri) == ["/start", "/next"])

        let last = try #require(requests.last)
        #expect(last.header("Authorization") == "Bearer secret")
        #expect(last.header("Proxy-Authorization") == "Basic c2VjcmV0")

        if mode == .strategy {
            // What the strategy is handed is what is going to be sent, not what the system left.
            #expect(seenByStrategy.withLockedValue { $0["Authorization"] } == "Bearer secret")
            #expect(seenByStrategy.withLockedValue { $0["Proxy-Authorization"] } == "Basic c2VjcmV0")
        }
    }

    /// AsyncHTTPClient does not read a redirect response with more than 3 KB of body: it sends the
    /// next request and cancels the exchange. Before 1.44.1 of the fork that cancellation reached the
    /// next request too, and the task failed with `HTTPClientError.cancelled`.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenTheRedirectResponseHasALargeBody_followsTheRedirect(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let body = String(repeating: "x", count: 8 * 1_024)
        let server = try await ScriptedServer { received in
            received.uri == "/start"
                ? ScriptedServer.Reply(status: 302, headers: [("Location", "/next")], body: body)
                : .ok()
        }

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/start")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(result.payload == Data("reached".utf8))
        #expect(requests.map(\.uri) == ["/start", "/next"])
    }

    /// A `Location` with a port that does not fit in 16 bits used to end the process on `.nio` and
    /// `.nioTransportServices`, inside AsyncHTTPClient (NIOCore's `in_port_t(port)` traps), and
    /// `URLSession` followed it and failed with its own connection error. Now the request fails
    /// with the same `RedirectError` on every executor, and nothing is sent to the port.
    @Test(
        arguments: TransferTestExecutor.allCases,
        [Mode.standard, .follow, .strategy].flatMap { mode in
            ["99999", "65536", "99999999999999999999"].map { (mode: mode, port: $0) }
        }
    )
    func dataTask_whenTheLocationHasAPortThatDoesNotFit_failsWithTheRedirectError(
        executor: TransferTestExecutor,
        redirect: (mode: Mode, port: String)
    ) async throws {
        let (mode, port) = redirect

        // Given
        let server = try await ScriptedServer { _ in .redirect(to: "http://127.0.0.1:\(port)/") }

        // When
        var thrown: RedirectError?

        do {
            _ = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/start")

                if mode == .strategy {
                    executor.pinnedSession.onRedirect { context in
                        .follow(context.redirectRequest)
                    }
                } else {
                    mode.apply(to: executor.pinnedSession)
                }
            }
            .result()
        } catch let error as RedirectError {
            thrown = error
        }

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(thrown?.reason == .invalidURL)
        #expect(requests.map(\.uri) == ["/start"])
    }

    /// A port that does not fit in an `Int` is no port to the parser, which reads it as the scheme's
    /// default, so the `Location` is on the origin a rule covers. The rule must not turn it into a
    /// URL that is fine: it is refused before the rule is applied.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenTheLocationHasAPortThatOverflowsAndARuleCoversTheHost_failsWithTheRedirectError(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let server = try await ScriptedServer { _ in
            .redirect(to: "http://staging.example.test:99999999999999999999/next")
        }

        // When
        var thrown: RedirectError?

        do {
            _ = try await DataTask {
                BaseURL(.http, host: "staging.example.test")
                Path("/start")

                URLOverride("http://127.0.0.1:\(server.port)", from: "http://staging.example.test")

                mode.apply(to: executor.pinnedSession)
            }
            .result()
        } catch let error as RedirectError {
            thrown = error
        }

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(thrown?.reason == .invalidURL)
        #expect(requests.map(\.uri) == ["/start"])
    }

    /// The same for what a strategy answers with: a port that does not fit in an `Int` is read as the
    /// default one, so the URL is on the origin a rule covers, and the rule must not turn it into a
    /// URL that is fine.
    @Test(arguments: TransferTestExecutor.allCases)
    func dataTask_whenTheStrategyAnswersWithAPortThatOverflowsAndARuleCoversTheHost_failsWithTheRedirectError(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let server = try await ScriptedServer { _ in .redirect(to: "/next") }

        // When
        var thrown: RedirectError?

        do {
            _ = try await DataTask {
                BaseURL(.http, host: "staging.example.test")
                Path("/start")

                URLOverride("http://127.0.0.1:\(server.port)", from: "http://staging.example.test")

                executor.pinnedSession.onRedirect { context in
                    var request = context.redirectRequest
                    request.url = "http://staging.example.test:99999999999999999999/strategy"
                    return .follow(request)
                }
            }
            .result()
        } catch let error as RedirectError {
            thrown = error
        }

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(thrown?.reason == .invalidURL)
        #expect(requests.map(\.uri) == ["/start"])
    }

    /// A `Location` that names no place to send the request to is not offered to a strategy, so
    /// `.doNotFollow` cannot keep the `3xx` as it can for a `Location` that is no URL at all: the
    /// request fails, on every executor, and the strategy is never asked.
    @Test(arguments: TransferTestExecutor.allCases, ["99999", "99999999999999999999"])
    func dataTask_whenTheLocationHasAPortThatDoesNotFit_aStrategyIsNotAsked(
        executor: TransferTestExecutor,
        port: String
    ) async throws {
        // Given
        let server = try await ScriptedServer { _ in .redirect(to: "http://127.0.0.1:\(port)/") }
        let asked = LockedValueBox(false)

        // When
        var thrown: RedirectError?

        do {
            _ = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/start")

                executor.pinnedSession.onRedirect { _ in
                    asked.withLockedValue { $0 = true }
                    return .doNotFollow
                }
            }
            .result()
        } catch let error as RedirectError {
            thrown = error
        }

        await server.shutdown()

        // Then
        #expect(thrown?.reason == .invalidURL)
        #expect(!asked.withLockedValue { $0 })
    }

    /// A strategy that writes its own URL is the app's code, but the URL can come from a header or a
    /// body of the response. A port that does not fit in 16 bits is refused on every executor:
    /// CFNetwork would keep its low 16 bits and send the request to port `P` for `P + 65536`.
    @Test(arguments: TransferTestExecutor.allCases, ["wrapsToTheServer", "99999", "99999999999999999999"])
    func dataTask_whenTheStrategyAnswersWithAPortThatDoesNotFit_failsWithTheRedirectError(
        executor: TransferTestExecutor,
        answer: String
    ) async throws {
        // Given
        let server = try await ScriptedServer { _ in .redirect(to: "/next") }
        let port = answer == "wrapsToTheServer" ? String(server.port + 65_536) : answer

        // When
        var thrown: RedirectError?

        do {
            _ = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/start")

                executor.pinnedSession.onRedirect { context in
                    var request = context.redirectRequest
                    request.url = "http://127.0.0.1:\(port)/truncated"
                    return .follow(request)
                }
            }
            .result()
        } catch let error as RedirectError {
            thrown = error
        }

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(thrown?.reason == .invalidURL)
        #expect(requests.map(\.uri) == ["/start"])
    }

    /// A host is the same origin in whatever case it is spelled (RFC 6454). AsyncHTTPClient compares
    /// the URLs as written and took `Authorization` off this redirect; `URLSession` is handed a
    /// normalized `Location` and kept it, so the same request was a 401 on one executor and a 200 on
    /// another.
    ///
    /// The host is the address of the server as an IPv4-mapped IPv6 literal, whose hexadecimal
    /// digits have a case, and no name to look up: `localhost` against `LOCALHOST` is the same test
    /// until `localhost` resolves to `::1` first, where whatever else listens on `::1:<port>`
    /// answers in place of this server.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenRedirectedToTheSameHostInAnotherCase_keepsTheCredentials(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let port = LockedValueBox("")

        let server = try await ScriptedServer { received in
            received.uri == "/start"
                ? .redirect(to: "http://[::FFFF:7F00:1]:\(port.withLockedValue { $0 })/next")
                : .ok()
        }

        port.withLockedValue { $0 = "\(server.port)" }
        let seenByStrategy = LockedValueBox<String?>(nil)

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "[::ffff:7f00:1]:\(server.port)")
            Path("/start")
            CustomHeader(name: "Authorization", value: "Bearer secret")
            CustomHeader(name: "Proxy-Authorization", value: "Basic c2VjcmV0")

            if mode == .strategy {
                executor.pinnedSession.onRedirect { context in
                    seenByStrategy.withLockedValue {
                        $0 = context.redirectRequest.headers.first(name: "Authorization")
                    }
                    return .follow(context.redirectRequest)
                }
            } else {
                mode.apply(to: executor.pinnedSession)
            }
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(requests.map(\.uri) == ["/start", "/next"])

        let last = try #require(requests.last)
        #expect(last.header("Authorization") == "Bearer secret")
        #expect(last.header("Proxy-Authorization") == "Basic c2VjcmV0")

        if mode == .strategy {
            #expect(seenByStrategy.withLockedValue { $0 } == "Bearer secret")
        }
    }

    /// Control for the test above: what the redirect keeps within its origin it still drops on the
    /// way to another one.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenRedirectedToAnotherOrigin_doesNotForwardTheCredentials(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let destination = try await ScriptedServer { _ in .ok() }
        let target = "\(destination.origin)/final"
        let origin = try await ScriptedServer { _ in .redirect(to: target) }

        // When
        _ = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(origin.port)")
            Path("/start")
            CustomHeader(name: "Authorization", value: "Bearer secret")
            CustomHeader(name: "Proxy-Authorization", value: "Basic c2VjcmV0")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let received = try #require(destination.requests.first)

        await origin.shutdown()
        await destination.shutdown()

        // Then
        #expect(received.header("Authorization") == nil)
        #expect(received.header("Proxy-Authorization") == nil)
    }

    /// A chain that leaves an origin and comes back to it (A, B, A): what was taken off on the way
    /// to B stays off on the way back. The credentials a hop gets back are the ones of the hop
    /// before it, not of the first request, and the hop before the way back is B's, which has none.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenRedirectedToAnotherOriginAndBack_doesNotGetTheCredentialsBack(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let originOfB = LockedValueBox<String>("")

        let a = try await ScriptedServer { received in
            received.uri == "/start" ? .redirect(to: "\(originOfB.withLockedValue { $0 })/mid") : .ok()
        }

        let b = try await ScriptedServer { _ in .redirect(to: "\(a.origin)/back") }
        originOfB.withLockedValue { $0 = b.origin }

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(a.port)")
            Path("/start")
            CustomHeader(name: "Authorization", value: "Bearer secret")
            CustomHeader(name: "Proxy-Authorization", value: "Basic c2VjcmV0")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let requestsOfA = a.requests
        let requestsOfB = b.requests

        await a.shutdown()
        await b.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(requestsOfA.map(\.uri) == ["/start", "/back"])
        #expect(requestsOfB.map(\.uri) == ["/mid"])

        #expect(requestsOfA.first?.header("Authorization") == "Bearer secret")
        #expect(requestsOfA.first?.header("Proxy-Authorization") == "Basic c2VjcmV0")

        for hop in [requestsOfB.first, requestsOfA.last] {
            #expect(hop?.header("Authorization") == nil)
            #expect(hop?.header("Proxy-Authorization") == nil)
        }
    }

    /// A `303` asks for the target with `GET` or `HEAD` (RFC 9110, 15.4.4). A `HEAD` that is sent
    /// back as `GET` downloads a body nobody asked for, and AsyncHTTPClient keeps `HEAD`.
    @Test(
        arguments: TransferTestExecutor.allCases,
        [("HEAD", "HEAD"), ("POST", "GET")]
    )
    func dataTask_whenAnswered303_requestsTheTargetTheWayTheRFCAsks(
        executor: TransferTestExecutor,
        methods: (original: String, redirected: String)
    ) async throws {
        // Given
        let server = try await ScriptedServer { received in
            received.uri == "/start" ? .redirect(303, to: "/next") : .ok()
        }

        // When
        _ = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/start")
            RequestMethod(methods.original == "HEAD" ? .head : .post)

            executor.pinnedSession
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(requests.map(\.method) == [methods.original, methods.redirected])
    }

    /// A `304` answers a conditional request with what the caller already has, and a `305` is a
    /// deprecated hint about a proxy: neither is a redirect, whatever `Location` they carry.
    /// `URLSession` hands the response back; AsyncHTTPClient followed them.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenAnsweredWith304Or305AndALocation_returnsTheStatusInsteadOfFollowing(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        for status in [304, 305] {
            // Given
            let asked = LockedValueBox(false)

            let server = try await ScriptedServer { received in
                received.uri == "/start" ? .redirect(status, to: "/next") : .ok()
            }

            // When
            let result = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/start")

                if mode == .strategy {
                    executor.pinnedSession.onRedirect { context in
                        asked.withLockedValue { $0 = true }
                        return .follow(context.redirectRequest)
                    }
                } else {
                    mode.apply(to: executor.pinnedSession)
                }
            }
            .result()

            let requests = server.requests
            await server.shutdown()

            // Then
            #expect(result.head.status.code == UInt(status))
            #expect(requests.map(\.uri) == ["/start"])
            #expect(!asked.withLockedValue { $0 })
        }
    }

    /// A `Location` that is no URL at all (`http://[bad`, `http://exa mple.com/`), or one that is
    /// not an HTTP(S) URL (`ftp:`, `mailto:`, `data:`): the redirect is not followed and the `3xx`
    /// is the response, on every executor. `URLSession` is handed such a URL with the bad character
    /// escaped and used to follow it and fail with its own `NSURLErrorDomain` error (the code
    /// depended on what was wrong), or, for `data:`, to follow it and fail on a response that is
    /// not HTTP.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenTheLocationIsNotAnHTTPURL_returnsTheRedirectResponse(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        for location in ["http://[bad", "http://exa mple.com/", "ftp://127.0.0.1/x", "mailto:a@b.c", "data:,hi"] {
            // Given
            let server = try await ScriptedServer { _ in .redirect(to: location) }
            let asked = LockedValueBox(false)

            // When
            let result = try await DataTask {
                BaseURL(.http, host: "127.0.0.1:\(server.port)")
                Path("/start")

                if mode == .strategy {
                    executor.pinnedSession.onRedirect { context in
                        asked.withLockedValue { $0 = true }
                        return .follow(context.redirectRequest)
                    }
                } else {
                    mode.apply(to: executor.pinnedSession)
                }
            }
            .result()

            let requests = server.requests
            await server.shutdown()

            // Then
            #expect(result.head.status.code == 302, "\(location)")
            #expect(requests.map(\.uri) == ["/start"], "\(location)")
            #expect(!asked.withLockedValue { $0 }, "\(location)")
        }
    }

    /// The user and password in a `Location` are the server's, not the caller's. `URLSession` used
    /// to answer a later `401` with them (curl sends them up front); AsyncHTTPClient never did.
    /// Now no executor does, so the `401` is the response.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenTheLocationHasUserInfo_doesNotAnswerAChallengeWithIt(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let origin = LockedValueBox("")

        let server = try await ScriptedServer { received in
            if received.uri == "/start" {
                return .redirect(to: "http://user:s3cret@\(origin.withLockedValue { $0 })/auth")
            }

            return received.header("Authorization") == nil
                ? .init(
                    status: 401,
                    headers: [("WWW-Authenticate", "Basic realm=\"x\"")],
                    body: "denied"
                )
                : .ok()
        }

        origin.withLockedValue { $0 = "127.0.0.1:\(server.port)" }

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/start")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(result.head.status.code == 401)
        #expect(requests.map(\.uri).prefix(2) == ["/start", "/auth"])
        #expect(requests.allSatisfy { $0.header("Authorization") == nil })
    }

    /// The `Location` is followed as the server wrote it, but the user and password in it are not
    /// reported back in `ResponseHead.url`, which goes to logs as often as not.
    @Test(arguments: TransferTestExecutor.allCases, [Mode.standard, .follow, .strategy])
    func dataTask_whenTheLocationHasUserInfo_doesNotReportItInTheResponseURL(
        executor: TransferTestExecutor,
        mode: Mode
    ) async throws {
        // Given
        let origin = LockedValueBox("")

        let server = try await ScriptedServer { received in
            received.uri == "/start"
                ? .redirect(to: "http://user:s3cret@\(origin.withLockedValue { $0 })/next?q=1")
                : .ok()
        }

        origin.withLockedValue { $0 = "127.0.0.1:\(server.port)" }

        // When
        let result = try await DataTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path("/start")

            mode.apply(to: executor.pinnedSession)
        }
        .result()

        let requests = server.requests
        await server.shutdown()

        // Then
        #expect(result.head.status.code == 200)
        #expect(requests.map(\.uri) == ["/start", "/next?q=1"])

        let reported = try #require(result.head.url?.absoluteString)
        #expect(reported == "http://127.0.0.1:\(server.port)/next?q=1")
        #expect(!reported.contains("s3cret"))
    }

    /// The server answers a request with the redirect as soon as it has read its body, while the
    /// client may still be writing it out: following the redirect must not be cancelled because the
    /// request body stream was. A regression of `requestStreamCancelled`, fixed in the
    /// `request-dl/async-http-client` fork (#38, #39), which only showed under CPU load.
    @Test(arguments: TransferTestExecutor.allCases.filter(\.isNIO))
    func dataTask_whenAPostOrPutIsRedirectedRightAfterItsBody_followsTheRedirect(
        executor: TransferTestExecutor
    ) async throws {
        // Given
        let statuses = [301, 302, 307]
        let attempts = 50

        let server = try await ScriptedServer { received in
            guard received.uri.hasPrefix("/start/") else {
                return .ok()
            }

            let attempt = received.uri.split(separator: "/").last.flatMap { Int($0) } ?? 0
            return .redirect(statuses[attempt % statuses.count], to: "/done/\(attempt)")
        }

        // When
        var failures: [String] = []

        for attempt in 0..<attempts {
            do {
                // Only a guard against a hang: the bug is an error thrown, never a slow request, and
                // a simulator that is starved (watchOS, tvOS and visionOS jobs of the CI) stalls a
                // whole test run for longer than 30 s.
                let result = try await completing(within: 180) {
                    try await DataTask {
                        BaseURL(.http, host: "127.0.0.1:\(server.port)")
                        Path("/start/\(attempt)")
                        RequestMethod(attempt.isMultiple(of: 2) ? .post : .put)
                        Payload(verbatim: "body \(attempt)", contentType: .text)

                        executor.pinnedSession
                    }
                    .result()
                }

                if result.head.status.code != 200 {
                    failures.append("#\(attempt): status \(result.head.status.code)")
                }
            } catch is EventuallyTimeoutError {
                failures.append("#\(attempt): did not finish within 180 s")
                break
            } catch {
                failures.append("#\(attempt): \(error)")
            }
        }

        let redirected = server.requests.filter { $0.uri.hasPrefix("/done/") }
        await server.shutdown()

        // Then
        // The runners that log only "Recorded an issue" drop the message of an expectation: what
        // went wrong is printed as well, so it is in the log.
        if !failures.isEmpty || redirected.count != attempts {
            let failed = "\(failures.count) failed of \(attempts)"
            let reached = "\(redirected.count) redirected requests reached the server"
            print("POST/PUT redirect loop on \(executor): \(failed), \(reached): \(failures)")
        }

        #expect(failures.isEmpty, "\(failures)")
        #expect(
            redirected.count == attempts,
            "\(redirected.count) of \(attempts) redirects reached the server"
        )
    }

    /// A session that says nothing about redirects follows 20, as `URLSession` does on its own, on
    /// every executor: a chain of 20 arrives, and the 21st hop fails with the limit being reached.
    /// It was 5 on every executor, where URLSession, OkHttp and the Fetch standard follow 20.
    @Test(arguments: TransferTestExecutor.allCases, [(hops: 6, arrives: true), (20, true), (21, false)])
    func dataTask_whenTheSessionSaysNothingAboutRedirects_follows20(
        executor: TransferTestExecutor,
        chain: (hops: Int, arrives: Bool)
    ) async throws {
        // Given
        let hops = chain.hops

        let server = try await ScriptedServer { received in
            let hop = received.uri.split(separator: "/").last.flatMap { Int($0) } ?? 0
            return hop < hops ? .redirect(to: "/hop/\(hop + 1)") : .ok()
        }

        // When
        let outcome: Result<Int, any Error> = await {
            do {
                let result = try await completing(within: 60) {
                    try await DataTask {
                        BaseURL(.http, host: "127.0.0.1:\(server.port)")
                        Path("/hop/0")

                        executor.pinnedSession
                    }
                    .result()
                }

                return .success(Int(result.head.status.code))
            } catch {
                return .failure(error)
            }
        }()

        await server.shutdown()

        // Then
        if chain.arrives {
            #expect((try? outcome.get()) == 200)
        } else {
            let error = try #require(outcome.failureValue as? RedirectError)
            #expect(error.reason == .limitReached)
        }
    }

    /// `.urlSession` stops a chain at 20 redirects on its own, whatever `max` is: what it fails
    /// with is the limit being reached, not the system's error.
    ///
    /// `Int.max` is how a caller asks for no limit of its own: the NIO executors then follow
    /// whatever length, and `.urlSession` still stops at the system's 20.
    @Test(arguments: TransferTestExecutor.allCases, [100, Int.max])
    func dataTask_whenTheChainIsLongerThanWhatTheExecutorCanFollow_failsOrFollowsButNeverWithTheSystemError(
        executor: TransferTestExecutor,
        max: Int
    ) async throws {
        // Given: 25 redirects, and a `max` that allows them all.
        let hops = 25

        let server = try await ScriptedServer { received in
            let hop = received.uri.split(separator: "/").last.flatMap { Int($0) } ?? 0
            return hop < hops ? .redirect(to: "/hop/\(hop + 1)") : .ok()
        }

        // When
        let outcome: Result<Int, any Error> = await {
            do {
                let result = try await completing(within: 60) {
                    try await DataTask {
                        BaseURL(.http, host: "127.0.0.1:\(server.port)")
                        Path("/hop/0")

                        executor.pinnedSession.enableRedirectFollow(max: max, allowCycles: false)
                    }
                    .result()
                }

                return .success(Int(result.head.status.code))
            } catch {
                return .failure(error)
            }
        }()

        await server.shutdown()

        // Then
        if executor.isNIO {
            #expect((try? outcome.get()) == 200)
        } else {
            let error = try #require(outcome.failureValue as? RedirectError)
            #expect(error.reason == .limitReached)
        }
    }
}

extension Result {

    fileprivate var failureValue: Failure? {
        if case .failure(let error) = self {
            return error
        }

        return nil
    }
}

#endif
