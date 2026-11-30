//
// See LICENSE for this package's licensing information.
//

import Metrics
import Tracing

#if canImport(NIOCore)
import AsyncHTTPClient
import NIOCore
#endif

extension Internals.Session {

    package struct Configuration: Sendable {

        // MARK: - Internal properties

        package var secureConnection: Internals.SecureConnection?
        package var redirectConfiguration: Internals.RedirectConfiguration?

        /// The rules of every `URLOverride` the request declared, which the redirects of either
        /// executor apply to each hop they follow. See ``Internals/URLOverrides``.
        ///
        /// Part of `==`: a pooled client follows redirects with the rules it was built with.
        package var urlOverrides: Internals.URLOverrides = .init()

        /// The headers the request marked with `hiddenOnRedirect(_:)` as not to follow a redirect,
        /// which the redirects of either executor remove from each hop they follow. See
        /// ``Internals/RedirectHiddenHeaders``.
        ///
        /// Part of `==`: a pooled client follows redirects with the names it was built with.
        package var redirectHiddenHeaders: Internals.RedirectHiddenHeaders = .init()
        package var timeout: Internals.Timeout = .init()
        package var connectionPool: Internals.ConnectionPool = .init()
        package var proxy: Internals.Proxy?
        package var ignoreUncleanSSLShutdown: Bool = false

        /// The tracer RequestDL itself uses to instrument requests: started, ended, and populated
        /// with attributes by `RawTask.result()`, not handed to `async-http-client`.
        ///
        /// `async-http-client`'s own built-in tracing (`HTTPClient.Configuration.tracing.tracer`) is
        /// unconditionally suppressed in `build()` below: its span-start reads `ServiceContext
        /// .current` only after hopping onto a SwiftNIO `EventLoop`, which loses Swift's task-locals
        /// and makes it impossible to parent the span correctly. RequestDL owns the whole span
        /// lifecycle itself instead, one layer up, entirely within the caller's own task.
        ///
        /// Defaults to a no-op tracer rather than inheriting ambient global state: RequestDL's API is
        /// declarative, so a caller that never calls `.tracer(_:)` shouldn't have their requests
        /// silently traced just because some other part of the process bootstrapped a tracer via
        /// `InstrumentationSystem` for unrelated reasons.
        ///
        /// Excluded from `Equatable`: `any Tracer` isn't `Equatable`, and unlike
        /// `Internals.Proxy.connectHeaders` (which carries session-specific secrets and does
        /// factor into `==`), two sessions differing only in tracer are fine sharing a pooled
        /// client, since a tracer is an observability sink, not a transport-affecting credential.
        package var tracer: any Tracer = NoOpTracer()

        /// Where RequestDL reports what it measured of each request, when asked to: `nil` reports
        /// nothing.
        ///
        /// `nil` rather than `MetricsSystem.factory`, for the reason `tracer` defaults to a no-op:
        /// RequestDL's API is declarative, so a caller that never calls `.metricsFactory(_:)`
        /// shouldn't have its requests counted just because some other part of the process
        /// bootstrapped a metrics backend for unrelated reasons.
        ///
        /// Excluded from `Equatable`, like `tracer`: it is an observability sink, and two sessions
        /// differing only in it are fine sharing a pooled client.
        package var metricsFactory: (any MetricsFactory)?

        /// The jar the requests of this session read their `Cookie` header from, and store the
        /// `Set-Cookie` of their responses in; `nil` means the session has no cookies at all, which
        /// is what every session did before there was a jar.
        ///
        /// Excluded from `Equatable`, like `tracer`: it travels with each request rather than
        /// being baked into a pooled client, so two sessions that differ only in their jar share
        /// one client, and keep their cookies apart.
        package var cookieStorage: Internals.CookieStorage?

        /// Off by default on every platform: decompression is opt-in, matching the fact that
        /// the risky posture is decompressing unbounded, not leaving compressed bytes alone.
        ///
        /// `requiresManualURLSessionHandling` below takes over `Accept-Encoding` (`identity`) to
        /// get real `.disabled` parity on `.urlSession` too, so every platform shares one default.
        package var decompression: Internals.Decompression = .disabled

        package var dnsOverride: [String: String] = [:]

        /// Not forwarded to AsyncHTTPClient's own field of the same purpose, which only takes
        /// effect on NIOTransportServices. Consumed by `Internals.NetworkPathGate` instead, via
        /// `networkPathConstraints`, uniformly across every executor. See `build()`.
        package var waitsForConnectivity: Bool?
        package var allowsCellularAccess: Bool?
        package var allowsExpensiveNetworkAccess: Bool?
        package var allowsConstrainedNetworkAccess: Bool?
        package var multipathServiceType: Internals.MultipathServiceType = .none

        /// Whether AsyncHTTPClient reports the DNS lookup of a new connection in its transaction
        /// metrics.
        ///
        /// Off by default because reporting it makes the client resolve host names with its own
        /// implementation instead of SwiftNIO's default one, which cannot be observed. It is part of
        /// `==`, since it is baked into the pooled client that `==` is the cache key for. Only
        /// the NIO executor reads it: `URLSession` and the Network framework report DNS by themselves.
        package var collectDNSMetrics: Bool = false

        package var httpVersion: Internals.HTTPVersion?
        package var enableNetworkFramework: Bool = false
        package var maximumConcurrentConnections: Int?

        /// Soft hint: reorders `resolveExecutor()`'s pick among the executors this configuration
        /// is already compatible with; never forces one it isn't. `nil` leaves the default
        /// priority order (`.urlSession` › `.nioTransportServices` › `.nio`) untouched. See
        /// `Session.preferredExecutor(_:)`.
        package var preferredExecutor: Internals.Executor?

        /// Hard pin: `requireExecutor(_:)` throws `IncompatibleExecutorConfigurationError` rather
        /// than falling back when this is set and the configuration can't actually run on it.
        /// `nil` means no pin: resolution is free to fall back. See
        /// `Session.requiredExecutor(_:)`.
        package var requiredExecutor: Internals.Executor?

        // MARK: - Inits

        package init() {}

        // MARK: - Internal methods

        // build(isCompatibleWithNetworkFramework:) produces an HTTPClient.Configuration
        // (Output), consumed only by Internals.ClientManager+NIO.swift, the .nio/
        // .nioTransportServices client builder. .urlSession has its own separate
        // buildURLSessionConfiguration() below, so none of this needs a portable counterpart.
        #if canImport(NIOCore)

        /// - Parameter isCompatibleWithNetworkFramework: Whether the client this builds for will
        /// actually run over Network.framework (`.nioTransportServices`). Forwarded to
        /// `SecureConnection.build(isCompatibleWithNetworkFramework:)` to decide whether it's
        /// worth building the mTLS identity at all.
        ///
        /// Defaults to `true` so every caller that doesn't yet know which executor won (every
        /// test call site, plus any future caller) keeps the original always-build behavior;
        /// `Internals.ClientManager` is the one caller that does know, and passes its actual
        /// answer.
        package func build(isCompatibleWithNetworkFramework: Bool = true) throws -> Output {
            let secureConnectionOutput = try secureConnection?.build(
                isCompatibleWithNetworkFramework: isCompatibleWithNetworkFramework,
                isProxied: proxy != nil
            )

            // Without a configuration of its own AsyncHTTPClient follows redirects its own way, which
            // knows nothing of the overrides nor of the rule that keeps an explicit `Host` from
            // another origin (see ``Internals/RedirectSanitizer``): the default is spelled out, as
            // `.urlSession` does, so both executors apply what they document.
            let redirectConfiguration = redirectConfiguration ?? .default

            var configuration = HTTPClient.Configuration.init(
                tlsConfiguration: secureConnectionOutput?.tlsConfiguration,
                redirectConfiguration: redirectConfiguration.build(
                    urlOverrides: urlOverrides,
                    hiddenHeaders: redirectHiddenHeaders
                ),
                timeout: timeout.build(),
                connectionPool: connectionPool.build(),
                proxy: try proxy?.build(),
                decompression: decompression.build(),
                tracing: .init()
            )

            // The decompressor fails a message it was given nothing of, a redirect included, which
            // the delegate cannot recover from. On the connection for HTTP/1.1, and on every stream
            // for HTTP/2, where each has a decompressor of its own. See
            // `Internals.NothingToDecode`.
            if case .enabled = configuration.decompression {
                configuration.http1_1ConnectionDebugInitializer = Internals.NothingToDecode.install(on:)
                configuration.http2StreamChannelDebugInitializer = Internals.NothingToDecode.install(on:)
            }

            configuration.tlsCustomVerification = secureConnectionOutput?.tlsCustomVerification
            #if canImport(Darwin)
            configuration.tlsCustomVerificationNetworkFramework =
                secureConnectionOutput?.tlsCustomVerificationNetworkFramework
            #endif

            // The client identity is offered per origin, never set on the configuration as a
            // whole: set there it goes to every host the client connects to, including the
            // target of a redirect to another host. The providers answer only for origins a
            // request was made to (`identityOrigins`, filled by `Internals.Client.execute`), and
            // a redirect is followed inside AsyncHTTPClient, so its target gets none.
            let identityOrigins = Internals.IdentityOrigins()

            if let chain = secureConnectionOutput?.nioSSLCertificateChain,
                let privateKey = secureConnectionOutput?.nioSSLPrivateKey
            {
                let identity = HTTPClient.Configuration.NIOSSLClientIdentity(
                    certificateChain: chain,
                    privateKey: privateKey
                )

                configuration.tlsLocalIdentityProviderNIOSSL = { host, port in
                    identityOrigins.contains(host: host, port: port) ? identity : nil
                }
            }

            #if canImport(Darwin)
            if let handle = secureConnectionOutput?.localIdentityHandle {
                let identity = HTTPClient.Configuration.NetworkFrameworkClientIdentity(
                    identity: handle.identity,
                    certificates: handle.certificates
                )

                configuration.tlsLocalIdentityChainProviderNetworkFramework = { host, port in
                    identityOrigins.contains(host: host, port: port) ? identity : nil
                }
            }
            #endif

            configuration.dnsOverride = dnsOverride
            configuration.enableMultipath = (multipathServiceType != .none)
            configuration.collectDNSMetrics = collectDNSMetrics

            if let httpVersion {
                configuration.httpVersion = httpVersion.build()
            }

            // Always suppressed here, regardless of `tracer` above; see the doc comment on that
            // property for why `async-http-client`'s own built-in tracing is never engaged.
            configuration.tracing.tracer = NoOpTracer()

            #if canImport(Darwin)
            return Output(
                httpClientConfiguration: configuration,
                localIdentityHandle: secureConnectionOutput?.localIdentityHandle,
                identityOrigins: identityOrigins
            )
            #else
            return Output(httpClientConfiguration: configuration, identityOrigins: identityOrigins)
            #endif
        }

        #endif
    }
}

#if canImport(NIOCore)
extension Internals.Session.Configuration {

    /// `build()`'s result: the `HTTPClient.Configuration` to hand `AsyncHTTPClient.HTTPClient`,
    /// plus (on Darwin) the mTLS identity's `Internals.IdentityHandle`, if any. Kept alongside
    /// the configuration rather than folded into it because whoever constructs the actual
    /// `HTTPClient` needs both: the configuration to build it with, and the handle to hold onto
    /// for as long as that client lives. See `Internals.Client`.
    package struct Output: Sendable {
        package let httpClientConfiguration: HTTPClient.Configuration

        /// The origins the client's mTLS identity may be presented to, which the identity
        /// providers in `httpClientConfiguration` consult. Whoever builds the client hands it to
        /// `Internals.Client`, which records each request's origin in it.
        package let identityOrigins: Internals.IdentityOrigins

        #if canImport(Darwin)
        package let localIdentityHandle: Internals.IdentityHandle?

        package init(
            httpClientConfiguration: HTTPClient.Configuration,
            localIdentityHandle: Internals.IdentityHandle? = nil,
            identityOrigins: Internals.IdentityOrigins = .init()
        ) {
            self.httpClientConfiguration = httpClientConfiguration
            self.localIdentityHandle = localIdentityHandle
            self.identityOrigins = identityOrigins
        }
        #else
        package init(
            httpClientConfiguration: HTTPClient.Configuration,
            identityOrigins: Internals.IdentityOrigins = .init()
        ) {
            self.httpClientConfiguration = httpClientConfiguration
            self.identityOrigins = identityOrigins
        }
        #endif
    }
}
#endif

extension Internals.Session.Configuration {

    /// `false` when this configuration can be told, statically, never to compare equal to another
    /// one (its own future self included), which makes *searching* the pool for it pure cost:
    /// `Internals.ClientManager._reusableItem`'s linear scan is guaranteed to walk the whole list
    /// and find nothing, every single time.
    ///
    /// Today that means exactly `.strategy`, which carries an existential redirect strategy with
    /// no notion of equality, so `Internals.RedirectConfiguration.==` answers `false` for it
    /// against everything (see that type's own doc comment).
    ///
    /// - Important: For a client of either backend this also decides whether it is *stored*: an
    /// unpoolable one is not, since nothing could ever be handed it again. The caller owns it,
    /// `Internals.Client` / `Internals.URLSessionClient` keeps itself alive while a request is
    /// using it, and shuts down (invalidates its session) once none is.
    ///
    /// Deliberately not extended to `SecureConnection`'s `===`-compared hooks (`keyLogger`,
    /// `pskIdentityResolver`, `trustDecisionObserver`): an instance held once and reused *does*
    /// match, so those aren't statically unpoolable, only frequently so in practice. Those are
    /// stored, and bounded by `Internals.ClientManager.maximumCount`, for either backend.
    package var isPoolable: Bool {
        if case .strategy = redirectConfiguration {
            return false
        }

        return true
    }

    package var isCompatibleWithNetworkFramework: Bool {
        if enableNetworkFramework {
            return networkFrameworkIncompatibilityReasons().isEmpty
        }

        return false
    }

    /// The mirror image of `urlSessionIncompatibilityReasons()`: fields that keep a configuration
    /// off `.nioTransportServices` (Network.framework) instead of off `.urlSession`.
    ///
    /// What `secureConnection?.networkFrameworkIncompatibilityReasons()` says, and nothing more. A
    /// client identity together with a `proxy` used to be a reason of its own
    /// (`.clientIdentityWithProxyUnderNetworkFramework`), and is not any more: with a proxy
    /// configured every connection goes through it, its TLS is done by NIOSSL and not by
    /// Network.framework, and `build(isCompatibleWithNetworkFramework:)` hands NIOSSL the identity
    /// in that case. See `SecureConnection.build(isCompatibleWithNetworkFramework:isProxied:)`.
    package func networkFrameworkIncompatibilityReasons() -> [Internals.ExecutorIncompatibilityReason] {
        secureConnection?.networkFrameworkIncompatibilityReasons() ?? []
    }

    /// The bucket-D fields that keep a configuration off `.urlSession` regardless of what
    /// `secureConnection` allows: these are AsyncHTTPClient/HTTP-layer concerns orthogonal to
    /// which TLS transport is underneath, so they're checked here rather than on `SecureConnection`.
    package func urlSessionIncompatibilityReasons() -> [Internals.ExecutorIncompatibilityReason] {
        var reasons = secureConnection?.urlSessionIncompatibilityReasons() ?? []

        if !dnsOverride.isEmpty {
            reasons.append(.dnsOverrideUnderURLSession)
        }

        if httpVersion == .http1Only {
            reasons.append(.http1OnlyUnderURLSession)
        }

        if let proxy {
            if !proxy.connectHeaders.isEmpty {
                reasons.append(.proxyConnectHeadersUnderURLSession)
            }

            if case .bearer = proxy.authorization {
                reasons.append(.proxyBearerAuthorizationUnderURLSession)
            }

            if let credentials = proxy.authorization?.socksCredentials,
                max(credentials.username.utf8.count, credentials.password.utf8.count)
                    > Internals.Proxy.Authorization.urlSessionSOCKSCredentialByteLimit
            {
                reasons.append(.proxySOCKSCredentialsTooLongUnderURLSession)
            }
        }

        return reasons
    }

    /// The mirror image of `urlSessionIncompatibilityReasons()`: fields that keep a configuration
    /// off `.nio`/`.nioTransportServices` instead of off `.urlSession`. Today just a
    /// `Decompressor.requiresURLSession` algorithm (`BrotliURLSessionOnlyAlgorithm`, or a
    /// third-party one answering the same way).
    ///
    /// Neither NIO-backed executor goes through CFNetwork, and `NIOHTTPCompression` has no
    /// decoder for whatever such an algorithm stands in for, so there is no fallback of any kind
    /// for them to reach.
    ///
    /// - Important: Only consulted by `requireExecutor(_:)`, deliberately not by
    /// `resolveExecutor()`; see that method's own doc comment for why automatic resolution
    /// tolerates this instead of failing over it.
    package func nonURLSessionExecutorIncompatibilityReasons() -> [Internals.ExecutorIncompatibilityReason] {
        guard
            case .enabled(let algorithms, _) = decompression,
            algorithms.contains(where: \.requiresURLSession)
        else {
            return []
        }

        return [.decompressionRequiresURLSession]
    }

    /// `nil` when none of the four network-availability knobs were touched, so `RawTask.result()`
    /// can skip `Internals.NetworkPathGate`, and therefore skip ever starting
    /// `Internals.NetworkPathMonitor`, entirely for sessions that never use this API.
    package var networkPathConstraints: Internals.NetworkPathGate.Constraints? {
        guard
            allowsCellularAccess != nil
                || allowsExpensiveNetworkAccess != nil
                || allowsConstrainedNetworkAccess != nil
                || waitsForConnectivity != nil
        else {
            return nil
        }

        return .init(
            allowsCellularAccess: allowsCellularAccess,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess,
            waitsForConnectivity: waitsForConnectivity
        )
    }
}

// MARK: - Equatable

extension Internals.Session.Configuration: Equatable {

    package static func == (_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.secureConnection == rhs.secureConnection
            // No configuration is the default one, on both executors: telling them apart would give
            // a session that never mentioned redirects a client of its own.
            && (lhs.redirectConfiguration ?? .default) == (rhs.redirectConfiguration ?? .default)
            && lhs.urlOverrides == rhs.urlOverrides
            && lhs.redirectHiddenHeaders == rhs.redirectHiddenHeaders
            && lhs.timeout == rhs.timeout
            && lhs.connectionPool == rhs.connectionPool
            && lhs.proxy == rhs.proxy
            // `Proxy.==` leaves `connectHeaders` out (mirroring upstream's own
            // `HTTPClient.Configuration.Proxy`), but `build()` bakes them into the pooled client
            // this `==` is the cache key for. Without comparing them here, two sessions sharing a
            // proxy host but sending different `CONNECT` credentials reuse each other's client,
            // and the second session's `CONNECT` goes out carrying the first one's token.
            && Self.proxyConnectHeadersEqual(lhs.proxy, rhs.proxy)
            && lhs.ignoreUncleanSSLShutdown == rhs.ignoreUncleanSSLShutdown
            && lhs.decompression == rhs.decompression
            && lhs.dnsOverride == rhs.dnsOverride
            && lhs.waitsForConnectivity == rhs.waitsForConnectivity
            && lhs.allowsCellularAccess == rhs.allowsCellularAccess
            && lhs.allowsExpensiveNetworkAccess == rhs.allowsExpensiveNetworkAccess
            && lhs.allowsConstrainedNetworkAccess == rhs.allowsConstrainedNetworkAccess
            && lhs.multipathServiceType == rhs.multipathServiceType
            && lhs.collectDNSMetrics == rhs.collectDNSMetrics
            && lhs.httpVersion == rhs.httpVersion
            && lhs.enableNetworkFramework == rhs.enableNetworkFramework
            && lhs.maximumConcurrentConnections == rhs.maximumConcurrentConnections
            // `preferredExecutor` is a soft hint, so two configurations differing only there could
            // arguably still share a pooled client, but `requiredExecutor` is a hard pin, and
            // `Internals.ClientManager` uses this `==` as its pooled-client cache key
            // (`item.sessionConfiguration == sessionConfiguration`). Omitting either would let a
            // request pinned to one executor silently reuse a pooled client resolved for another,
            // defeating the pin. Both are included together for that reason, not just the one that
            // strictly has to be.
            && lhs.preferredExecutor == rhs.preferredExecutor
            && lhs.requiredExecutor == rhs.requiredExecutor
    }

    /// Field line by field line, in order: exactly what `Proxy.build()` sends on `CONNECT`.
    private static func proxyConnectHeadersEqual(_ lhs: Internals.Proxy?, _ rhs: Internals.Proxy?) -> Bool {
        let lhsPairs = lhs?.connectHeaders.pairs ?? []
        let rhsPairs = rhs?.connectHeaders.pairs ?? []

        return lhsPairs.elementsEqual(rhsPairs) { $0.name == $1.name && $0.value == $1.value }
    }
}

extension Internals.Session.Configuration {

    /// Picks the best executor this configuration actually supports, in priority order.
    ///
    /// URLSession is tried first on Apple platforms (best OS integration: background transfers,
    /// ATS, HTTP/3 maturity), then NIOTransportServices, then plain NIO as the universal
    /// fallback. `.urlSession` and `.nioTransportServices` are independent capability checks, not
    /// a hierarchy: a field can be reachable on one and not the other (see
    /// `urlSessionIncompatibilityReasons()`/`networkFrameworkIncompatibilityReasons()`). This is a
    /// default ordering: `preferredExecutor`/`requiredExecutor` (public API) let a caller
    /// override it.
    ///
    /// - Important: `requiredExecutor`, when set, is returned unconditionally, without
    /// re-checking compatibility here: that check already happened, and already threw if it
    /// failed, in `requireExecutor(_:)` (called separately, before this, by `RawTask.result()`).
    /// A caller that reaches this method with `requiredExecutor` set and never called
    /// `requireExecutor(_:)` first bypasses that guarantee, the same contract
    /// `Internals.ClientManager.resolvedClient(provider:sessionConfiguration:)`'s own callers
    /// have to honor.
    ///
    /// - Important: `enableNetworkFramework(true)` (`Session.enableNetworkFramework(_:)`) is
    /// treated as an implicit `preferredExecutor(.nioTransportServices)` when nothing else already
    /// set one. Without it, `.urlSession`'s default first-priority position would silently take
    /// over for anyone calling only `enableNetworkFramework(true)`, a transport switch that flag
    /// never signed up for. An explicit `preferredExecutor` (any case, including `.urlSession`)
    /// still wins over the implicit one.
    ///
    /// - Important: A `Decompressor.requiresURLSession` algorithm (`BrotliURLSessionOnlyAlgorithm`)
    /// is deliberately **not** checked here. Automatic resolution has no explicit instruction to
    /// honor, so it degrades gracefully instead of failing a request outright over an algorithm
    /// that may never be exercised (the response might never come back `br`-encoded at all):
    /// worst case, `.nio`/`.nioTransportServices` gets picked and the existing manual-dispatch
    /// machinery reports the mismatch only if and when a `br` response actually arrives, as it
    /// already does for every other unresolvable `Content-Encoding`.
    ///
    /// `requireExecutor(_:)` is the one that enforces this eagerly: an explicit
    /// `.requiredExecutor(_:)` pin is a deliberate instruction, and honoring it silently despite a
    /// guaranteed failure would silently degrade, as with every other field here.
    package func resolveExecutor() -> Internals.Executor {
        if let requiredExecutor {
            return requiredExecutor
        }

        #if canImport(Darwin)
        #if canImport(NIOCore)
        let isURLSessionCompatible = urlSessionIncompatibilityReasons().isEmpty
        let isNetworkFrameworkCompatible = networkFrameworkIncompatibilityReasons().isEmpty

        let effectivePreferredExecutor = preferredExecutor ?? (enableNetworkFramework ? .nioTransportServices : nil)

        // `effectivePreferredExecutor` only ever reorders among the candidates the two checks
        // above already say are compatible: it is never consulted on its own, and never
        // returned without the matching compatibility check passing first. `.nio` needs no such
        // check: it is the universal fallback (see this method's own `- Important` note above for
        // the one field that's still allowed to fail later rather than block that fallback here).
        switch effectivePreferredExecutor {
        case .urlSession where isURLSessionCompatible:
            return .urlSession
        case .nioTransportServices where isNetworkFrameworkCompatible:
            return .nioTransportServices
        case .nio:
            return .nio
        case .urlSession, .nioTransportServices, nil:
            break
        }

        if isURLSessionCompatible {
            return .urlSession
        }
        if isNetworkFrameworkCompatible {
            return .nioTransportServices
        }
        return .nio
        #else
        // No NIO backend to fall back to at all: `.urlSession` is `Internals.Executor`'s only
        // remaining case in this build, so there is nothing left to decide between.
        return .urlSession
        #endif
        #else
        #if canImport(NIOCore)
        return .nio
        #else
        // No NIO backend and no Network.framework to fall back to either: `.urlSession` is
        // `Internals.Executor`'s only remaining case in this build.
        return .urlSession
        #endif
        #endif
    }

    /// Hard-pins execution to `executor`, throwing rather than silently falling back when this
    /// configuration can't actually run on it.
    ///
    /// A caller pinning an executor explicitly is asking for a guarantee, not a best-effort:
    /// ignoring what it can't do here would silently degrade, the way NIOTransportServices does
    /// when it drops settings it can't carry over instead of failing loudly.
    package func requireExecutor(_ executor: Internals.Executor) throws {
        let reasons: [Internals.ExecutorIncompatibilityReason]

        switch executor {
        case .urlSession:
            reasons = urlSessionIncompatibilityReasons()
        #if canImport(NIOCore)
        case .nioTransportServices:
            reasons = networkFrameworkIncompatibilityReasons() + nonURLSessionExecutorIncompatibilityReasons()
        case .nio:
            reasons = nonURLSessionExecutorIncompatibilityReasons()
        #endif
        }

        guard reasons.isEmpty else {
            throw Internals.IncompatibleExecutorConfigurationError(
                requiredExecutor: executor,
                reasons: reasons
            )
        }
    }
}

#if canImport(Darwin)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(Network)
import Network
#endif

extension Internals.Session.Configuration {

    /// `URLSession` counterpart to `build() -> HTTPClient.Configuration`: built fresh per
    /// `Internals.URLSessionClient` instance, mirroring how `build()` is also called once per
    /// `Internals.Client`.
    ///
    /// Ephemeral: no disk-backed cache or cookie storage to leak across the cache entries
    /// `Internals.ClientManager` pools and later shuts down. Cookies are additionally disabled
    /// unconditionally in `Internals.URLSessionClient.init` itself regardless of what this builds.
    ///
    /// `timeout.read` does not reach `timeoutIntervalForRequest` (see below);
    /// `URLSessionConfiguration` has no distinct connect-phase timeout to receive
    /// `timeout.connect`. `secureConnection`'s `minimumTLSVersion`/`maximumTLSVersion` map onto
    /// `tlsMinimumSupportedProtocolVersion`/`tlsMaximumSupportedProtocolVersion` (the minimum
    /// defaults to TLS 1.2, as on the other executors),
    /// `connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit` onto
    /// `httpMaximumConnectionsPerHost`, and `multipathServiceType` onto its namesake.
    ///
    /// The last two are only written when actually configured, so a session that never touched them
    /// keeps `URLSession`'s own defaults; the per-host limit is a soft limit on the NIO side and a
    /// hard one here, the closest either transport can get to the other.
    ///
    /// `multipathServiceType` is the rare case where `.urlSession` is the *more* capable executor:
    /// `HTTPClient.Configuration` only has an on/off `enableMultipath`, so the
    /// handover/interactive/aggregate distinction collapses on the NIO side. It exists only on iOS
    /// (including Mac Catalyst, via `targetEnvironment(macCatalyst)`), as confirmed by compiler
    /// diagnostics rather than Apple's broader platform-availability docs.
    ///
    /// Every other field with no `URLSessionConfiguration` counterpart (the rest of
    /// `connectionPool`, `ignoreUncleanSSLShutdown`, `networkFrameworkWaitForConnectivity`) is
    /// either NIO/NIOTS-specific with nothing to translate to or already excluded from resolving
    /// to `.urlSession` by `urlSessionIncompatibilityReasons()` (like `dnsOverride`,
    /// `httpVersion == .http1Only`, `proxy.connectHeaders`, `.bearer`, SOCKS credentials over 254 bytes,
    /// `decompression == .disabled`), so nothing is left for a compatible configuration to lose.
    ///
    /// Compression isn't translated here: `RequestConfiguration.applyCompression()` compresses
    /// `RequestBody` itself, once, before either this method or
    /// `RequestConfiguration.build(eventLoop:)` runs, so every executor receives an
    /// already-compressed body.
    func buildURLSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral

        // `.ephemeral` only means "don't persist to disk": it still ships a real, if small,
        // in-memory `URLCache` and defaults `requestCachePolicy` to `.useProtocolCachePolicy`,
        // which independently interprets standard HTTP caching semantics (including request
        // directives like `Cache-Control: only-if-cached`) against that cache before a request
        // ever reaches the network.
        //
        // `Internals.CacheControl`/`DataCache` already own caching entirely on RequestDL's side;
        // a second, invisible cache layer underneath URLSession does nothing useful and actively
        // conflicts with it: an `only-if-cached` request RequestDL's own logic correctly decided
        // should hit the network (nothing configured locally to serve it from) would otherwise
        // fail outright with `NSURLErrorDomain` -2000 ("can't load from network"), since
        // URLSession's own cache has nothing either and `.useProtocolCachePolicy` refuses to
        // fall through past that.
        //
        // Ignoring URLSession's cache unconditionally routes every request to the network,
        // where RequestDL's own cache/strategy logic already decided whether it should run at
        // all.
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        // That policy stops URLSession from reading its cache, not from writing to it: a response
        // that is cacheable was also being kept in the in-memory `URLCache` the ephemeral
        // configuration has, which nothing reads, and which `DataCache.removeAll()` does not clear.
        configuration.urlCache = nil

        // Off: how long a request may stay silent is `Internals.IdleDeadline`'s to decide, the
        // same way on every executor. `timeoutIntervalForRequest` counts time the application
        // spent suspending the transfer, and has no value for "never" other than a very large one.
        configuration.timeoutIntervalForRequest = TimeInterval(Int64.max) / 1_000_000_000

        // Also enforced up front by `Internals.NetworkPathGate`, which is what turns a refusal
        // into a `NetworkAvailabilityError` before anything is sent. This is the part the gate
        // can't do: `URLSession` keeps enforcing them for the whole transfer, so a connection
        // that moves to a path the caller refused right after that check doesn't carry on over it.
        // Only written when configured: absence stays absence.
        if let allowsCellularAccess {
            configuration.allowsCellularAccess = allowsCellularAccess
        }

        if let allowsExpensiveNetworkAccess {
            configuration.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        }

        if let allowsConstrainedNetworkAccess {
            configuration.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        }

        #if canImport(Network)
        // Always written, so `.urlSession` has the same TLS 1.2 floor as `.nio` and
        // `.nioTransportServices` whatever the system's default is. That default was TLS 1.2 on
        // macOS 27.2, but RequestDL supports older systems, and an App Transport Security
        // exception can lower what a session accepts.
        configuration.tlsMinimumSupportedProtocolVersion =
            (secureConnection?.resolvedMinimumTLSVersion ?? Internals.SecureConnection.baselineMinimumTLSVersion)
            .urlSessionProtocolVersion

        if let maximumTLSVersion = secureConnection?.maximumTLSVersion {
            configuration.tlsMaximumSupportedProtocolVersion = maximumTLSVersion.urlSessionProtocolVersion
        }
        #endif

        // `concurrentHTTP1ConnectionsPerHostSoftLimit`'s direct counterpart under
        // `.nio`/`.nioTransportServices` (see `build()` above and `Internals.ConnectionPool
        // .build()`). Has a real `URLSessionConfiguration` equivalent, so it isn't listed in
        // `urlSessionIncompatibilityReasons()`; without mapping it here too, a caller's
        // `Session.maximumConnectionsPerHost(_:)` would silently do nothing under `.urlSession`,
        // the *default* executor on Darwin. Only written when actually configured, since absence
        // must stay absence, not get retuned to `Internals.ConnectionPool`'s own default (8), which
        // differs from `URLSessionConfiguration`'s (6).
        if let concurrentHTTP1ConnectionsPerHostSoftLimit = connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit {
            configuration.httpMaximumConnectionsPerHost = concurrentHTTP1ConnectionsPerHostSoftLimit
        }

        // Same reasoning for `multipathServiceType`'s `enableMultipath` counterpart, but
        // `URLSessionConfiguration.multipathServiceType` itself is only available on iOS (which
        // Mac Catalyst compiles as, via `targetEnvironment(macCatalyst)`), as confirmed by compiler
        // diagnostics rather than Apple's platform-availability docs, which list a broader
        // iOS/tvOS/watchOS/visionOS/Catalyst set: `'multipathServiceType' is unavailable in tvOS`
        // (and the same for watchOS/visionOS). `HTTPClient.Configuration`'s `enableMultipath`, by
        // contrast, is available everywhere. `Session.multipathServiceType(_:)` itself carries no
        // platform gate, so a caller setting it on any platform other than iOS must keep silently
        // doing nothing under `.urlSession` there specifically, since there is no API to map onto.
        #if os(iOS)
        configuration.multipathServiceType = multipathServiceType.urlSessionServiceType
        #endif

        return configuration
    }
}

#if os(iOS)
extension Internals.MultipathServiceType {

    fileprivate var urlSessionServiceType: URLSessionConfiguration.MultipathServiceType {
        switch self {
        case .none: return .none
        case .handover: return .handover
        case .interactive: return .interactive
        case .aggregate: return .aggregate
        }
    }
}
#endif

#endif
