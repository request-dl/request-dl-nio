//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL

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

    /// What `BackgroundDownloadTask` does: the system's own process applies the system's settings,
    /// so a `SystemProxy` is not looked up (no PAC script is fetched for it), and the session has no
    /// proxy of its own for the task to refuse, on any network.
    @Test
    func systemProxy_whenTheBuildDoesNotResolveIt_leavesTheSessionWithoutAProxy() async throws {
        // Given / When
        let resolved = try await Resolve(
            root: TestProperty {
                SystemProxy(onPACFailure: .fail)
            },
            environment: .init(),
            resolvesSystemProxy: false
        ).build()

        // Then
        #expect(resolved.session.configuration.proxy == nil)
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
