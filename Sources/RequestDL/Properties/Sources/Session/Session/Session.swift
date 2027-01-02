//
// See LICENSE for this package's licensing information.
//

import Metrics
import RequestDLInternals
import Tracing

#if canImport(NIOCore)
import NIOCore
#endif

/// The Session object is used to set various properties related to the request context.
///
/// By using this object, we can centralize the creation of a single type of session to be used
/// in all requests.
///
/// ```swift
/// struct MyAppConfiguration: Property {
///
///     var body: some Property {
///         Session()
///             .waitsForConnectivity(true)
///
///         Timeout(10)
///     }
/// }
/// ```
///
/// ## What a session does when it says nothing
///
/// - **Redirects** are followed, up to 20 of them and never back to a URL already visited, on
///   every executor. That is what `URLSession`, OkHttp and the Fetch standard follow. A longer chain
///   fails with ``RedirectError`` (``RedirectError/Reason/limitReached``); see
///   ``enableRedirectFollow(max:allowCycles:)`` for asking for more, or for none.
/// - **Decompression** is off. `.urlSession` asks for `Accept-Encoding: identity` when the request
///   sets none, and `.nio` and `.nioTransportServices` send no `Accept-Encoding` at all, so a
///   server that compresses by default sends the full size. ``decompressionAlgorithms(_:limit:)``
///   turns it on.
/// - **`User-Agent`**: `.nio` and `.nioTransportServices` send RequestDL's default
///   (`app/version OS/version`, or `app OS/version` when the application has no version), which is
///   what ``UserAgentHeader/init()`` writes, unless the request has a `User-Agent` of its own.
///   `.urlSession` sends the system's (`app/version CFNetwork/… Darwin/…`) in its place. A
///   `User-Agent` of your own is sent as you wrote it on every executor, whatever the case of the
///   header name. There is no option to send none, and an empty value is not one.
public struct Session: Property {

    private struct Node: PropertyNode {

        let configuration: (@Sendable (inout Internals.Session.Configuration) -> Void)?
        let provider: SessionProvider

        func make(_ make: inout Make) async throws {
            configuration?(&make.sessionConfiguration)
            make.provider = provider
        }
    }

    // MARK: - Public properties

    /// Returns an exception since `Never` is a type that can never be constructed.
    public var body: Never {
        bodyException()
    }

    // MARK: - Internal properties

    private(set) var configuration: (@Sendable (inout Internals.Session.Configuration) -> Void)?
    let provider: SessionProvider

    // MARK: - Inits

    /// Initializes a new Session object.
    public init() {
        provider = .shared
    }

    ///
    /// Initializes a new Session object with a custom identifier and number of threads.
    ///
    /// - Parameters:
    ///    - identifier: A custom identifier for the session.
    ///    - numberOfThreads: The number of threads to use for the session. Defaults to 1.
    ///
    public init(
        _ identifier: String,
        numberOfThreads: Int = 1
    ) {
        provider = .identified(identifier, numberOfThreads: numberOfThreads)
    }

    #if canImport(NIOCore)
    /// Initializes a new Session object backed by a caller-supplied `EventLoopGroup`.
    ///
    /// Only meaningful for the `.nio`/`.nioTransportServices` executors: this initializer
    /// doesn't exist at all in a build where NIO isn't available.
    public init(_ customLoopGroup: NIOCore.EventLoopGroup) {
        provider = .custom(customLoopGroup)
    }
    #endif

    // MARK: - Public static methods

    /// This method is used internally and should not be called directly.
    public static func _makeProperty(
        property: _GraphValue<Session>,
        inputs: _PropertyInputs
    ) async throws -> _PropertyOutputs {
        property.assertPathway()
        return .leaf(
            Node(
                configuration: property.configuration,
                provider: property.provider
            )
        )
    }

    // MARK: - Public methods

    ///
    /// Set whether the session should wait for connectivity before making a request.
    ///
    /// Checked once, right before the request is dispatched, against the device's current
    /// network path: the same way `URLSession`'s own `waitsForConnectivity` only covers a
    /// task's initial connection phase, never a network change mid-transfer. Effective across
    /// every executor.
    ///
    /// - Parameter flag: `true` to wait for connectivity or `false` to not wait for it.
    /// - Returns: The modified `Session` instance with the waiting for connectivity flag configured.
    ///
    public func waitsForConnectivity(_ flag: Bool) -> Self {
        edit { $0.waitsForConnectivity = flag }
    }

    ///
    /// Set whether the session may send requests over a cellular network path.
    ///
    /// Enforced with a pre-flight check against the device's current network path, mirroring
    /// `URLSessionConfiguration.allowsCellularAccess`. See ``NetworkAvailabilityError``.
    ///
    /// - Parameter flag: `true` to allow cellular access, `false` to require a non-cellular path.
    /// - Returns: The modified `Session` instance with the cellular-access flag configured.
    ///
    public func allowsCellularAccess(_ flag: Bool) -> Self {
        edit { $0.allowsCellularAccess = flag }
    }

    ///
    /// Set whether the session may send requests over an expensive network path (for example, a
    /// personal hotspot or a metered connection).
    ///
    /// Enforced with a pre-flight check against the device's current network path, mirroring
    /// `URLSessionConfiguration.allowsExpensiveNetworkAccess`. See ``NetworkAvailabilityError``.
    ///
    /// - Parameter flag: `true` to allow expensive access, `false` to require a non-expensive path.
    /// - Returns: The modified `Session` instance with the expensive-access flag configured.
    ///
    public func allowsExpensiveNetworkAccess(_ flag: Bool) -> Self {
        edit { $0.allowsExpensiveNetworkAccess = flag }
    }

    ///
    /// Set whether the session may send requests over a constrained network path (for example,
    /// when the user has enabled Low Data Mode).
    ///
    /// Enforced with a pre-flight check against the device's current network path, mirroring
    /// `URLSessionConfiguration.allowsConstrainedNetworkAccess`. See ``NetworkAvailabilityError``.
    ///
    /// - Parameter flag: `true` to allow constrained access, `false` to require an unconstrained path.
    /// - Returns: The modified `Session` instance with the constrained-access flag configured.
    ///
    public func allowsConstrainedNetworkAccess(_ flag: Bool) -> Self {
        edit { $0.allowsConstrainedNetworkAccess = flag }
    }

    #if canImport(NIOCore)
    ///
    /// Sets which HTTP versions the session may negotiate.
    ///
    /// ``HTTPVersion/http1Only`` keeps every HTTPS connection on HTTP/1.1, by not offering `h2`
    /// during the TLS handshake. ``HTTPVersion/automatic`` offers both and lets the server pick.
    /// This replaces ``SecureConnection/applicationProtocols(_:)``, which could not do this
    /// reliably: AsyncHTTPClient rewrites the ALPN list of every HTTPS connection from this
    /// setting alone.
    ///
    /// - Important: ``HTTPVersion/http1Only`` is treated as incompatible with
    /// ``Session/Executor/urlSession``, which cannot opt out of HTTP/2: automatic executor
    /// resolution skips it in favor of a NIO-based executor, and pinning to `.urlSession` via
    /// ``requiredExecutor(_:)`` throws ``ExecutorRequirementError``. ``HTTPVersion/automatic``
    /// has no such effect. Unavailable in a build without NIO, where no executor could honor
    /// ``HTTPVersion/http1Only``.
    ///
    /// - Parameter version: The HTTP version policy to use.
    /// - Returns: The modified `Session` instance with the HTTP version configured.
    ///
    public func httpVersion(_ version: HTTPVersion) -> Self {
        edit { $0.httpVersion = version.build() }
    }
    #endif

    ///
    /// Configures multipath TCP for the session, mirroring `URLSessionConfiguration.multipathServiceType`.
    ///
    /// Under ``Session/Executor/urlSession`` the distinction between ``MultipathServiceType/handover``,
    /// ``MultipathServiceType/interactive`` and ``MultipathServiceType/aggregate`` is carried through
    /// as-is. Under ``Session/Executor/nio``/``Session/Executor/nioTransportServices`` it collapses to
    /// AsyncHTTPClient's on/off `enableMultipath`, which has no equivalent distinction, so every case
    /// other than ``MultipathServiceType/none`` simply enables multipath.
    ///
    /// - Note: `URLSession` exposes multipath on iOS, iPadOS, Mac Catalyst and visionOS only; Apple
    /// declares the property unavailable on macOS, tvOS and watchOS. On those three this modifier has
    /// no effect under `.urlSession`, since there is no API to carry it, while the NIO executors still
    /// honor it.
    ///
    /// - Parameter type: The multipath service type to use.
    /// - Returns: The modified `Session` instance with multipath configured.
    ///
    public func multipathServiceType(_ type: MultipathServiceType) -> Self {
        edit { $0.multipathServiceType = type.build() }
    }

    ///
    /// Reports the DNS lookup of new connections in ``TaskResult/metrics``, under
    /// ``Session/Executor/nio``.
    ///
    /// AsyncHTTPClient cannot observe SwiftNIO's default resolver, so reporting the lookup makes it resolve
    /// host names with its own implementation of the same thing (`getaddrinfo`, run off the event loop). That
    /// changes how names are resolved for every request of this session, which is why it is off by default.
    /// While it is off, ``RequestMetrics/Connection/domainLookup`` is `nil` for requests made with
    /// ``Session/Executor/nio``.
    ///
    /// - Note: It has no effect on ``Session/Executor/urlSession`` and
    /// ``Session/Executor/nioTransportServices``, which report the lookup by themselves.
    ///
    /// - Parameter enabled: Whether the DNS lookup is reported.
    /// - Returns: The modified `Session` instance.
    ///
    public func collectDNSMetrics(_ enabled: Bool = true) -> Self {
        edit { $0.collectDNSMetrics = enabled }
    }

    ///
    /// Enable the usage of Network framework on Apple Platforms when compatible.
    ///
    /// Currently AsyncHTTPClient doesn't provide full compatibility to Apple's Network Framework.
    /// The main issue is when using secure connection settings its bridge into
    /// `sec_protocol_options` has no counterpart for (a multi-certificate mTLS chain, cipher
    /// suites, a key logger, PSK, and so on).
    ///
    /// When the session's ``SecureConnection`` carries any such setting, this flag is silently
    /// ignored and the session falls back to plain SwiftNIO instead of failing or dropping the
    /// incompatible setting: whichever secure-connection settings were configured still apply in
    /// full, just over a different transport. ``SPKIPinning``, additional trust roots, revocation
    /// checking and trust-decision observers are not among them: they are enforced under Network
    /// framework too, through a custom trust evaluation.
    ///
    /// - Note: Deprecated in favor of ``preferredExecutor(_:)``, specifically
    /// `.preferredExecutor(.nioTransportServices)`, which is wired into the same live decision
    /// this flag drives. `enableNetworkFramework(true)` keeps working exactly as before: it's
    /// treated as an *implicit* `preferredExecutor(.nioTransportServices)` whenever nothing else
    /// already set a preference, so this deprecation doesn't silently change which transport an
    /// existing caller gets. An explicit `preferredExecutor` (any case) still overrides that
    /// implicit one. New code should call `preferredExecutor(.nioTransportServices)` directly
    /// rather than lean on this shim.
    ///
    /// - Parameter enabled: The flag to enable the Network framework
    /// - Returns: A modified property with Network framework enabled.
    ///
    @available(
        *,
        deprecated,
        message:
            "Use .preferredExecutor(.nioTransportServices) instead. enableNetworkFramework(true) already resolves to exactly that internally, so existing behavior is unchanged -- this now exists only for source compatibility."
    )
    public func enableNetworkFramework(_ enabled: Bool = true) -> Self {
        edit { $0.enableNetworkFramework = enabled }
    }

    ///
    /// Prefers `executor` for this session's requests, among whichever executors the rest of its
    /// configuration is already compatible with.
    ///
    /// This is a tiebreaker, not an override: it never forces an executor onto a configuration
    /// that can't actually run on it. For example, preferring ``Session/Executor/nioTransportServices``
    /// on a session that also sets `PSKIdentityResolver` (unsupported under Network.framework)
    /// has no effect: that field already rules `.nioTransportServices` out on its own, so
    /// resolution falls through to whatever is next in line. If you need a guarantee instead of a
    /// hint (so an incompatible configuration fails loudly instead of silently landing somewhere
    /// else), use ``requiredExecutor(_:)``.
    ///
    /// - Parameter executor: The executor to prefer when this session's configuration supports it.
    /// - Returns: The modified `Session` instance with the executor preference configured.
    ///
    public func preferredExecutor(_ executor: Session.Executor) -> Self {
        edit { $0.preferredExecutor = executor.build() }
    }

    ///
    /// Pins this session to `executor`, failing the request rather than silently falling back
    /// when the rest of its configuration can't actually run on it.
    ///
    /// Unlike ``preferredExecutor(_:)``, this is a guarantee: if any configured field is
    /// unsupported under `executor` (a client certificate under `.nioTransportServices`, a
    /// bearer-token proxy authorization under `.urlSession`, and so on), the request throws
    /// ``ExecutorRequirementError``
    /// instead of quietly running on a different executor than the one you pinned. Useful for
    /// debugging, benchmarking a specific transport, or a deployment target where only one
    /// executor is actually viable and a silent fallback would hide a real misconfiguration.
    ///
    /// Pinning to ``Session/Executor/urlSession`` with a client certificate configured
    /// (``Certificate``/``PrivateKey`` on ``SecureConnection``) has one further requirement
    /// ``ExecutorRequirementError`` can't check ahead of time: the certificate and the private key
    /// have to form a `URLSession`-presentable identity (the key is the certificate's, in a
    /// supported format). A request whose pair does not throws ``ClientIdentityError`` instead.
    /// The identity is built in memory, so no Keychain Sharing capability or signed app is needed.
    /// See <doc:Using-a-Client-Certificate-with-URLSession> for the walkthrough. This also applies
    /// without pinning anything, since `.urlSession` is already ``preferredExecutor(_:)``'s own
    /// default choice on Darwin whenever the rest of the configuration supports it.
    ///
    /// A `SecureConnection` minimum or maximum TLS version is neither caught nor dropped under
    /// `.urlSession`: both are carried through as
    /// `URLSessionConfiguration.tlsMinimumSupportedProtocolVersion`/
    /// `tlsMaximumSupportedProtocolVersion`, so pinning to `.urlSession` with either configured
    /// simply works. App Transport Security
    /// (<doc:Configuring-App-Transport-Security-for-URLSession>) remains the right tool for policy
    /// you want applied process-wide rather than per-session, but it is not required for these.
    /// An ALPN protocol list, which has no `URLSession` equivalent at all, *is* caught: it throws
    /// `ExecutorRequirementError` like any other incompatible field.
    ///
    /// ```swift
    /// struct MyRequest: Property {
    ///     var body: some Property {
    ///         BaseURL("api.example.com")
    ///         Session().requiredExecutor(.urlSession)
    ///     }
    /// }
    /// ```
    ///
    /// - Parameter executor: The executor this session's configuration must be compatible with.
    /// - Returns: The modified `Session` instance with the executor requirement configured.
    ///
    public func requiredExecutor(_ executor: Session.Executor) -> Self {
        edit { $0.requiredExecutor = executor.build() }
    }

    ///
    /// Configures the maximum number of connections per host for the session.
    ///
    /// It maps onto AsyncHTTPClient's `concurrentHTTP1ConnectionsPerHostSoftLimit` under
    /// ``Session/Executor/nio``/``Session/Executor/nioTransportServices`` and onto
    /// `URLSessionConfiguration.httpMaximumConnectionsPerHost` under ``Session/Executor/urlSession``.
    /// AsyncHTTPClient treats it as a soft limit it may exceed, `URLSession` as a hard one; that is
    /// as close as the two transports get. Leaving it unset keeps each transport's own default
    /// rather than imposing one on the other.
    ///
    /// Over HTTP/2 the two NIO executors do not use it: they keep one connection to an origin and
    /// open as many streams on it as the server allows (`SETTINGS_MAX_CONCURRENT_STREAMS`), so
    /// this limits nothing there. To cap how many requests run at once, whatever the protocol, use
    /// ``Session/maximumConcurrentConnections(_:)``.
    ///
    /// - Parameter maximum: The maximum number of connections per host.
    /// - Returns: The modified `Session` instance with the maximum connections per host configured.
    ///
    public func maximumConnectionsPerHost(_ maximum: Int) -> Self {
        edit { $0.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = maximum }
    }

    ///
    /// Caps how many requests may be in flight at once, across every host, from the moment a
    /// request is asked to execute until it completes.
    ///
    /// Unlike ``maximumConnectionsPerHost(_:)``, which is a per-host soft limit that AsyncHTTPClient
    /// may exceed, this is an exact cap: once it is reached, further requests wait in line for a
    /// slot to free up rather than opening another connection. A request that is cancelled while
    /// it waits leaves the line without taking a slot. The wait is not idle time: the read
    /// ``Timeout`` of a request starts when it leaves the line, and not before. A
    /// ``Timeout/Source/resource`` timeout covers the whole execution, the wait included.
    ///
    /// ## What shares a cap
    ///
    /// A cap belongs to a session provider and to the limit it is declared with, not to the
    /// `Session` value you wrote: a `Session` is built again for every request, so there is no
    /// object for a cap to belong to. Every request of the process that goes through the same
    /// provider and declares the same limit counts against one cap. Two providers are the same
    /// when they are:
    ///
    /// - the default one (`Session()`);
    /// - one with the same identifier and the same `numberOfThreads` (`Session("name")`; the same
    ///   identifier with another number of threads is another provider, with a cap of its own);
    /// - one on the same custom event loop group.
    ///
    /// Nothing else about the sessions matters: not how they are configured, and not whether they
    /// can share a client. A session with a ``redirectStrategy(_:)`` or an ``onRedirect(_:)``
    /// handler, which gets a client for every request, is held to the same cap as any other.
    ///
    /// That is what makes `Session().maximumConcurrentConnections(4)` a cap on every request of an
    /// app that uses it. It also means two things to keep in mind:
    ///
    /// - Code you do not own that uses `Session()` with the same limit, a library for instance,
    ///   waits in the same line.
    /// - A request that stays in flight for a long time (a stream, a long poll) holds its slot the
    ///   whole time, and the others that share the cap wait behind it.
    ///
    /// When either is a problem, give the requests that need a cap of their own a provider of their
    /// own (`Session("name")`), or declare a limit nothing else uses.
    ///
    /// Background downloads (`BackgroundDownloads`) are not held to the cap: they are run by a
    /// session of their own, outside of the providers, and neither count against it nor wait for it.
    ///
    /// ## Different limits
    ///
    /// Requests of one provider that declare *different* limits are held to the limit each of
    /// them declares, and the limits do not count against each other: with
    /// `maximumConcurrentConnections(2)` on some requests and `maximumConcurrentConnections(5)` on
    /// others, up to two of the first and up to five of the second are in flight at once, seven
    /// together. A request that declares no limit is never held back, and does not count against
    /// one that does. A cap lives for as long as some request is using it, and is dropped with the
    /// last one.
    ///
    /// A resumable download that loses its connection while it is suspended gives its slot back
    /// until it is resumed, and waits for one again before it reconnects.
    ///
    /// - Parameter maximum: The maximum number of requests that may be in flight at once among the
    /// ones that share this cap (see "What shares a cap"). A value of zero or less means no limit.
    /// - Returns: The modified `Session` instance with the concurrency limit configured.
    ///
    public func maximumConcurrentConnections(_ maximum: Int) -> Self {
        edit { $0.maximumConcurrentConnections = maximum }
    }

    ///
    /// Disables redirect for the session.
    ///
    /// Without this, or ``enableRedirectFollow(max:allowCycles:)``, a session follows up to 20
    /// redirects on every executor. With it, the `3xx` response is the result.
    ///
    /// - Returns: The modified `Session` instance with redirect disabled.
    ///
    public func disableRedirect() -> Self {
        edit { $0.redirectConfiguration = .disallow }
    }

    ///
    /// Enables redirect follow for the session.
    ///
    /// A session that does not call this, or ``disableRedirect()``, follows up to 20 redirects and
    /// does not allow cycles (`max: 20, allowCycles: false`), on every executor: what `URLSession`,
    /// OkHttp and the Fetch standard follow on their own (curl follows 50). A longer chain fails
    /// with a ``RedirectError`` whose reason is ``RedirectError/Reason/limitReached``.
    ///
    /// ## No limit
    ///
    /// There is no value that means "no limit": `0` fails at the first redirect, and `max` is the
    /// number of redirects followed. To ask for none of your own, pass `Int.max`. How far that goes depends
    /// on the executor:
    ///
    /// - `.nio` and `.nioTransportServices` follow a chain of any length. With `allowCycles: true`
    ///   a loop is followed for as long as the server keeps redirecting, bounded only by the
    ///   request's `Timeout`.
    /// - `.urlSession` stops at the 20th redirect whatever `max` is, because that is the system's
    ///   own limit and it cannot be raised: the 21st fails with a ``RedirectError`` whose reason
    ///   is ``RedirectError/Reason/limitReached``, the same error as when `max` is reached, not the
    ///   system's (`NSURLErrorHTTPTooManyRedirects`). A chain longer than 20 needs the NIO
    ///   executors (``Session/requiredExecutor(_:)``), or a ``redirectStrategy(_:)`` that
    ///   answers `.doNotFollow` and follows the `Location` itself.
    ///
    /// > Note: A `Location` that is not an HTTP(S) URL is not followed, on any executor, and the `3xx`
    /// > response is the result. That covers one that is not a URL at all (`http://[bad`,
    /// > `http://exa mple.com/`) and one with another scheme (`ftp:`, `mailto:`, `data:`). A
    /// > redirect strategy is not asked about it, so `.doNotFollow` cannot be needed to keep the
    /// > `3xx`. One exception on the `URLSession` executor: a `file:` `Location` is refused by the
    /// > system before this package is told of it, and the request fails with
    /// > `NSURLErrorDomain` code -1102.
    ///
    /// > Note: The user and password in a `Location` (`http://user:pw@host/path`) are followed as
    /// > the server wrote them, but they are never sent as credentials, and the URL of the response
    /// > leaves them out. A `401` that the redirected request meets is the response on every
    /// > executor. (`URLSession` used to answer it with them, and curl sends them up front.)
    ///
    /// > Note: A port must be a number from 0 to 65535. A `Location` with any other port
    /// > (`http://127.0.0.1:99999/`, `:65536`, a number too long to be one, `:12ab`) fails the
    /// > request on every executor with a ``RedirectError`` whose reason is
    /// > ``RedirectError/Reason/invalidURL``, and nothing is sent to that port.
    ///
    /// > On `.nio` and `.nioTransportServices`, AsyncHTTPClient 1.42.5 and later refuses it first,
    /// > and the package does too, so the rule does not depend on which fork is resolved. A
    /// > redirect strategy is not asked about such a `Location`, so `.doNotFollow` cannot keep its
    /// > `3xx`, which is what it does for a `Location` that is not a URL at all (see the note
    /// > above). A strategy that answers with such a port fails the request the same way.
    ///
    /// > The other places a URL comes from refuse it with their own error. When the request is
    /// > resolved: ``BaseURLError`` for a ``BaseURL``, ``FlexibleURLError`` for a ``FlexibleURL``,
    /// > and ``URLOverrideError`` for a ``URLOverride``.
    ///
    /// > When the request is built, right before it is sent: ``FlexibleURLError`` for a URL that
    /// > does not come from a property (a ``CURLTask`` command, the `Location` an upload answers
    /// > with), without the user, password, query or fragment of the URL. `host:` with no port,
    /// > `:0` and leading zeros are accepted.
    ///
    /// A `304` or `305` is never followed, with a `Location` or not, by any executor.
    ///
    /// > Important: When a redirect leaves the origin (scheme, host and port) of the request it
    /// redirects, `Authorization`, `Proxy-Authorization`, `Cookie`, `Origin` and an explicit `Host`
    /// are removed from it. Every other header is forwarded as it is, a custom API-key header such
    /// as `X-Api-Key`, `Api-Key` or `X-Auth-Token` included: they are not known to be credentials.
    /// To keep one from reaching another origin, mark it with ``Property/hiddenOnRedirect(_:)``
    /// (``RedirectHeaderScope``), or handle the redirect with ``redirectStrategy(_:)`` or
    /// ``onRedirect(_:)`` and remove it from the ``RedirectRequest`` you answer with.
    ///
    /// - Parameters:
    /// - max: The maximum number of redirects to follow.
    /// - allowCycles: Whether to allow redirect cycles or not.
    /// - Returns: The modified `Session` instance with redirect follow enabled.
    ///
    public func enableRedirectFollow(max: Int, allowCycles: Bool) -> Self {
        edit { $0.redirectConfiguration = .follow(max: max, allowCycles: allowCycles) }
    }

    ///
    /// Hands every redirect-eligible response to `strategy`, which decides whether (and how)
    /// to follow it, instead of the fixed count/cycle limit ``enableRedirectFollow(max:allowCycles:)``
    /// applies. See ``RedirectStrategy``.
    ///
    /// - Parameter strategy: The strategy that decides each redirect.
    /// - Returns: The modified `Session` instance with the redirect strategy configured.
    ///
    public func redirectStrategy(_ strategy: some RedirectStrategy) -> Self {
        edit { $0.redirectConfiguration = .strategy(InternalsRedirectStrategyAdapter(strategy: strategy)) }
    }

    ///
    /// Convenience over ``redirectStrategy(_:)`` for a policy that doesn't need its own type:
    /// every redirect-eligible response is handed to `handler`, which decides whether (and how)
    /// to follow it. See ``RedirectContext`` for what `handler` receives.
    ///
    /// - Parameter handler: The closure that decides each redirect.
    /// - Returns: The modified `Session` instance with the redirect strategy configured.
    ///
    public func onRedirect(
        _ handler: @escaping @Sendable (RedirectContext) throws -> RedirectDecision
    ) -> Self {
        redirectStrategy(ClosureRedirectStrategy(handler: handler))
    }

    ///
    /// Disables decompression for the session.
    ///
    /// This is already what a session does when it says nothing, on every executor. `.urlSession`
    /// asks for `Accept-Encoding: identity` when the request sets none, and `.nio` and
    /// `.nioTransportServices` send no `Accept-Encoding`. A server that compresses anyway is
    /// decoded by the system on `.urlSession` (it decodes gzip even when the request says
    /// `identity`), and left compressed, with its `Content-Encoding`, on the other two.
    ///
    /// The system's decoding on `.urlSession` is not bounded, and nothing here can bound it: see
    /// ``decompressionAlgorithms(_:limit:)``.
    ///
    /// - Returns: The modified `Session` instance with decompression disabled.
    ///
    public func disableDecompression() -> Self {
        edit { $0.decompression = .disabled }
    }

    ///
    /// Configures which `Content-Encoding`s this session can decode, replacing whatever was
    /// configured before.
    ///
    /// Without this a session decodes nothing and announces no compression (see
    /// ``disableDecompression()``): an API that serves JSON compressed is downloaded at its full
    /// size, which a plain `URLSession` or `OkHttp` would not do.
    ///
    /// ``Decompressor/gzip``/``Decompressor/deflate``/``Decompressor/brotliURLSessionOnly`` are
    /// placeholders for what the OS (`.urlSession`) or `async-http-client`
    /// (`.nio`/`.nioTransportServices`) already decode natively; RequestDL never reimplements
    /// them, and in the common case where `algorithms` contains only those, nothing in this
    /// package ever touches the response bytes at all.
    ///
    /// A genuinely custom `Decompressor` changes that on `.urlSession`: this session then sets
    /// `Accept-Encoding` itself and announces **only the custom algorithms**, never
    /// gzip/deflate/br, even if they're in the same list, so native compression is not requested in
    /// that configuration.
    ///
    /// How CFNetwork treats an `Accept-Encoding` the caller set isn't something this relies on
    /// (current systems decode a native encoding by themselves even then), so a native encoding
    /// that arrives anyway is unsolicited: it is not passed through, nor decoded, but fails with
    /// ``UnsupportedContentEncodingError`` like any other encoding outside the list.
    ///
    /// Use `.nio`/`.nioTransportServices` to have gzip/deflate and a custom algorithm announced
    /// together. Those have no such constraint: `async-http-client`'s own gzip/deflate handling can
    /// stay on alongside manual dispatch for whatever it leaves untouched, and `Accept-Encoding`
    /// announces the algorithms listed here, unless the request sets its own (sessions that list
    /// the same algorithms in another order share their connections, so the order is not promised).
    ///
    /// It decodes `gzip` and `deflate` whichever of them is listed, and decides from the first
    /// encoding a response names.
    ///
    /// On `.urlSession` the system decodes gzip, deflate and brotli bodies before this package
    /// reads them, whatever this list says, and nothing bounds the memory it spends: a 1 MB gzip
    /// body that decodes to 1 GiB had been decoded almost whole, and the process held about 2 GB
    /// while it was. That is the case with no decompression configured too. Where `.urlSession` is
    /// the executor (Apple platforms, unless another is required), use `requiredExecutor(.nio)`
    /// with a `limit` for servers you do not control.
    ///
    /// A ``DecompressionLimit/size(_:)`` still ends the delivery there: once more than that many
    /// decoded bytes have been delivered, the task is cancelled and the response fails with
    /// ``DecompressionError`` (``DecompressionError/Reason/limit``). The caller gets the first
    /// `limit` bytes and then the error. That bounds what the caller receives (the 1 GiB body above
    /// stops at the limit, not after 1 GiB), not what the system decoded before it was stopped, so
    /// the memory it spent is spent. A ``DecompressionLimit/ratio(_:)`` is not enforced on
    /// `.urlSession`: it needs the size of the body as it came over the wire, which the system does
    /// not report.
    ///
    /// The system does not check a gzip body as strictly as `.nio` does. On `.urlSession` a
    /// stream that is cut short, one with a wrong checksum or length, and one with bytes after it
    /// are delivered as a successful response, and when a body has several gzip members only the
    /// first is returned. `.nio` fails each of them with ``DecompressionError``.
    ///
    /// A response whose `Content-Encoding` matches none of the algorithms this session decodes
    /// itself throws ``UnsupportedContentEncodingError``, which is only reachable once this
    /// session has already taken over decoding itself, per the paragraphs above (on `.urlSession`
    /// those are only the custom algorithms).
    ///
    /// - Parameters:
    ///   - algorithms: The decompressors this session accepts. Passing `[]` is equivalent to
    ///   ``disableDecompression()``.
    ///   - limit: Bounds how far a body may expand, against a decompression bomb. A response that
    ///   passes it fails with ``DecompressionError`` (``DecompressionError/Reason/limit``).
    ///   `.nio`/`.nioTransportServices` apply it to their native gzip/deflate decoding as it
    ///   happens, for both kinds of limit. `.urlSession` applies only a ``DecompressionLimit/size(_:)``,
    ///   and only to the delivery of what the system has already decoded, as the paragraphs above
    ///   say. It has no effect on manually-dispatched algorithms, which are responsible for their
    ///   own limits, except in a ``BackgroundDownloadTask``, which decodes the downloaded file
    ///   itself and applies it to an algorithm of your own too.
    ///   The default is ``DecompressionLimit/none``, like most HTTP clients, because a ratio that
    ///   suits one API refuses another's highly compressible responses. Set
    ///   ``DecompressionLimit/size(_:)`` or ``DecompressionLimit/ratio(_:)`` when the responses
    ///   come from a server you do not control. A ``BackgroundDownloadTask`` that decodes with an
    ///   algorithm of your own bounds it with a ratio of 100 when this is ``DecompressionLimit/none``,
    ///   since it decodes on the system's own queue and writes to the user's disk; use
    ///   `.size(Int.max)` there to ask for no bound.
    /// - Returns: The modified `Session` instance with these decompression algorithms configured.
    ///
    public func decompressionAlgorithms(
        _ algorithms: [any Decompressor],
        limit: DecompressionLimit = .none
    ) -> Self {
        edit {
            $0.decompression =
                algorithms.isEmpty
                ? .disabled
                : .enabled(
                    algorithms: algorithms.map(InternalsDecompressionAlgorithmAdapter.init),
                    limit: limit.build()
                )
        }
    }

    ///
    /// Sets the tracer used to record distributed tracing spans for requests made through this
    /// session.
    ///
    /// When not set, no tracing is performed: the session uses a no-op tracer, regardless of
    /// whether some other part of the process has globally bootstrapped one via
    /// `InstrumentationSystem.bootstrap(_:)`. Tracing is opt-in per session, not ambient.
    ///
    /// - Parameter tracer: The tracer to use for this session.
    /// - Returns: The modified `Session` instance with the tracer configured.
    ///
    public func tracer(_ tracer: any Tracer) -> Self {
        edit { $0.tracer = tracer }
    }

    ///
    /// Gives the session a cookie jar: its requests are sent the cookies the jar holds for them,
    /// and the `Set-Cookie` headers of its responses, redirects included, are stored in it.
    ///
    /// When not set, the session has no cookies: nothing is stored and no `Cookie` header is
    /// added, on every executor. Cookies are opt-in, and owned by the ``CookieJar`` you pass, not
    /// by the session.
    ///
    /// A ``BackgroundDownloadTask`` is the exception: it runs in the system's own process, which
    /// has a cookie storage of its own and never uses the jar, so it refuses a session that has one
    /// instead of ignoring it, and without a jar that storage still applies there.
    ///
    /// Two sessions given the same jar share their cookies, and two given different jars never do,
    /// whatever else they have in common.
    ///
    /// - Parameter jar: The jar to read the cookies from and store them in.
    /// - Returns: The modified `Session` instance with the cookie jar configured.
    ///
    public func cookieJar(_ jar: CookieJar) -> Self {
        edit { $0.cookieStorage = jar.storage }
    }

    ///
    /// Sets the metrics factory RequestDL reports what it measured of each request to, through this
    /// session: how long it took, how much was sent and how much was received.
    ///
    /// When not set, nothing is reported: the session does not fall back to the factory the process
    /// may have bootstrapped with `MetricsSystem.bootstrap(_:)`. Reporting is opt-in per session,
    /// not ambient. To use the bootstrapped one, pass `MetricsSystem.factory`.
    ///
    /// See <doc:Emitting-metrics> for what is reported, and under which labels.
    ///
    /// - Parameter factory: The factory the measurements are created with.
    /// - Returns: The modified `Session` instance with the metrics factory configured.
    ///
    public func metricsFactory(_ factory: any MetricsFactory) -> Self {
        edit { $0.metricsFactory = factory }
    }

    // MARK: - Private properties

    private func edit(
        _ edit: @Sendable @escaping (inout Internals.Session.Configuration) -> Void
    ) -> Self {
        var mutableSelf = self
        mutableSelf.configuration = {
            configuration?(&$0)
            edit(&$0)
        }
        return mutableSelf
    }
}
