//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals

#if canImport(Darwin) && canImport(CFNetwork)

import CFNetwork
import Foundation

/// `Internals.SystemProxyResolver.firstResolution(in:)`/`firstUsableProxy(in:)` against synthetic
/// CFNetwork proxy-list dictionaries: the same shape `CFNetworkCopyProxiesForURL` and a PAC
/// script's own evaluated result both use, exercised directly here instead of through either of
/// those (both depend on state, either system settings or a real script fetch, that this suite
/// doesn't control).
struct InternalsSystemProxyResolverTests {

    @Test
    func firstResolution_whenEmpty_isNil() async throws {
        // Given / When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: [])

        // Then
        #expect(resolution == nil)
    }

    @Test
    func firstResolution_whenNoneEntry_isDirect() async throws {
        // Given
        let proxies = [[kCFProxyTypeKey as String: kCFProxyTypeNone]]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .direct)
    }

    @Test
    func firstResolution_whenNoneEntryPrecedesAnHTTPEntry_stopsAtDirect() async throws {
        // Given: later entries are fallbacks for a failed proxy, not alternatives to try
        // instead of an explicit direct connection.
        let proxies: [[String: Any]] = [
            [kCFProxyTypeKey as String: kCFProxyTypeNone],
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "127.0.0.1",
                kCFProxyPortNumberKey as String: 8_080,
            ],
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .direct)
    }

    @Test(arguments: [kCFProxyTypeHTTP as String, kCFProxyTypeHTTPS as String])
    func firstResolution_whenHTTPOrHTTPSEntry_resolvesHTTPProxy(_ type: String) async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: type,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: 3_128,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }
        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.port == 3_128)
        #expect(proxy.connectionProtocol == .http)
    }

    @Test
    func firstResolution_whenSOCKSEntry_resolvesSOCKSProxy() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeSOCKS,
                kCFProxyHostNameKey as String: "127.0.0.1",
                kCFProxyPortNumberKey as String: 1_080,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }
        #expect(proxy.port == 1_080)
        #expect(proxy.connectionProtocol == .socks)
    }

    @Test
    func firstResolution_whenSOCKSEntryCarriesCredentials_includesSOCKSAuthorization() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeSOCKS,
                kCFProxyHostNameKey as String: "127.0.0.1",
                kCFProxyPortNumberKey as String: 1_080,
                kCFProxyUsernameKey as String: "user",
                kCFProxyPasswordKey as String: "secret",
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }
        #expect(proxy.authorization == .socks(username: "user", password: "secret"))
    }

    @Test
    func firstResolution_whenEntryCarriesCredentials_includesBasicAuthorization() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: 8_080,
                kCFProxyUsernameKey as String: "user",
                kCFProxyPasswordKey as String: "pass",
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }
        #expect(proxy.authorization == .basic(username: "user", password: "pass"))
    }

    @Test
    func firstResolution_whenEntryMissingHostOrPort_skipsToNextEntry() async throws {
        // Given: an HTTP entry missing its port is unusable and skipped, falling through to
        // the SOCKS entry after it.
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
            ],
            [
                kCFProxyTypeKey as String: kCFProxyTypeSOCKS,
                kCFProxyHostNameKey as String: "127.0.0.1",
                kCFProxyPortNumberKey as String: 1_080,
            ],
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }
        #expect(proxy.connectionProtocol == .socks)
    }

    @Test
    func firstResolution_whenAutoConfigurationURLEntry_surfacesTheScriptURL() async throws {
        // Given
        let scriptURL = try #require(URL(string: "https://example.com/proxy.pac"))
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL,
                kCFProxyAutoConfigurationURLKey as String: scriptURL,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .autoConfiguration(scriptURL))
    }

    // MARK: - What a list that names nothing usable comes to

    @Test
    func firstResolution_whenEveryEntryIsOfATypeItDoesNotKnow_isUnusableAndNotDirect() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: "SomethingNew",
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: 8_080,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .unusable(Internals.SystemProxyResolver.noUsableProxyDetails))
    }

    /// CFNetwork answers a PAC script's `HTTPS`, `SOCKS5`, `SOCKS4` and unknown tokens with an
    /// empty list, which is not the same as `DIRECT` (`[kCFProxyTypeNone]`).
    @Test
    func scriptAnswer_whenTheListIsEmpty_isAFailureAndNotDirect() async throws {
        // When / Then
        let error = #expect(throws: Internals.PACEvaluator.Error.self) {
            try Internals.SystemProxyResolver.scriptAnswer(in: [])
        }

        guard case .executionFailed(let details)? = error else {
            Issue.record("Expected executionFailed, got \(String(describing: error))")
            return
        }

        #expect(details == "the script named no proxy this system understands")
    }

    @Test
    func scriptAnswer_whenTheEntriesAreAllUnusable_isAFailureAndNotDirect() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
            ]
        ]

        // When / Then
        #expect(throws: Internals.PACEvaluator.Error.self) {
            try Internals.SystemProxyResolver.scriptAnswer(in: proxies)
        }
    }

    @Test
    func scriptAnswer_whenAnUnusableEntryIsFollowedByDirect_isDirect() async throws {
        // Given: `SOCKS5 a:1080; DIRECT`, which CFNetwork gives as `[kCFProxyTypeNone]`, and a
        // list where the entry it keeps comes second.
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: 99_999,
            ],
            [kCFProxyTypeKey as String: kCFProxyTypeNone],
        ]

        // When / Then
        #expect(try Internals.SystemProxyResolver.scriptAnswer(in: proxies) == nil)
    }

    @Test
    func scriptAnswer_whenAutoConfigurationURLEntry_isAFailure() async throws {
        // Given: CFNetwork guarantees an evaluated PAC result never contains an auto-configuration
        // entry, so one is not an answer, and not "direct" either.
        let scriptURL = try #require(URL(string: "https://example.com/proxy.pac"))
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL,
                kCFProxyAutoConfigurationURLKey as String: scriptURL,
            ]
        ]

        // When / Then
        #expect(throws: Internals.PACEvaluator.Error.self) {
            try Internals.SystemProxyResolver.scriptAnswer(in: proxies)
        }
    }

    @Test
    func scriptAnswer_whenDirect_isNil() async throws {
        // Given / When / Then
        #expect(
            try Internals.SystemProxyResolver.scriptAnswer(
                in: [[kCFProxyTypeKey as String: kCFProxyTypeNone]]
            ) == nil
        )
    }

    @Test
    func scriptAnswer_whenProxyEntry_returnsIt() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: 8_080,
            ]
        ]

        // When
        let proxy = try Internals.SystemProxyResolver.scriptAnswer(in: proxies)

        // Then
        #expect(proxy?.host == "proxy.example.com")
    }

    /// An inline script is what the settings ask for, and this package cannot evaluate it. The
    /// entry after it (CFNetwork adds `kCFProxyTypeNone`) is not the script's answer.
    @Test
    func firstResolution_whenAnInlineScriptComesFirst_isUnusableAndNotTheDirectAfterIt() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationJavaScript],
            [kCFProxyTypeKey as String: kCFProxyTypeNone],
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .unusable(Internals.SystemProxyResolver.inlineScriptDetails))
    }

    // MARK: - Ports

    @Test(arguments: [0, -1, 65_536, 99_999, 1_000_000])
    func firstResolution_whenThePortCannotBeConnectedTo_skipsTheEntry(_ port: Int) async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: port,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .unusable(Internals.SystemProxyResolver.noUsableProxyDetails))
    }

    @Test(arguments: [1, 8_080, 65_535])
    func firstResolution_whenThePortIsInRange_keepsTheEntry(_ port: Int) async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeSOCKS,
                kCFProxyHostNameKey as String: "proxy.example.com",
                kCFProxyPortNumberKey as String: port,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        guard case .proxy(let proxy) = resolution else {
            Issue.record("Expected .proxy, got \(String(describing: resolution))")
            return
        }

        #expect(proxy.port == port)
    }

    @Test
    func firstResolution_whenTheHostIsEmpty_skipsTheEntry() async throws {
        // Given
        let proxies: [[String: Any]] = [
            [
                kCFProxyTypeKey as String: kCFProxyTypeHTTP,
                kCFProxyHostNameKey as String: "",
                kCFProxyPortNumberKey as String: 8_080,
            ]
        ]

        // When
        let resolution = Internals.SystemProxyResolver.firstResolution(in: proxies)

        // Then
        #expect(resolution == .unusable(Internals.SystemProxyResolver.noUsableProxyDetails))
    }
}

#endif
