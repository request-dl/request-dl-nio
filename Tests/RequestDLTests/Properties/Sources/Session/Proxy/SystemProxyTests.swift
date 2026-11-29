//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.UUID
#endif

struct SystemProxyTests {

    @Test
    func systemProxy_resolvesAgainstEnvironment() async throws {
        // Given / When
        let resolved = try await resolve(
            TestProperty {
                SystemProxy()
            }
        )

        // Then
        // No assertion on the resolved host/port: the system/environment proxy is
        // whatever the CI machine happens to have configured, which is out of this
        // test's control. Reaching here without throwing confirms the property wired
        // `resolvesSystemProxy` through to proxy resolution.
        _ = resolved.session.configuration.proxy
    }

    /// The machine a test runs on has no system proxy (and a CI runner almost never does), so what
    /// the system answers is stood in for: a build asked to resolve it gets the proxy, and one that
    /// is not asked never goes looking.
    @Test
    func systemProxy_whenTheBuildResolvesIt_usesWhatTheSystemAnswers() async throws {
        // Given
        let asked = LockedValueBox(0)

        // When
        let resolved = try await SystemProxyLookup.$resolver.withValue(Self.systemAnswers(with: asked)) {
            try await resolve(TestProperty { SystemProxy() })
        }

        // Then
        #expect(resolved.session.configuration.proxy?.host == "system-proxy.example.test")
        #expect(asked.withLockedValue { $0 } == 1)
    }

    /// What `BackgroundDownloadTask` does: the system's own process applies the system's settings,
    /// so a `SystemProxy` is not looked up (no PAC script is fetched for it), and the session has no
    /// proxy of its own for the task to refuse, on any network.
    @Test
    func systemProxy_whenTheBuildDoesNotResolveIt_neverAsksTheSystem() async throws {
        // Given
        let asked = LockedValueBox(0)

        // When
        let resolved = try await SystemProxyLookup.$resolver.withValue(Self.systemAnswers(with: asked)) {
            try await Resolve(
                root: TestProperty {
                    SystemProxy(onPACFailure: .fail)
                },
                environment: .init(),
                resolvesSystemProxy: false
            ).build()
        }

        // Then
        #expect(resolved.session.configuration.proxy == nil)
        #expect(asked.withLockedValue { $0 } == 0)
    }

    /// The same build still sees an explicit `Proxy`, which is what the task refuses.
    @Test
    func systemProxy_whenTheBuildDoesNotResolveIt_stillCarriesAnExplicitProxy() async throws {
        // Given / When
        let resolved = try await Resolve(
            root: TestProperty {
                Proxy(host: "proxy.example.com", port: 8_080, connection: .http)
                SystemProxy()
            },
            environment: .init(),
            resolvesSystemProxy: false
        ).build()

        // Then
        #expect(resolved.session.configuration.proxy?.host == "proxy.example.com")
    }

    private static func systemAnswers(with asked: LockedValueBox<Int>) -> SystemProxyLookup.Resolver {
        { _, _, _ in
            asked.withLockedValue { $0 += 1 }

            return Internals.Proxy(
                host: "system-proxy.example.test",
                port: 3_128,
                connection: .http,
                authorization: nil
            )
        }
    }

    // MARK: - What is done with the system's answer

    /// The environment variables are only read off Apple platforms, so the lookup is handed in: this
    /// is what a request on Linux, Windows or Android does with `https_proxy=https://...`, run on
    /// any platform.
    @Test
    func systemProxy_whenTheSchemeOfTheProxyIsRefused_throwsThePublicError() async throws {
        let error = await #expect(throws: UnsupportedProxySchemeError.self) {
            try await Self.resolving(
                SystemProxy(),
                answering: { _, _, _ in
                    throw Internals.UnsupportedProxySchemeError(variable: "https_proxy", scheme: "https")
                }
            )
        }

        #expect(error?.variable == "https_proxy")
        #expect(error?.scheme == "https")
    }

    @Test
    func systemProxy_whenThePACScriptCannotBeAsked_stillThrowsItsOwnError() async throws {
        let error = await #expect(throws: ProxyAutoConfigurationError.self) {
            try await Self.resolving(
                SystemProxy(onPACFailure: .fail),
                answering: { _, _, _ in
                    throw Internals.PACEvaluationFailure(reason: .timedOut)
                }
            )
        }

        #expect(error?.reason == .timedOut)
    }

    @Test
    func systemProxy_putsTheLookupsAnswerInTheConfiguration() async throws {
        let resolved = try await Self.resolving(
            SystemProxy(),
            answering: { _, _, _ in
                Internals.Proxy(host: "proxy.example", port: 3_128, connection: .http, authorization: nil)
            }
        )

        #expect(resolved.session.configuration.proxy?.host == "proxy.example")
        #expect(resolved.session.configuration.proxy?.port == 3_128)
    }

    /// An explicit `Proxy` is never asked about, so a refused scheme in the environment cannot fail it.
    @Test
    func systemProxy_whenExplicitProxyDeclared_theLookupIsNeverAsked() async throws {
        let resolved = try await Self.resolving(
            PropertyGroup {
                Proxy(host: "explicit.example", port: 1_090, connection: .http)
                SystemProxy()
            },
            answering: { _, _, _ in
                throw Internals.UnsupportedProxySchemeError(variable: "https_proxy", scheme: "https")
            }
        )

        #expect(resolved.session.configuration.proxy?.host == "explicit.example")
    }

    /// Resolves `content` against a stand-in for what the system answers.
    private static func resolving<Content: Property>(
        _ content: Content,
        answering resolver: @escaping SystemProxyLookup.Resolver
    ) async throws -> Resolved {
        let root = TestProperty(content)

        return try await SystemProxyLookup.$resolver.withValue(resolver) {
            try await resolve(root)
        }
    }

    @Test
    func systemProxy_whenExplicitProxyDeclared_explicitWins() async throws {
        // Given
        let host = UUID().uuidString
        let port = 1_090

        // When
        let resolved = try await resolve(
            TestProperty {
                Proxy(host: host, port: port, connection: .http)
                SystemProxy()
            }
        )

        // Then
        #expect(resolved.session.configuration.proxy?.host == host)
        #expect(resolved.session.configuration.proxy?.port == port)
    }

    @Test(arguments: [
        SystemProxy.PACFailurePolicy.direct, .fail, .lastKnown(orElse: .direct), .lastKnown(orElse: .fail),
    ])
    func systemProxy_carriesItsPolicyToTheBuild(_ policy: SystemProxy.PACFailurePolicy) async throws {
        // When
        let (_, make) = try await Resolve(
            TestProperty {
                SystemProxy(onPACFailure: policy)
            }
        )
        .partiallyBuild()

        // Then
        #expect(make.resolvesSystemProxy)
        #expect(make.systemProxyPAC.onFailure == policy.internalPolicy)
    }

    /// A request that never said what to do keeps going direct, as it always did.
    @Test
    func systemProxy_withoutAPolicy_goesDirectOnAFailure() async throws {
        // When
        let (_, make) = try await Resolve(
            TestProperty {
                SystemProxy()
            }
        )
        .partiallyBuild()

        // Then
        #expect(make.systemProxyPAC.onFailure == .direct)
        #expect(make.systemProxyPAC.evaluationTimeout == 30)
        #expect(make.systemProxyPAC.failureLifetime == 10_000_000_000)
    }

    @Test
    func systemProxy_carriesItsTwoTimesToTheBuild() async throws {
        // When
        let (_, make) = try await Resolve(
            TestProperty {
                SystemProxy(onPACFailure: .fail, evaluationTimeout: .seconds(5), failureLifetime: .milliseconds(2_500))
            }
        )
        .partiallyBuild()

        // Then
        #expect(make.systemProxyPAC.evaluationTimeout == 5)
        #expect(make.systemProxyPAC.failureLifetime == 2_500_000_000)
    }

    @Test
    func systemProxy_withZeroTimes_keepsZero() async throws {
        // When
        let (_, make) = try await Resolve(
            TestProperty {
                SystemProxy(onPACFailure: .direct, evaluationTimeout: .zero, failureLifetime: .zero)
            }
        )
        .partiallyBuild()

        // Then
        #expect(make.systemProxyPAC.evaluationTimeout == 0)
        #expect(make.systemProxyPAC.failureLifetime == 0)
    }

    // Swift Testing's exit tests need to spawn a real child process, which only macOS and Linux
    // support here: the other platforms (device or Simulator) don't allow it.
    #if os(macOS) || os(Linux)
    /// A negative time is a mistake in the code that wrote it, so construction traps. The
    /// exit-test closures run in a spawned child process and cannot capture anything.
    @Test
    func systemProxy_withNegativeEvaluationTimeout_traps() async {
        await #expect(processExitsWith: .failure) {
            _ = SystemProxy(onPACFailure: .direct, evaluationTimeout: .seconds(-5))
        }
    }

    @Test
    func systemProxy_withNegativeFailureLifetime_traps() async {
        await #expect(processExitsWith: .failure) {
            _ = SystemProxy(onPACFailure: .direct, failureLifetime: .seconds(-1))
        }
    }
    #endif

    @Test
    func neverBody() async throws {
        // Given
        let property = SystemProxy()

        // Then
        try await assertNever(property.body)
    }
}
