//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// `SystemProxy` follows the proxy the operating system is configured to use.
///
/// The underlying HTTP client has no proxy discovery of its own, so by default a proxy set in
/// System Settings, in the Wi-Fi configuration of a device, or through the `http_proxy` family of
/// environment variables is ignored. Declaring this property opts a request into it.
///
/// ```swift
/// DataTask {
///     BaseURL("example.com")
///     SystemProxy()
/// }
/// ```
///
/// This is what makes an interception proxy such as Proxyman or Charles see the traffic, since
/// both work by installing themselves as the system proxy.
///
/// > Important: Interception proxies also re-sign TLS with their own certificate authority. The
/// TLS stack used here does not read the system keychain, so trusting the authority on the device
/// is not enough on its own: point ``TrustRoots`` at the proxy's certificate as well.
///
/// > Important: On the platforms that read the `http_proxy` family of environment variables
/// (everything but Apple's), the proxy URL's scheme must be `http` or a SOCKS one (`socks`,
/// `socks4`, `socks4a`, `socks5`, `socks5h`); the user name and the password in it are
/// percent-decoded once, as curl does. An `https://` proxy, or any other scheme, fails the
/// request with an ``UnsupportedProxySchemeError`` instead of being spoken to in plaintext, with
/// its `CONNECT` request and credentials unencrypted, or being skipped. There is no TLS
/// connection to a proxy here, and a declared ``Proxy`` has none either, so the remedy is a
/// proxy that listens for plain HTTP, named with `http://` (`https_proxy=http://proxy.corp:3128`).
/// A value with no scheme (`proxy.corp:3128`) is an HTTP proxy, as in curl. A proxy with no port
/// (`http://proxy.corp`) is on port 8080 for HTTP and 1080 for SOCKS, where curl uses 1080 for
/// both and ``CURLTask`` follows curl: write the port.
///
/// > Note: Which environment variables are read is close to curl's, with these differences, for
/// the platforms that read them. A request reads the first of these that is set to a value:
/// `https_proxy` and `HTTPS_PROXY` for an `https` URL, `http_proxy` and `HTTP_PROXY` for every
/// other URL, then `all_proxy` and `ALL_PROXY` for both. `HTTP_PROXY` is one curl never reads;
/// it is ignored when the `REQUEST_METHOD` variable is set, which is Python's rule, to keep a CGI
/// server's request header from choosing the proxy.
///
/// A variable that is set but empty counts as not set, as in curl: `https_proxy=` with
/// `HTTPS_PROXY=http://proxy:3128` uses that proxy, and `no_proxy` and `NO_PROXY` follow the same
/// rule. With every variable unset or empty, the connection is direct.
///
/// A `socks4` or `socks4a` proxy is spoken to as SOCKS5, so one that only speaks SOCKS4 fails the
/// handshake, and every SOCKS proxy is given the destination as a name to resolve itself, which is
/// curl's `socks5h`.
///
/// > Note: An explicit ``Proxy`` takes precedence. Declaring both leaves the explicit one in
/// effect.
///
/// > Note: The system's answer (the bypass list or the PAC script included) is asked once, for the
/// destination of the first request: with a ``URLOverride``, the one the request is rewritten to.
/// The hops of a redirect are not asked again, so a redirect to a host the system would have
/// routed differently (directly, or through another proxy) goes the same way as the first
/// request. This holds for any redirect, with or without a ``URLOverride``.
///
/// > Note: Proxy auto configuration (a PAC script) is evaluated (fetched and run as JavaScript
/// against the request's URL), with results cached briefly per script and origin (scheme, host
/// and port) so a burst of requests to the same host doesn't re-fetch and re-evaluate the same
/// script for each one. Unlike a browser, the script only sees the origin: the path and query of
/// the URL are dropped, for `http` as for `https`, so a script that routes on them
/// (`shExpMatch(url, "http://host/api/*")`) will not match. Routing on the host or the port is
/// unaffected. A PAC script that's unreachable, or fails to evaluate, resolves to a
/// direct connection and a warning in the log by default, which on a network that requires a
/// proxy sends the request around it.
///
/// A script that answers with a proxy this system cannot use is a failure too, and not a direct
/// connection: `HTTPS host:port`, `SOCKS4` and `SOCKS5` are such answers (the system understands
/// `PROXY`, `SOCKS` and `DIRECT`), and so is a proxy port that is not from 1 to 65535. Only a script
/// that says `DIRECT`, or lists it after the ones that cannot be used (`SOCKS5 gw:1080; DIRECT`),
/// goes direct. The same holds when the system's own settings name nothing but such a proxy, and
/// when they give the script inline instead of as a URL, which is not supported: ``PACFailurePolicy``
/// decides what each of these does. A script that keeps timing out is asked less and less often
/// (after the first timeout it is left alone for the failure lifetime, then twice as long, up to five
/// minutes), because the system cannot stop one that loops and leaves it running. Declare ``PACFailurePolicy/fail`` to fail the request
/// instead, with a ``ProxyAutoConfigurationError``, or use the last answer the script gave:
///
/// ```swift
/// DataTask {
///     BaseURL("example.com")
///     SystemProxy(onPACFailure: .fail)
/// }
///
/// DataTask {
///     BaseURL("example.com")
///     SystemProxy(onPACFailure: .lastKnown(orElse: .fail))
/// }
/// ```
public struct SystemProxy: Property {

    /// What a request does when the PAC script that decides its proxy cannot be fetched or run.
    public enum PACFailurePolicy: Sendable, Hashable {

        /// What to do when there is no last answer to fall back on.
        public enum Fallback: Sendable, Hashable {

            /// Send the request directly, and report it in the log.
            case direct

            /// Fail the request with a ``ProxyAutoConfigurationError``.
            case fail
        }

        /// Send the request directly, and report it in the log. This is the default.
        case direct

        /// Fail the request with a ``ProxyAutoConfigurationError``.
        case fail

        /// Use the last answer the script gave for this URL, and report it in the log; and when
        /// the script never answered, do what `orElse` says.
        ///
        /// The answer is kept in memory for the life of the process, so it can be old, and it is
        /// not there after a launch. A script that is down from the first request has no answer to
        /// fall back on.
        case lastKnown(orElse: Fallback)

        var internalPolicy: Internals.SystemProxyResolver.PACFailurePolicy {
            switch self {
            case .direct:
                return .direct

            case .fail:
                return .fail

            case .lastKnown(let fallback):
                switch fallback {
                case .direct:
                    return .lastKnown(orElse: .direct)

                case .fail:
                    return .lastKnown(orElse: .fail)
                }
            }
        }
    }

    private struct Node: PropertyNode {

        let pac: Internals.SystemProxyResolver.PACOptions

        func make(_ make: inout Make) async throws {
            // Only a request, not a resolution. Which proxy the system would use depends on the
            // URL, and the URL is only complete once every property has had its turn, so the
            // answer is looked up at the end of the build rather than here.
            make.resolvesSystemProxy = true
            make.systemProxyPAC = pac
        }
    }

    // MARK: - Public properties

    /// Returns an exception since `Never` is a type that can never be constructed.
    public var body: Never {
        bodyException()
    }

    // MARK: - Internal properties

    let pac: Internals.SystemProxyResolver.PACOptions

    // MARK: - Inits

    /// Initializes a new instance that follows the system's proxy configuration.
    public init() {
        self.pac = .init()
    }

    /// Initializes a new instance that follows the system's proxy configuration.
    ///
    /// - Parameters:
    ///   - onPACFailure: What to do when the system's proxy is a PAC script that cannot be
    ///   fetched or run.
    ///   - evaluationTimeout: How long fetching and running a PAC script may take. 30 seconds by
    ///   default, because a script is often hosted on a slow internal server. A request that
    ///   arrives while another one is already evaluating the same script waits for that
    ///   evaluation, and so for its timeout. A timeout of zero makes every evaluation fail at
    ///   once. It must not be negative.
    ///   - failureLifetime: How long a failure is remembered. Until it passes, requests do not ask
    ///   the script again: they get the failure, at once, instead of each waiting out the
    ///   evaluation. 10 seconds by default. Zero remembers nothing, and every request asks the
    ///   script itself. It must not be negative.
    ///
    /// A negative `evaluationTimeout` or `failureLifetime` is a mistake in the code that wrote it
    /// and traps, like a negative ``Timeout``.
    public init(
        onPACFailure: PACFailurePolicy,
        evaluationTimeout: UnitTime = .seconds(30),
        failureLifetime: UnitTime = .seconds(10)
    ) {
        precondition(
            evaluationTimeout >= .zero,
            "evaluationTimeout cannot be negative, got \(evaluationTimeout.nanoseconds) ns."
        )

        precondition(
            failureLifetime >= .zero,
            "failureLifetime cannot be negative, got \(failureLifetime.nanoseconds) ns."
        )

        self.pac = .init(
            onFailure: onPACFailure.internalPolicy,
            evaluationTimeout: Double(evaluationTimeout.nanoseconds) / 1_000_000_000,
            failureLifetime: failureLifetime.nanoseconds
        )
    }

    // MARK: - Public static methods

    /// This method is used internally and should not be called directly.
    public static func _makeProperty(
        property: _GraphValue<SystemProxy>,
        inputs: _PropertyInputs
    ) async throws -> _PropertyOutputs {
        property.assertPathway()
        return .leaf(Node(pac: property.pac))
    }
}
