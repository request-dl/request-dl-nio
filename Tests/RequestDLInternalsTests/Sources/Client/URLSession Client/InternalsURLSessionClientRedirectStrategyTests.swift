//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(Darwin)

import Foundation
import Security

/// Covers `.strategy` mode over `.urlSession`, plus the cross-origin header stripping shared by
/// both `.follow` and `.strategy`; see the doc comment on `TaskDelegate.urlSession(_:task:
/// willPerformHTTPRedirection:newRequest:completionHandler:)`.
struct InternalsURLSessionClientRedirectStrategyTests {

    @Test
    func execute_whenRedirectCrossOrigin_stripsSensitiveHeadersBeforeStrategySees() async throws {
        // Given: two different LocalServer ports count as two different origins.
        let origin = try await LocalServer(.standard)
        let destination = try await LocalServer(
            .init(host: "localhost", port: 8891, option: .none)
        )

        let originPath = "/" + UUID().uuidString
        let destinationPath = "/" + UUID().uuidString
        let output = "Cross-origin redirect!"

        origin.cleanup(at: originPath)
        destination.cleanup(at: destinationPath)

        origin.insert(
            LocalServer.ResponseConfiguration(
                status: .found,
                headers: ["Location": "https://\(destination.baseURL)\(destinationPath)"],
                data: Data()
            ),
            at: originPath
        )
        destination.insert(
            try LocalServer.ResponseConfiguration(jsonObject: output),
            at: destinationPath
        )

        defer {
            origin.cleanup(at: originPath)
            destination.cleanup(at: destinationPath)
        }

        let capturedContext = CapturedContext()

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(
                RecordingRedirectStrategy(capturedContext: capturedContext)
            )
        )

        var request = URLRequest(url: try #require(URL(string: "https://\(origin.baseURL)\(originPath)")))
        request.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
        request.setValue("session=abc", forHTTPHeaderField: "Cookie")

        // When
        let result = try await client.execute(
            request: request,
            delegate: AcceptAnyServerTrustDelegate()
        )

        // Then: the redirect went through to the cross-origin destination...
        #expect(result.head.status.code == 200)
        let decoded = try JSONDecoder().decode(HTTPResult<String>.self, from: result.body)
        #expect(decoded.response == output)

        // ...but the strategy never saw the sensitive headers for the candidate request.
        let headers = try #require(capturedContext.context).redirectRequest.headers
        #expect(!headers.contains(name: "Authorization"))
        #expect(!headers.contains(name: "Cookie"))
    }

    /// - Note: Asserts on `Cookie` and a plain custom header. `Authorization` and
    /// `Proxy-Authorization`, which `URLSession` takes off every redirect on its own, are put back
    /// for a redirect within the origin and are checked on the wire in `RedirectExecutorParityTests`.
    @Test
    func execute_whenRedirectSameOrigin_preservesHeaders() async throws {
        // Given: both hops on the same LocalServer, so same origin.
        let localServer = try await LocalServer(.standard)
        let originPath = "/" + UUID().uuidString
        let destinationPath = "/" + UUID().uuidString

        localServer.cleanup(at: originPath)
        localServer.cleanup(at: destinationPath)

        localServer.insert(
            LocalServer.ResponseConfiguration(
                status: .found,
                headers: ["Location": destinationPath],
                data: Data()
            ),
            at: originPath
        )
        localServer.insert(
            try LocalServer.ResponseConfiguration(jsonObject: "Same origin!"),
            at: destinationPath
        )

        defer {
            localServer.cleanup(at: originPath)
            localServer.cleanup(at: destinationPath)
        }

        let capturedContext = CapturedContext()

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(
                RecordingRedirectStrategy(capturedContext: capturedContext)
            )
        )

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(originPath)")))
        request.setValue("session=abc", forHTTPHeaderField: "Cookie")
        request.setValue("hello", forHTTPHeaderField: "X-Custom-Header")

        // When
        _ = try await client.execute(
            request: request,
            delegate: AcceptAnyServerTrustDelegate()
        )

        // Then
        let headers = try #require(capturedContext.context).redirectRequest.headers
        #expect(headers.first(name: "Cookie") == "session=abc")
        #expect(headers.first(name: "X-Custom-Header") == "hello")
    }

    @Test
    func execute_whenStrategyReturnsDoNotFollow_returnsRedirectResponseWithoutFollowing() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let origin = "/" + UUID().uuidString
        let destination = "/" + UUID().uuidString

        localServer.cleanup(at: origin)
        localServer.cleanup(at: destination)

        localServer.insert(
            LocalServer.ResponseConfiguration(status: .found, headers: ["Location": destination], data: Data()),
            at: origin
        )

        defer {
            localServer.cleanup(at: origin)
            localServer.cleanup(at: destination)
        }

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(DoNotFollowRedirectStrategy())
        )

        let url = try #require(URL(string: "https://\(localServer.baseURL)\(origin)"))

        // When
        let result = try await client.execute(
            request: URLRequest(url: url),
            delegate: AcceptAnyServerTrustDelegate()
        )

        // Then: the redirect response itself, not the destination.
        #expect(result.head.status.code == 302)
        #expect(result.head.headerValues(named: "Location").first == destination)
    }

    @Test
    func execute_whenStrategyThrows_propagatesAsRedirectError() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let origin = "/" + UUID().uuidString
        let destination = "/" + UUID().uuidString

        localServer.cleanup(at: origin)
        localServer.cleanup(at: destination)

        localServer.insert(
            LocalServer.ResponseConfiguration(status: .found, headers: ["Location": destination], data: Data()),
            at: origin
        )

        defer {
            localServer.cleanup(at: origin)
            localServer.cleanup(at: destination)
        }

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(ThrowingRedirectStrategy())
        )

        let url = try #require(URL(string: "https://\(localServer.baseURL)\(origin)"))

        // When
        do {
            _ = try await client.execute(
                request: URLRequest(url: url),
                delegate: AcceptAnyServerTrustDelegate()
            )
            Issue.record("Not expecting success")
        } catch is ThrowingRedirectStrategy.SomeError {
            // Then: expected
        }
    }

    /// The NIO executor validates the headers of every request it sends, a redirected one
    /// included, so a header a strategy answers with is refused there. It is refused here too,
    /// instead of reaching the server.
    @Test
    func execute_whenStrategyFollowsWithAnInvalidHeader_failsInsteadOfSendingIt() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let origin = "/" + UUID().uuidString
        let destination = "/" + UUID().uuidString

        localServer.cleanup(at: origin)
        localServer.cleanup(at: destination)

        localServer.insert(
            LocalServer.ResponseConfiguration(status: .found, headers: ["Location": destination], data: Data()),
            at: origin
        )
        localServer.insert(try LocalServer.ResponseConfiguration(jsonObject: "reached"), at: destination)

        defer {
            localServer.cleanup(at: origin)
            localServer.cleanup(at: destination)
        }

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(InvalidHeaderRedirectStrategy())
        )

        let url = try #require(URL(string: "https://\(localServer.baseURL)\(origin)"))

        // When / Then
        await #expect(throws: (any Error).self) {
            _ = try await client.execute(
                request: URLRequest(url: url),
                delegate: AcceptAnyServerTrustDelegate()
            )
        }
    }

    /// A strategy that answers `.follow` with a URL that doesn't parse fails the request on
    /// `.urlSession`, as it does on the NIO executor, instead of following the server's own
    /// `Location`.
    @Test
    func execute_whenStrategyFollowsAnInvalidURL_failsInsteadOfFollowingTheLocation() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let origin = "/" + UUID().uuidString
        let destination = "/" + UUID().uuidString

        localServer.cleanup(at: origin)
        localServer.cleanup(at: destination)

        localServer.insert(
            LocalServer.ResponseConfiguration(status: .found, headers: ["Location": destination], data: Data()),
            at: origin
        )
        localServer.insert(try LocalServer.ResponseConfiguration(jsonObject: "reached"), at: destination)

        defer {
            localServer.cleanup(at: origin)
            localServer.cleanup(at: destination)
        }

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            redirectConfiguration: .strategy(InvalidURLRedirectStrategy())
        )

        let url = try #require(URL(string: "https://\(localServer.baseURL)\(origin)"))

        // When
        do {
            _ = try await client.execute(
                request: URLRequest(url: url),
                delegate: AcceptAnyServerTrustDelegate()
            )
            Issue.record("Not expecting success")
        } catch let error as Internals.RedirectError {
            // Then
            #expect(error.reason == .invalidURL(""))
        }
    }
}

// MARK: - Test doubles

/// Synchronous by design: `Internals.RedirectStrategy.redirectDecision(for:)` isn't `async`, so
/// capturing what it saw for later assertions must not go through anything that would let the
/// test read it before the callback (called from URLSession's own delegate queue) has finished.
private final class CapturedContext: Sendable {

    private let box = LockedValueBox<Internals.RedirectContext?>(nil)

    var context: Internals.RedirectContext? {
        box.withLockedValue { $0 }
    }

    func record(_ context: Internals.RedirectContext) {
        box.withLockedValue { $0 = context }
    }
}

private struct RecordingRedirectStrategy: Internals.RedirectStrategy {

    let capturedContext: CapturedContext

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        capturedContext.record(context)
        return .follow(context.redirectRequest)
    }
}

/// `applyingRedirectDecision(_:)` alone: the method of a strategy's decision reaches the request
/// line as it is, so one that is not a token is refused, as `.nio` does.
struct InternalsURLSessionClientRedirectMethodTests {

    @Test(arguments: ["GET / HTTP/1.1\r\nX: y\r\n\r\nPOST", "GE T", ""])
    func applyingRedirectDecision_whenMethodIsNotAToken_throws(_ method: String) {
        let redirect = Internals.RedirectRequest(
            url: "https://example.com/next",
            method: method,
            headers: Internals.HTTPHeaders(),
            hasBody: false
        )

        #expect(throws: Internals.InvalidMethodError.self) {
            try URLRequest(url: URL(string: "https://example.com")!).applyingRedirectDecision(redirect)
        }
    }

    @Test
    func applyingRedirectDecision_whenMethodIsAToken_keepsIt() throws {
        let redirect = Internals.RedirectRequest(
            url: "https://example.com/next",
            method: "GET",
            headers: Internals.HTTPHeaders(),
            hasBody: false
        )

        let request = try URLRequest(url: URL(string: "https://example.com")!).applyingRedirectDecision(redirect)

        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://example.com/next")
    }

    /// Two `Cookie` lines are joined the way a cookie header is written (`; `), not with the comma
    /// of every other field: `a=1, b=2` is one cookie named `a`.
    @Test
    func applyingRedirectDecision_whenCookieIsRepeated_joinsThePairsWithASemicolon() throws {
        let redirect = Internals.RedirectRequest(
            url: "https://example.com/next",
            method: "GET",
            headers: Internals.HTTPHeaders([("Cookie", "a=1"), ("Accept", "*/*"), ("cookie", "b=2")]),
            hasBody: false
        )

        let request = try URLRequest(url: URL(string: "https://example.com")!).applyingRedirectDecision(redirect)

        #expect(request.value(forHTTPHeaderField: "Cookie") == "a=1; b=2")
        #expect(request.value(forHTTPHeaderField: "Accept") == "*/*")
    }

    /// A field the strategy answered with on two lines reaches the request with both of them, as it
    /// does on `.nio`: `setValue` kept only the last.
    @Test
    func applyingRedirectDecision_whenAHeaderIsRepeated_keepsEveryValue() throws {
        let redirect = Internals.RedirectRequest(
            url: "https://example.com/next",
            method: "GET",
            headers: Internals.HTTPHeaders([
                ("Accept", "application/json"),
                ("X-Custom", "one"),
                ("accept", "text/plain;q=0.5"),
                ("X-Custom", "two"),
                ("X-Single", "only"),
            ]),
            hasBody: false
        )

        // What the candidate had is replaced by the answer, not added to it
        var candidate = URLRequest(url: URL(string: "https://example.com")!)
        candidate.setValue("text/html", forHTTPHeaderField: "Accept")
        candidate.setValue("one", forHTTPHeaderField: "X-Custom")
        candidate.setValue("dropped", forHTTPHeaderField: "X-Dropped")

        let request = try candidate.applyingRedirectDecision(redirect)

        #expect(request.value(forHTTPHeaderField: "X-Dropped") == nil)

        // Joined with a comma, with or without a space after it: how Foundation writes it is its own.
        func lines(_ name: String) -> [String] {
            (request.value(forHTTPHeaderField: name) ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }

        #expect(lines("Accept") == ["application/json", "text/plain;q=0.5"])
        #expect(lines("X-Custom") == ["one", "two"])
        #expect(lines("X-Single") == ["only"])
    }
}

private struct DoNotFollowRedirectStrategy: Internals.RedirectStrategy {

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        .doNotFollow
    }
}

private struct InvalidURLRedirectStrategy: Internals.RedirectStrategy {

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        var request = context.redirectRequest
        request.url = ""
        return .follow(request)
    }
}

private struct InvalidHeaderRedirectStrategy: Internals.RedirectStrategy {

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        var request = context.redirectRequest
        request.headers.add(name: "X-A: injected", value: "v")
        return .follow(request)
    }
}

private struct ThrowingRedirectStrategy: Internals.RedirectStrategy {

    struct SomeError: Error {}

    func redirectDecision(for context: Internals.RedirectContext) throws -> Internals.RedirectDecision {
        throw SomeError()
    }
}

/// Test-only stand-in for the real client's own TLS challenge handling (see the identical
/// delegate in `InternalsURLSessionClientRedirectTests`/`InternalsURLSessionClientTests` for why
/// this exists at all): `LocalServer` is always TLS-terminated with a throwaway self-signed
/// certificate, on every hop of a redirect chain, not only the first request.
private final class AcceptAnyServerTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let serverTrust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: serverTrust))
    }
}

#endif
