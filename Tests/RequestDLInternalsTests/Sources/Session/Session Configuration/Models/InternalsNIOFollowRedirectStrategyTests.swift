//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import AsyncHTTPClient
import NIOHTTP1
import Testing

@testable import RequestDLInternals

/// `Internals.NIOFollowRedirectStrategy` stands in for AsyncHTTPClient's own
/// `.follow(max:allowCycles:)`, so what is covered here is that it makes the decisions `.follow`
/// does (the limit, the cycle check, and the errors they fail with), plus the one it makes
/// differently on purpose: an explicit `Host` does not follow a redirect to another origin.
struct InternalsNIOFollowRedirectStrategyTests {

    // MARK: - Limit

    /// `.follow(max: 1, ...)` follows one redirect and fails the second.
    @Test
    func redirectDecision_whenWithinTheLimit_follows() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 1, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(to: "https://example.com/b", history: ["https://example.com/a"])
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(request.url == "https://example.com/b")
    }

    @Test
    func redirectDecision_whenPastTheLimit_failsWithRedirectLimitReached() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 1, allowCycles: false)

        // When / Then
        #expect(throws: HTTPClientError.redirectLimitReached) {
            try strategy.redirectDecision(
                for: context(
                    to: "https://example.com/c",
                    history: ["https://example.com/a", "https://example.com/b"]
                )
            )
        }
    }

    @Test
    func redirectDecision_whenMaxIsZero_followsNothing() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 0, allowCycles: false)

        // When / Then
        #expect(throws: HTTPClientError.redirectLimitReached) {
            try strategy.redirectDecision(
                for: context(to: "https://example.com/b", history: ["https://example.com/a"])
            )
        }
    }

    // MARK: - Cycles

    @Test
    func redirectDecision_whenRevisitingAURLAndCyclesAreNotAllowed_failsWithRedirectCycleDetected() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When / Then
        #expect(throws: HTTPClientError.redirectCycleDetected) {
            try strategy.redirectDecision(
                for: context(
                    to: "https://example.com/a",
                    history: ["https://example.com/a", "https://example.com/b"]
                )
            )
        }
    }

    @Test
    func redirectDecision_whenRevisitingAURLAndCyclesAreAllowed_follows() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: true)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: "https://example.com/a",
                history: ["https://example.com/a", "https://example.com/b"]
            )
        )

        // Then
        guard case .follow = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }
    }

    /// The limit is checked first, as `.follow` does, so a chain that is both too long and a cycle
    /// reports the limit.
    @Test
    func redirectDecision_whenBothTheLimitAndACycleApply_reportsTheLimit() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 1, allowCycles: false)

        // When / Then
        #expect(throws: HTTPClientError.redirectLimitReached) {
            try strategy.redirectDecision(
                for: context(
                    to: "https://example.com/a",
                    history: ["https://example.com/a", "https://example.com/b"]
                )
            )
        }
    }

    // MARK: - Headers

    @Test
    func redirectDecision_whenRedirectLeavesTheOrigin_dropsTheHostHeader() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: "https://other.example.com/b",
                history: ["https://example.com/a"],
                headers: ["Host": "api.internal", "X-Custom": "kept"]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(!request.headers.contains(name: "Host"))
        #expect(request.headers.first(name: "X-Custom") == "kept")
    }

    @Test
    func redirectDecision_whenRedirectStaysOnTheOrigin_keepsTheHostHeader() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: "https://example.com/b",
                history: ["https://example.com/a"],
                headers: ["Host": "api.internal"]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(request.headers.first(name: "Host") == "api.internal")
    }

    /// AsyncHTTPClient compares the URLs as written, so its candidate for a `Location` that spells
    /// the origin another way has lost the credentials the previous hop was sent. It is one origin
    /// (RFC 6454), and `URLSession` keeps them, so they are given back.
    @Test(
        arguments: [
            ("http://localhost:8080/a", "http://LOCALHOST:8080/b"),
            ("https://example.com/a", "https://example.com:443/b"),
            ("http://example.com:80/a", "HTTP://example.com/b"),
        ]
    )
    func redirectDecision_whenTheLocationSpellsTheSameOriginAnotherWay_keepsTheCredentials(
        previous: String,
        next: String
    ) throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: next,
                history: [previous],
                headers: ["X-Custom": "kept"],
                previousHeaders: ["Authorization": "Bearer secret", "Cookie": "session=abc", "X-Custom": "old"]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(request.headers.first(name: "Authorization") == "Bearer secret")
        #expect(request.headers.first(name: "Cookie") == "session=abc")
        #expect(request.headers.first(name: "X-Custom") == "kept")
    }

    @Test
    func redirectDecision_whenTheCredentialsAreHiddenOnRedirect_doesNotGiveThemBackForTheSameOrigin() throws {
        // Given
        var hidden = Internals.RedirectHiddenHeaders()
        hidden.insert(name: "Authorization", onAnyRedirect: true)

        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false, hiddenHeaders: hidden)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: "http://LOCALHOST:8080/b",
                history: ["http://localhost:8080/a"],
                previousHeaders: ["Authorization": "Bearer secret", "Cookie": "session=abc"]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(!request.headers.contains(name: "Authorization"))
        #expect(request.headers.first(name: "Cookie") == "session=abc")
    }

    /// AsyncHTTPClient reads a port that does not fit in an `Int` as no port at all, and the
    /// `Location` is followed to the scheme's default one: `:99999999999999999999` went to port 80.
    @Test(
        arguments: [
            "http://127.0.0.1:99999/next",
            "http://127.0.0.1:65536/next",
            "http://127.0.0.1:99999999999999999999/next",
            "http://127.0.0.1:12ab/next",
        ]
    )
    func redirectDecision_whenTheLocationHasAPortThatIsNotValid_failsWithInvalidURL(url: String) {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When / Then
        #expect(throws: Internals.RedirectError.self) {
            try strategy.redirectDecision(for: context(to: url, history: ["https://example.com/a"]))
        }
    }

    /// Not covered by the end-to-end test of `.nio`: AsyncHTTPClient 1.42.5 refuses the port itself
    /// before this is asked. This is the check of the package on its own, so the rule does not
    /// depend on which fork is resolved: a port that does not fit in an `Int` is read as no port,
    /// which is the default one, which a rule that covers the host then maps to its destination.
    @Test
    func redirectDecision_whenTheLocationHasAPortThatOverflowsAndARuleCoversTheHost_failsInsteadOfFollowingTheRule() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(
            max: 5,
            allowCycles: false,
            urlOverrides: .init(rules: [
                .init(
                    origin: .init(scheme: "http", host: "staging.example.test", port: nil, pathComponents: []),
                    destination: .init(scheme: "http", host: "127.0.0.1", port: 8080, pathComponents: [])
                )
            ])
        )

        // When / Then
        #expect(throws: Internals.RedirectError.self) {
            try strategy.redirectDecision(
                for: context(
                    to: "http://staging.example.test:99999999999999999999/next",
                    history: ["http://127.0.0.1:8080/start"]
                )
            )
        }
    }

    @Test
    func redirectDecision_whenTheLocationHasTheLargestPort_follows() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(to: "http://127.0.0.1:65535/next", history: ["https://example.com/a"])
        )

        // Then
        guard case .follow = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }
    }

    @Test
    func redirectDecision_whenTheLocationIsAnotherOrigin_doesNotGiveTheCredentialsBack() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(max: 5, allowCycles: false)

        // When
        let decision = try strategy.redirectDecision(
            for: context(
                to: "http://LOCALHOST:9090/b",
                history: ["http://localhost:8080/a"],
                previousHeaders: ["Authorization": "Bearer secret", "Cookie": "session=abc"]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(!request.headers.contains(name: "Authorization"))
        #expect(!request.headers.contains(name: "Cookie"))
    }

    /// The leak behind the credential headers: a `Location` on the origin the previous hop went
    /// to keeps every credential in AsyncHTTPClient's own rewrite, and a path-scoped rule then maps
    /// it to another origin. What goes there must be what any redirect to another origin carries.
    @Test
    func redirectDecision_whenAPathScopedRuleMapsASameOriginLocationToAnotherOrigin_dropsTheCredentials() throws {
        // Given: `/v1` is not covered, `/v2` is, and goes to `mock.internal`.
        let strategy = Internals.NIOFollowRedirectStrategy(
            max: 5,
            allowCycles: false,
            urlOverrides: .init(rules: [
                .init(
                    origin: .init(scheme: "https", host: "api.example.com", port: nil, pathComponents: ["v2"]),
                    destination: .init(scheme: "https", host: "mock.internal", port: nil, pathComponents: [])
                )
            ])
        )

        // When: AsyncHTTPClient saw a same-origin redirect and kept everything.
        let decision = try strategy.redirectDecision(
            for: context(
                to: "https://api.example.com/v2/x",
                history: ["https://api.example.com/v1/x"],
                headers: [
                    "Authorization": "Bearer prod",
                    "Cookie": "s=1",
                    "Origin": "https://api.example.com",
                    "Proxy-Authorization": "Basic cHJveHk=",
                    "Host": "api.example.com",
                    "X-Custom": "kept",
                ]
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(request.url == "https://mock.internal/x")

        for name in Internals.RedirectSanitizer.crossOriginHeaders {
            #expect(!request.headers.contains(name: name), "\(name) reached another origin")
        }

        #expect(request.headers.first(name: "X-Custom") == "kept")
    }

    /// The other direction, which has to keep working: a `Location` that spells the host an
    /// override stands in for looks like another origin to AsyncHTTPClient, which took the
    /// credentials off, and is put back when the rewrite lands on the origin the previous hop
    /// went to.
    @Test
    func redirectDecision_whenTheRuleMapsALocationBackToThePreviousOrigin_keepsTheCredentialsItWasSent() throws {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(
            max: 5,
            allowCycles: false,
            urlOverrides: .init(rules: [
                .init(
                    origin: .init(scheme: "https", host: "staging.example.com", port: nil, pathComponents: []),
                    destination: .init(scheme: "http", host: "127.0.0.1", port: 8080, pathComponents: [])
                )
            ])
        )

        // When: the previous hop went to the mapped origin, the `Location` names the real one.
        var previous = HTTPClientRequest(url: "http://127.0.0.1:8080/a")
        previous.headers = ["Authorization": "Bearer t", "Cookie": "s=1"]

        var candidate = HTTPClientRequest(url: "https://staging.example.com/b")
        candidate.headers = ["X-Custom": "kept"]

        let decision = try strategy.redirectDecision(
            for: HTTPClientRedirectContext(
                redirectRequest: candidate,
                response: .init(version: .http1_1, status: .found),
                history: [
                    HTTPClientRequestResponse(
                        request: previous,
                        responseHead: .init(version: .http1_1, status: .found)
                    )
                ],
                redirectCount: 0
            )
        )

        // Then
        guard case .follow(let request) = decision else {
            Issue.record("Expected .follow, got \(decision)")
            return
        }

        #expect(request.url == "http://127.0.0.1:8080/b")
        #expect(request.headers.first(name: "Authorization") == "Bearer t")
        #expect(request.headers.first(name: "Cookie") == "s=1")
    }

    /// A rule covers the `Location` but the URL it maps to cannot be built: following it as the
    /// server wrote it would reach the host the rule stands in for.
    @Test
    func redirectDecision_whenARuleCoversTheLocationButItsDestinationCannotBeBuilt_failsInsteadOfFollowingIt() {
        // Given
        let strategy = Internals.NIOFollowRedirectStrategy(
            max: 5,
            allowCycles: false,
            urlOverrides: .init(rules: [
                .init(
                    origin: .init(scheme: "https", host: "staging.example.com", port: nil, pathComponents: []),
                    destination: .init(scheme: "https", host: "not a host", port: nil, pathComponents: [])
                )
            ])
        )

        // When / Then
        let error = #expect(throws: Internals.RedirectError.self) {
            try strategy.redirectDecision(
                for: context(
                    to: "https://staging.example.com/b",
                    history: ["https://staging.example.com/a"],
                    headers: ["Authorization": "Bearer prod"]
                )
            )
        }

        #expect(error?.reason == .invalidURL(nil))
    }

    // MARK: - Private methods

    private func context(
        to url: String,
        history: [String],
        headers: HTTPHeaders = [:],
        previousHeaders: HTTPHeaders = [:]
    ) -> HTTPClientRedirectContext {
        var candidate = HTTPClientRequest(url: url)
        candidate.headers = headers

        return HTTPClientRedirectContext(
            redirectRequest: candidate,
            response: .init(version: .http1_1, status: .found),
            history: history.map {
                var request = HTTPClientRequest(url: $0)
                request.headers = previousHeaders

                return HTTPClientRequestResponse(
                    request: request,
                    responseHead: .init(version: .http1_1, status: .found)
                )
            },
            redirectCount: history.count - 1
        )
    }
}

#endif
