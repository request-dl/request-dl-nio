//
// See LICENSE for this package's licensing information.
//

import Crypto
import Testing
import Tracing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.UUID
#endif

#if canImport(Darwin)
// `URLSessionConfiguration` isn't part of the narrow `import struct Foundation.UUID` this file
// otherwise gets by with; needed only by the Darwin-gated `buildURLSessionConfiguration()`
// tests below.
import Foundation
#endif

/// Only the tests that never call `configuration.build()` (`Output`/`HTTPClient.Configuration`,
/// AsyncHTTPClient, only exist under `canImport(NIOCore)`) stay here, plus the Darwin-gated
/// `buildURLSessionConfiguration()` tests, which need only Darwin, not NIOCore. The rest live in
/// `InternalsSessionConfigurationTests+NIO.swift`.
struct InternalsSessionConfigurationTests {

    /// `Internals.ClientManager` hands a pooled client to any request whose configuration is
    /// `==` to the one it was built for, and `build()` bakes the proxy's `connectHeaders` into
    /// that client. `Internals.Proxy.==` deliberately leaves them out (mirroring upstream's own
    /// `HTTPClient.Configuration.Proxy`), so this is the layer that has to compare them.
    /// Otherwise two sessions sharing a proxy host but sending different `CONNECT` credentials
    /// (e.g. one per tenant/account) reuse each other's client, and the second session's
    /// `CONNECT` goes out with the first session's token.
    @Test
    func configuration_whenOnlyProxyConnectHeadersDiffer_shouldNotBeEqual() async throws {
        // Given
        func configuration(token: String?) -> Internals.Session.Configuration {
            var connectHeaders = Internals.HTTPHeaders()
            if let token {
                connectHeaders.add(name: "X-Proxy-Token", value: token)
            }

            var configuration = Internals.Session.Configuration()
            configuration.proxy = Internals.Proxy(
                host: "proxy.example.com",
                port: 8_080,
                connection: .http,
                authorization: nil,
                connectHeaders: connectHeaders
            )
            return configuration
        }

        // Then
        #expect(configuration(token: "tenant-a") != configuration(token: "tenant-b"))
        #expect(configuration(token: "tenant-a") != configuration(token: nil))
        #expect(configuration(token: "tenant-a") == configuration(token: "tenant-a"))
    }

    @Test
    func configuration_whenNetworkPathConstraintsAllNil_shouldBeNil() async throws {
        // Given
        let configuration = Internals.Session.Configuration()

        // Then
        #expect(configuration.networkPathConstraints == nil)
    }

    @Test
    func configuration_whenAllowsCellularAccessSet_shouldPopulateNetworkPathConstraints() async throws {
        // Given
        var configuration = Internals.Session.Configuration()

        // When
        configuration.allowsCellularAccess = false

        // Then
        #expect(configuration.networkPathConstraints?.allowsCellularAccess == false)
        #expect(configuration.networkPathConstraints?.allowsExpensiveNetworkAccess == nil)
        #expect(configuration.networkPathConstraints?.allowsConstrainedNetworkAccess == nil)
        #expect(configuration.networkPathConstraints?.waitsForConnectivity == nil)
    }

    @Test
    func configuration_whenAllowsExpensiveNetworkAccessSet_shouldPopulateNetworkPathConstraints() async throws {
        // Given
        var configuration = Internals.Session.Configuration()

        // When
        configuration.allowsExpensiveNetworkAccess = false

        // Then
        #expect(configuration.networkPathConstraints?.allowsExpensiveNetworkAccess == false)
    }

    @Test
    func configuration_whenAllowsConstrainedNetworkAccessSet_shouldPopulateNetworkPathConstraints() async throws {
        // Given
        var configuration = Internals.Session.Configuration()

        // When
        configuration.allowsConstrainedNetworkAccess = false

        // Then
        #expect(configuration.networkPathConstraints?.allowsConstrainedNetworkAccess == false)
    }

    @Test
    func configuration_whenWaitsForConnectivitySet_shouldPopulateNetworkPathConstraints() async throws {
        // Given
        var configuration = Internals.Session.Configuration()

        // When
        configuration.waitsForConnectivity = true

        // Then
        #expect(configuration.networkPathConstraints?.waitsForConnectivity == true)
    }

    @Test
    func configuration_whenNetworkFrameworkNotEnabled_isCompatibleWithNetworkFrameworkIsFalse() async throws {
        // Given
        let configuration = Internals.Session.Configuration()

        // Then: `false` regardless of `secureConnection`, since the caller never asked for
        // Network framework in the first place.
        #expect(!configuration.isCompatibleWithNetworkFramework)
    }

    @Test
    func configuration_whenNetworkFrameworkEnabledWithoutSecureConnection_isCompatibleWithNetworkFrameworkIsTrue()
        async throws
    {
        // Given
        var configuration = Internals.Session.Configuration()

        // When
        configuration.enableNetworkFramework = true

        // Then
        #expect(configuration.isCompatibleWithNetworkFramework)
    }

    @Test
    func configuration_whenNetworkFrameworkEnabledWithSPKIPinning_isCompatibleWithNetworkFrameworkIsTrue()
        async throws
    {
        // Given
        var configuration = Internals.Session.Configuration()
        var secureConnection = Internals.SecureConnection()
        secureConnection.tlsPins = [.init(source: .rawData(.init()), algorithm: SHA256.self)]

        // When
        configuration.enableNetworkFramework = true
        configuration.secureConnection = secureConnection

        // Then: SPKI pinning is enforced under Network.framework too, via
        // `Internals.NIOTrustEvaluator`/`HTTPClient.Configuration.tlsCustomVerificationNetworkFramework`
        // (AsyncHTTPClient's fork, 1.38.0+), so it doesn't need to steer a session off that
        // executor. Network.framework doesn't exist at all off Darwin, so
        // `isCompatibleWithNetworkFramework` itself stays unconditionally `false` there regardless
        // of reasons, checked directly on Darwin, and via the platform-independent reasons list
        // everywhere else.
        #if canImport(Darwin)
        #expect(configuration.isCompatibleWithNetworkFramework)
        #endif
        #expect(secureConnection.networkFrameworkIncompatibilityReasons().isEmpty)
        #expect(secureConnection.tlsPins != nil)
    }

    @Test
    func configuration_whenSetTracer_shouldBeStoredForRequestDLsOwnUse() async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        let tracer = RecordingTracer()

        // When
        configuration.tracer = tracer

        // Then
        #expect((configuration.tracer as? RecordingTracer) != nil)
    }

    #if canImport(Darwin)
    /// How long a request may stay silent is `Internals.IdleDeadline`'s to decide, the same way on
    /// every executor, so `URLSession`'s own `timeoutIntervalForRequest` (which counts what the
    /// application held back too, and covers an upload and a download alike) is out of the way
    /// whatever `read` says.
    @Test(arguments: [nil, 5_000_000_000, Int64.max] as [Int64?])
    func configuration_whenReadIsSet_urlSessionRequestTimeoutStaysOutOfTheWay(read: Int64?) async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        configuration.timeout.read = read

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then: far past anything a request can last.
        #expect(urlSessionConfiguration.timeoutIntervalForRequest > 365 * 24 * 3_600)
    }

    /// `.reloadIgnoringLocalCacheData` stops URLSession from reading its cache and not from
    /// writing to it: without a cache of its own, nothing is kept there that `DataCache.removeAll()`
    /// could not clear.
    @Test
    func configuration_urlSessionKeepsNoCacheOfItsOwn() async throws {
        // Given
        let configuration = Internals.Session.Configuration()

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.urlCache == nil)
        #expect(urlSessionConfiguration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    /// `minimumTLSVersion`/`maximumTLSVersion` must not be silently dropped under `.urlSession`:
    /// both are reachable via `tlsMinimumSupportedProtocolVersion`/
    /// `tlsMaximumSupportedProtocolVersion` (public API since iOS 13/macOS 10.15, both already
    /// below this package's own deployment floor).
    @Test
    func configuration_whenSecureConnectionSetsTLSVersionRange_urlSessionConfigurationMatches() async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        var secureConnection = Internals.SecureConnection()
        secureConnection.minimumTLSVersion = .tlsv12
        secureConnection.maximumTLSVersion = .tlsv13
        configuration.secureConnection = secureConnection

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.tlsMinimumSupportedProtocolVersion == .TLSv12)
        #expect(urlSessionConfiguration.tlsMaximumSupportedProtocolVersion == .TLSv13)
    }

    /// With no minimum configured, `.urlSession` gets the TLS 1.2 floor `.nio` and
    /// `.nioTransportServices` have, whatever the system's default is. The maximum is not
    /// configured either and stays the system's.
    @Test
    func configuration_whenSecureConnectionOmitsTLSVersionRange_urlSessionConfigurationGetsTheTLS12Floor()
        async throws
    {
        // Given
        let configuration = Internals.Session.Configuration()
        let defaultConfiguration = URLSessionConfiguration.ephemeral

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.tlsMinimumSupportedProtocolVersion == .TLSv12)
        #expect(
            urlSessionConfiguration.tlsMaximumSupportedProtocolVersion
                == defaultConfiguration.tlsMaximumSupportedProtocolVersion
        )
    }

    /// A maximum capped under TLS 1.2 is a request for a legacy protocol: the cap is the floor,
    /// as on the NIO executors, rather than a range no handshake can satisfy.
    @Test
    func configuration_whenSecureConnectionCapsTheMaximumUnderTLS12_urlSessionFloorIsTheCap() async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        var secureConnection = Internals.SecureConnection()
        secureConnection.maximumTLSVersion = .tlsv11
        configuration.secureConnection = secureConnection

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.tlsMinimumSupportedProtocolVersion == .TLSv11)
        #expect(urlSessionConfiguration.tlsMaximumSupportedProtocolVersion == .TLSv11)
    }

    /// The three network-access flags are also set on the `URLSessionConfiguration`, which
    /// enforces them for the whole transfer. `Internals.NetworkPathGate` only checks once, before
    /// the request goes out.
    @Test
    func configuration_whenNetworkAccessFlagsSet_urlSessionConfigurationMatches() async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsConstrainedNetworkAccess = false

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.allowsCellularAccess == false)
        #expect(urlSessionConfiguration.allowsExpensiveNetworkAccess == false)
        #expect(urlSessionConfiguration.allowsConstrainedNetworkAccess == false)
    }

    @Test
    func configuration_whenNetworkAccessFlagsAllowed_urlSessionConfigurationAllows() async throws {
        // Given: an explicit `true` is what the system default already is.
        var configuration = Internals.Session.Configuration()
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.allowsCellularAccess)
        #expect(urlSessionConfiguration.allowsExpensiveNetworkAccess)
        #expect(urlSessionConfiguration.allowsConstrainedNetworkAccess)
    }

    @Test
    func configuration_whenNetworkAccessFlagsOmitted_urlSessionConfigurationKeepsSystemDefault() async throws {
        // Given: absence must stay absence
        let configuration = Internals.Session.Configuration()
        let defaultConfiguration = URLSessionConfiguration.ephemeral

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.allowsCellularAccess == defaultConfiguration.allowsCellularAccess)
        #expect(
            urlSessionConfiguration.allowsExpensiveNetworkAccess
                == defaultConfiguration.allowsExpensiveNetworkAccess
        )
        #expect(
            urlSessionConfiguration.allowsConstrainedNetworkAccess
                == defaultConfiguration.allowsConstrainedNetworkAccess
        )
    }

    /// Same bug class as the TLS-version pair above: `Session.maximumConnectionsPerHost(_:)`
    /// reaches AsyncHTTPClient's `concurrentHTTP1ConnectionsPerHostSoftLimit` and must not be
    /// silently dropped under `.urlSession`, since `httpMaximumConnectionsPerHost` is an exact
    /// counterpart. `.urlSession` is the default executor on Darwin, so otherwise the modifier
    /// would do nothing at all for most callers.
    @Test
    func configuration_whenMaximumConnectionsPerHostSet_urlSessionConfigurationMatches() async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 3

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.httpMaximumConnectionsPerHost == 3)
    }

    @Test
    func configuration_whenMaximumConnectionsPerHostOmitted_urlSessionConfigurationKeepsSystemDefault() async throws {
        // Given: absence must stay absence, not get retuned to AsyncHTTPClient's own default
        let configuration = Internals.Session.Configuration()
        let defaultConfiguration = URLSessionConfiguration.ephemeral

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(
            urlSessionConfiguration.httpMaximumConnectionsPerHost
                == defaultConfiguration.httpMaximumConnectionsPerHost
        )
    }

    #if os(iOS)
    /// `multipathServiceType` (set via `Session.multipathServiceType(_:)`) has a `.urlSession`
    /// counterpart: without one, the setting would silently do nothing under `.urlSession`, the
    /// default executor on Darwin, since only `enableMultipath` exists on the `.nio` side.
    /// `URLSessionConfiguration.multipathServiceType` itself only exists on iOS (which Mac
    /// Catalyst compiles as), not macOS, tvOS, watchOS, or visionOS, as confirmed by actual
    /// compiler diagnostics, not just Apple's docs, so this is gated the same way the production
    /// mapping is.
    @Test(
        arguments: [
            (Internals.MultipathServiceType.handover, URLSessionConfiguration.MultipathServiceType.handover),
            (.interactive, .interactive),
            (.aggregate, .aggregate),
            (.none, .none),
        ] as [(Internals.MultipathServiceType, URLSessionConfiguration.MultipathServiceType)]
    )
    func configuration_whenMultipathServiceTypeSet_urlSessionConfigurationMatches(
        _ multipathServiceType: Internals.MultipathServiceType,
        _ expected: URLSessionConfiguration.MultipathServiceType
    ) async throws {
        // Given
        var configuration = Internals.Session.Configuration()
        configuration.multipathServiceType = multipathServiceType

        // When
        let urlSessionConfiguration = configuration.buildURLSessionConfiguration()

        // Then
        #expect(urlSessionConfiguration.multipathServiceType == expected)
    }
    #endif
    #endif
}

/// Not `private`: shared with the `.build()`-dependent tests split out into
/// `InternalsSessionConfigurationTests+NIO.swift`.
struct RecordingTracer: Tracer, Sendable {

    func startSpan<Instant: TracerInstant>(
        _ operationName: String,
        context: @autoclosure () -> ServiceContext,
        ofKind kind: SpanKind,
        at instant: @autoclosure () -> Instant,
        function: String,
        file fileID: String,
        line: UInt
    ) -> NoOpTracer.NoOpSpan {
        NoOpTracer.NoOpSpan(context: context())
    }

    func forceFlush() {}

    func inject<Carrier, Inject>(_ context: ServiceContext, into carrier: inout Carrier, using injector: Inject)
    where Inject: Injector, Carrier == Inject.Carrier {}

    func extract<Carrier, Extract>(_ carrier: Carrier, into context: inout ServiceContext, using extractor: Extract)
    where Extract: Extractor, Carrier == Extract.Carrier {}
}
