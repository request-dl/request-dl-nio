//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// An error thrown when `Session.requiredExecutor(_:)` pins a session to an ``Session/Executor``
/// its configuration cannot actually run on.
///
/// `RequestDLInternals`'s raw `Internals.IncompatibleExecutorConfigurationError` (the internal,
/// package-visible error) gets caught where the session bootstraps and rewrapped into this
/// type, following the same split `SecureFileError` uses for `Internals.SecureFileLoadError`.
public struct ExecutorRequirementError: Error, Sendable {

    /// One configuration field that keeps a session off the required executor.
    public enum Reason: Sendable, Hashable {
        case keyLogger
        case cipherSuites
        case cipherSuiteValues
        case renegotiationSupport
        case signingSignatureAlgorithms
        case verifySignatureAlgorithms
        case sendCANameList
        case shutdownTimeout
        case pskHint
        case pskIdentityResolver
        case dnsOverrideUnderURLSession
        case http1OnlyUnderURLSession
        case proxyConnectHeadersUnderURLSession
        case proxyBearerAuthorizationUnderURLSession
        case proxySOCKSCredentialsTooLongUnderURLSession
        case decompressionRequiresURLSession
        /// Not thrown any more, and deprecated: `.urlSession` applies the maximum TLS version
        /// through `tlsMaximumSupportedProtocolVersion`, so a maximum no longer rules that
        /// executor out. The case stays so that code that names it keeps compiling. A `switch`
        /// with a `default` can drop it; an exhaustive one cannot, because it stops compiling
        /// without it.
        @available(
            *,
            deprecated,
            message:
                "A maximum TLS version now runs on .urlSession, so this is never thrown. Add a default to your switch to drop it."
        )
        case maximumTLSVersionUnderURLSession
        case applicationProtocolsUnderURLSession

        /// Not thrown any more, and deprecated: a client certificate chain with intermediates is
        /// presented in full under `.nioTransportServices` (Network.framework), so it no longer
        /// rules that executor out. The case stays so that code that names it keeps compiling.
        /// A `switch` with a `default` can drop it; an exhaustive one cannot, because it stops
        /// compiling without it. `Internals.ExecutorIncompatibilityReason` no longer has a
        /// counterpart, so nothing maps to it.
        @available(
            *,
            deprecated,
            message:
                "A client certificate chain with intermediates now runs on .nioTransportServices, so this is never thrown. Add a `default` to your switch to drop it."
        )
        case multipleClientCertificatesUnderNetworkFramework

        /// Not thrown any more: a client certificate with a proxy runs on `.nioTransportServices`.
        /// The case stays so that code that names it keeps compiling.
        case clientIdentityWithProxyUnderNetworkFramework

        // MARK: - Deprecated cases

        // Naming a deprecated case from a function that is not deprecated is a warning, and the
        // warning cannot be silenced at the call. A witness that is itself deprecated can name the
        // case without one, and a generic call through the private protocol reaches it without a
        // warning either. The `switch` below stays exhaustive, so a new internal reason still
        // has to be mapped there.
        private static func deprecatedMaximumTLSVersion() -> Reason {
            func value<Source: DeprecatedReasons>(of type: Source.Type) -> Source {
                Source.legacyMaximumTLSVersion
            }
            return value(of: Reason.self)
        }

        // MARK: - Inits

        init(_ reason: Internals.ExecutorIncompatibilityReason) {
            switch reason {
            case .keyLogger:
                self = .keyLogger
            case .cipherSuites:
                self = .cipherSuites
            case .cipherSuiteValues:
                self = .cipherSuiteValues
            case .renegotiationSupport:
                self = .renegotiationSupport
            case .signingSignatureAlgorithms:
                self = .signingSignatureAlgorithms
            case .verifySignatureAlgorithms:
                self = .verifySignatureAlgorithms
            case .sendCANameList:
                self = .sendCANameList
            case .shutdownTimeout:
                self = .shutdownTimeout
            case .pskHint:
                self = .pskHint
            case .pskIdentityResolver:
                self = .pskIdentityResolver
            case .dnsOverrideUnderURLSession:
                self = .dnsOverrideUnderURLSession
            case .http1OnlyUnderURLSession:
                self = .http1OnlyUnderURLSession
            case .proxyConnectHeadersUnderURLSession:
                self = .proxyConnectHeadersUnderURLSession
            case .proxyBearerAuthorizationUnderURLSession:
                self = .proxyBearerAuthorizationUnderURLSession
            case .proxySOCKSCredentialsTooLongUnderURLSession:
                self = .proxySOCKSCredentialsTooLongUnderURLSession
            case .decompressionRequiresURLSession:
                self = .decompressionRequiresURLSession
            case .maximumTLSVersionUnderURLSession:
                self = Self.deprecatedMaximumTLSVersion()
            case .applicationProtocolsUnderURLSession:
                self = .applicationProtocolsUnderURLSession
            case .clientIdentityWithProxyUnderNetworkFramework:
                self = .clientIdentityWithProxyUnderNetworkFramework
            }
        }
    }

    // MARK: - Public properties

    /// The executor `Session.requiredExecutor(_:)` was pinned to.
    public let requiredExecutor: Session.Executor

    /// Every configuration field that conflicts with ``requiredExecutor``.
    public let reasons: [Reason]

    // MARK: - Inits

    init(_ error: Internals.IncompatibleExecutorConfigurationError) {
        self.requiredExecutor = Session.Executor(error.requiredExecutor)
        self.reasons = error.reasons.map(Reason.init)
    }
}

// MARK: - CustomStringConvertible

extension ExecutorRequirementError: CustomStringConvertible {

    public var description: String {
        #if canImport(NIOCore)
        """
        RequestDL could not honor .requiredExecutor(.\(requiredExecutor)) because this session's \
        configuration uses: \(reasons.map(\.description).joined(separator: ", ")). Use \
        .preferredExecutor(_:) instead to let RequestDL fall back automatically, or remove the \
        conflicting configuration.
        """
        #else
        """
        RequestDL could not run this request on .\(requiredExecutor) because this session's \
        configuration uses: \(reasons.map(\.description).joined(separator: ", ")). This build \
        has no other executor (the NIOTransport trait is off), so remove the conflicting \
        configuration or enable the trait.
        """
        #endif
    }
}

// MARK: - Reason.CustomStringConvertible

extension ExecutorRequirementError.Reason: CustomStringConvertible {

    public var description: String {
        switch self {
        case .keyLogger:
            return "a TLS key logger"
        case .cipherSuites:
            return "a custom OpenSSL cipher suite string"
        case .cipherSuiteValues:
            return "custom cipher suite values"
        case .renegotiationSupport:
            return "custom TLS renegotiation support"
        case .signingSignatureAlgorithms:
            return "custom signing signature algorithms"
        case .verifySignatureAlgorithms:
            return "custom verify signature algorithms"
        case .sendCANameList:
            return "sending the CA name list"
        case .shutdownTimeout:
            return "a custom TLS shutdown timeout"
        case .pskHint:
            return "a PSK hint"
        case .pskIdentityResolver:
            return "a PSK identity resolver"
        case .dnsOverrideUnderURLSession:
            return "a DNS override (unsupported under URLSession)"
        case .http1OnlyUnderURLSession:
            return "an HTTP/1-only version pin (unsupported under URLSession)"
        case .proxyConnectHeadersUnderURLSession:
            return "custom proxy CONNECT headers (unsupported under URLSession)"
        case .proxyBearerAuthorizationUnderURLSession:
            return "a bearer-token proxy authorization (unsupported under URLSession)"
        case .proxySOCKSCredentialsTooLongUnderURLSession:
            return "a SOCKS proxy username or password longer than 254 bytes (unsupported under URLSession)"
        case .decompressionRequiresURLSession:
            return
                "a decompression algorithm that only works under URLSession (unsupported under NIO/NIOTransportServices)"
        case .maximumTLSVersionUnderURLSession:
            return "a maximum TLS version (unsupported under URLSession)"
        case .applicationProtocolsUnderURLSession:
            return "an ALPN application protocol list (unsupported under URLSession)"
        case .multipleClientCertificatesUnderNetworkFramework:
            return
                "a client certificate chain with more than one certificate (unsupported under NIOTransportServices)"
        case .clientIdentityWithProxyUnderNetworkFramework:
            return "a client certificate/private key combined with a proxy (unsupported under NIOTransportServices)"
        }
    }
}

// MARK: - Deprecated reasons

private protocol DeprecatedReasons {

    static var legacyMaximumTLSVersion: Self { get }
}

extension ExecutorRequirementError.Reason: DeprecatedReasons {

    @available(*, deprecated)
    fileprivate static var legacyMaximumTLSVersion: Self {
        .maximumTLSVersionUnderURLSession
    }
}
