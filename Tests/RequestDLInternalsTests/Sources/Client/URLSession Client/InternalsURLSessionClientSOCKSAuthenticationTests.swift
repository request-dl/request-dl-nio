//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(Darwin) && canImport(NIOCore)

import Foundation
import Security

/// SOCKS5 username/password (RFC 1929) under `.urlSession`, through
/// `connectionProxyDictionary`'s `SOCKSUser`/`SOCKSPassword`: whether `URLSession` really
/// authenticates, shown against `LocalSOCKSProxy` (a real server that demands the credentials and
/// records the bytes it received), with negative controls (a wrong password fails, a proxy that
/// demands credentials refuses a client with none).
///
/// **Findings these tests pin down** (macOS; the keys are CFNetwork's, shared by every Apple
/// platform, but only macOS was run here):
/// - with the keys, `URLSession`'s greeting offers `00 02` (no authentication, or user/password) and
///   it then sends RFC 1929's sub-negotiation with the exact UTF-8 bytes; without them the greeting
///   offers `00` only;
/// - a wrong password fails the request at once with `NSPOSIXErrorDomain` 80 (`EAUTH`);
/// - an empty password and non-ASCII credentials work;
/// - a proxy that does not ask for authentication is used without the credentials;
/// - **CFNetwork cuts a username or a password at 254 bytes**, one short of RFC 1929's 255, so
///   255-byte credentials arrive damaged and are rejected. That is why
///   `Internals.ExecutorIncompatibilityReason.proxySOCKSCredentialsTooLongUnderURLSession` keeps
///   such a session off `.urlSession`.
///
/// The destination is not loopback, because macOS does not send loopback through a configured
/// proxy (see `InternalsURLSessionClientSOCKSProxyTests`); `LocalSOCKSProxy` is given a `redirect`
/// to the local server and dials that for whatever name the client asked for, so a real HTTPS
/// exchange completes through the tunnel.
struct InternalsURLSessionClientSOCKSAuthenticationTests {

    // MARK: - Private types

    private static let destinationName = "socks-auth.example"

    /// Where `LocalSOCKSProxy` sends whatever it is asked to connect to: the local server `fetch`
    /// makes its requests to, whatever port that one is on.
    private static func localServerAddress() async throws -> LocalSOCKSProxy.Destination {
        let address = try await LocalServer(.standard).address
        return .init(host: address.host, port: address.port)
    }

    private struct Outcome {
        let body: Data?
        let error: (any Error)?
        let elapsed: TimeInterval
    }

    // MARK: - Private methods

    /// One HTTPS GET to `destinationName` through a SOCKS proxy at `proxy`, with `authorization`
    /// configured on the client.
    private func fetch(
        through proxy: LocalSOCKSProxy,
        authorization: Internals.Proxy.Authorization?
    ) async throws -> Outcome {
        RunnerStall.watch()

        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        localServer.cleanup(at: uri)
        localServer.insert(try LocalServer.ResponseConfiguration(jsonObject: "Hello Through SOCKS"), at: uri)
        defer { localServer.cleanup(at: uri) }

        let client = try Internals.URLSessionClient(
            configuration: .ephemeral,
            proxy: Internals.Proxy(host: proxy.host, port: proxy.port, connection: .socks, authorization: authorization)
        )

        let url = try #require(URL(string: "https://\(Self.destinationName)\(uri)"))
        let start = Date()

        do {
            let result = try await client.execute(
                request: URLRequest(url: url),
                delegate: AcceptAnyServerTrustDelegate()
            )

            return Outcome(body: result.body, error: nil, elapsed: Date().timeIntervalSince(start))
        } catch {
            return Outcome(body: nil, error: error, elapsed: Date().timeIntervalSince(start))
        }
    }

    private func assertDelivered(_ outcome: Outcome) throws {
        #expect(outcome.error == nil)
        let body = try #require(outcome.body)
        #expect(try JSONDecoder().decode(HTTPResult<String>.self, from: body).response == "Hello Through SOCKS")
    }

    // MARK: - Success

    @Test
    func urlSession_whenCredentialsMatch_authenticatesAndCarriesTraffic() async throws {
        // Given
        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: "user", password: "pass"),
            redirect: try await Self.localServerAddress()
        )

        // When
        let outcome = try await fetch(through: proxy, authorization: .socks(username: "user", password: "pass"))
        try await proxy.shutdown()

        // Then: it went through the proxy, which was asked for the name, not for loopback...
        try assertDelivered(outcome)
        // (`.first`/`>= 1`, not exact counts: URLSession may legitimately open another connection.)
        #expect(proxy.observations.requestedDestinations.allSatisfy { $0.host == Self.destinationName })
        #expect(proxy.connectAttempts.count >= 1)
        // ...offering user/password next to no authentication, and sent the exact bytes.
        #expect(proxy.observations.greetings.first == [0x05, 0x02, 0x00, 0x02])
        #expect(
            proxy.observations.authenticationAttempts.first
                == .init(username: Array("user".utf8), password: Array("pass".utf8), accepted: true)
        )
    }

    @Test
    func urlSession_whenPasswordIsEmpty_authenticates() async throws {
        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: "user", password: ""),
            redirect: try await Self.localServerAddress()
        )

        let outcome = try await fetch(through: proxy, authorization: .socks(username: "user", password: ""))
        try await proxy.shutdown()

        try assertDelivered(outcome)
        #expect(
            proxy.observations.authenticationAttempts.first
                == .init(username: Array("user".utf8), password: [], accepted: true)
        )
    }

    @Test
    func urlSession_whenCredentialsAreNotASCII_sendsThemAsUTF8() async throws {
        let username = "usér😀"
        let password = "pässwörd:@%"

        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: username, password: password),
            redirect: try await Self.localServerAddress()
        )

        let outcome = try await fetch(through: proxy, authorization: .socks(username: username, password: password))
        try await proxy.shutdown()

        try assertDelivered(outcome)
        #expect(
            proxy.observations.authenticationAttempts.first
                == .init(username: Array(username.utf8), password: Array(password.utf8), accepted: true)
        )
    }

    @Test
    func urlSession_whenCredentialsAre254Bytes_authenticates() async throws {
        let username = String(repeating: "u", count: 254)
        let password = String(repeating: "p", count: 254)

        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: username, password: password),
            redirect: try await Self.localServerAddress()
        )

        let outcome = try await fetch(through: proxy, authorization: .socks(username: username, password: password))
        try await proxy.shutdown()

        try assertDelivered(outcome)
        #expect(proxy.observations.authenticationAttempts.first?.accepted == true)
    }

    /// RFC 1929 allows 255, `URLSession` sends 254 (measured), and the proxy, which has the real
    /// 255-byte credentials, rejects what it receives. The reason this configuration is kept off
    /// `.urlSession` (`urlSessionIncompatibilityReasons()`), and this test is the evidence for it:
    /// if an OS release stops cutting the credentials, it fails, and the reason can go.
    @Test
    func urlSession_whenCredentialsAre255Bytes_cfNetworkCutsThemAndTheProxyRejects() async throws {
        let username = String(repeating: "u", count: 255)
        let password = String(repeating: "p", count: 255)

        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: username, password: password),
            redirect: try await Self.localServerAddress()
        )

        let outcome = try await fetch(through: proxy, authorization: .socks(username: username, password: password))
        try await proxy.shutdown()

        // Pins how CFNetwork behaves today. If an OS stops cutting the credentials these fail,
        // which `withKnownIssue(isIntermittent:)` turns into a visible known issue rather than a
        // red build for unrelated work: read it as "the 254-byte limit moved on this OS", and then
        // drop `proxySOCKSCredentialsTooLongUnderURLSession` (or make it version-dependent).
        withKnownIssue(
            "CFNetwork no longer cuts SOCKS5 credentials at 254 bytes: re-measure, then revisit proxySOCKSCredentialsTooLongUnderURLSession",
            isIntermittent: true
        ) {
            #expect(outcome.error != nil)
            #expect(proxy.observations.authenticationAttempts.first?.username.count == 254)
            #expect(proxy.observations.authenticationAttempts.first?.password.count == 254)
            #expect(proxy.observations.authenticationAttempts.first?.accepted == false)
        }
    }

    @Test
    func urlSession_whenProxyDoesNotRequireAuthentication_credentialsAreNotSent() async throws {
        let proxy = try await LocalSOCKSProxy.start(redirect: try await Self.localServerAddress())

        let outcome = try await fetch(through: proxy, authorization: .socks(username: "user", password: "pass"))
        try await proxy.shutdown()

        try assertDelivered(outcome)
        #expect(proxy.observations.greetings.first == [0x05, 0x02, 0x00, 0x02])
        #expect(proxy.observations.authenticationAttempts.isEmpty)
    }

    // MARK: - Failure

    @Test
    func urlSession_whenPasswordIsWrong_failsPromptlyWithoutReachingTheDestination() async throws {
        // Given
        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: "user", password: "pass"),
            redirect: try await Self.localServerAddress()
        )

        // When
        let outcome = try await fetch(through: proxy, authorization: .socks(username: "user", password: "WRONG"))
        try await Task.sleep(nanoseconds: 300_000_000)
        try await proxy.shutdown()

        // Then: the negative control of the tests above.
        let error = try #require(outcome.error)
        RunnerStall.expect(outcome.elapsed, isWithin: 60, "A wrong password")
        // What the caller gets is this package's own error, the same as under the NIO executors,
        // with the error CFNetwork reported as its cause.
        let rejection = try #require(error as? Internals.SOCKSAuthenticationRejectedError)
        // `EAUTH` is what CFNetwork reports today, not a contract: if an OS changes it, it shows
        // as a known issue, the mapping above stops recognising it, and the documentation on
        // `Proxy` needs an update.
        withKnownIssue(
            "URLSession no longer reports a rejected SOCKS5 password as NSPOSIXErrorDomain 80 (EAUTH): update the error documented on Proxy",
            isIntermittent: true
        ) {
            #expect((rejection.underlying as NSError).domain == NSPOSIXErrorDomain)
            #expect((rejection.underlying as NSError).code == Int(EAUTH))
        }
        #expect(!String(describing: error).contains("WRONG"))
        #expect(proxy.observations.authenticationAttempts.count == 1)
        #expect(proxy.observations.authenticationAttempts.first?.accepted == false)
        #expect(proxy.connectAttempts.count == 0)
    }

    @Test
    func urlSession_whenProxyRequiresCredentialsAndNoneAreConfigured_fails() async throws {
        let proxy = try await LocalSOCKSProxy.start(
            credentials: .init(username: "user", password: "pass"),
            redirect: try await Self.localServerAddress()
        )

        let outcome = try await fetch(through: proxy, authorization: nil)
        try await proxy.shutdown()

        #expect(outcome.error != nil)
        RunnerStall.expect(outcome.elapsed, isWithin: 60, "A request with no credentials")
        // Without the keys the greeting offers no authentication only.
        #expect(proxy.observations.greetings.first == [0x05, 0x01, 0x00])
        #expect(proxy.observations.authenticationAttempts.isEmpty)
        #expect(proxy.connectAttempts.count == 0)
    }

    // MARK: - Configuration

    @Test(arguments: [
        Internals.Proxy.Authorization.basic(username: "u", password: "p"),
        .basicRawCredentials("dTpw"),
        .bearer(tokens: "t"),
        .socks(username: "", password: "p"),
        .socks(username: "u", password: String(repeating: "p", count: 256)),
    ])
    func urlSession_whenAuthorizationDoesNotFitASOCKSProxy_throwsInsteadOfDroppingIt(
        _ authorization: Internals.Proxy.Authorization
    ) {
        #expect(throws: Internals.Proxy.Authorization.Mismatch.self) {
            _ = try Internals.URLSessionClient(
                configuration: .ephemeral,
                proxy: Internals.Proxy(host: "127.0.0.1", port: 1, connection: .socks, authorization: authorization)
            )
        }
    }
}

/// Test-only stand-in for the real client's own TLS challenge handling; see the identical
/// delegate in the other `Internals.URLSessionClient` test files for why this exists at all:
/// `LocalServer` is always TLS-terminated with a throwaway self-signed certificate.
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
