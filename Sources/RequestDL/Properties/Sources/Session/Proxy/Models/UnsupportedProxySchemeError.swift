//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// An error thrown when the proxy that an environment variable names, under ``SystemProxy``, uses a
/// scheme that is not supported: `https`, or any other that is not `http` or a SOCKS one (`socks`,
/// `socks4`, `socks4a`, `socks5`, `socks5h`).
///
/// This only happens where ``SystemProxy`` reads the `http_proxy` family of environment variables:
/// Linux, Windows and Android. A proxy is only spoken to in plaintext, over `http` or through
/// SOCKS, and has no TLS connection to the proxy itself, so an `https` proxy would get its
/// `CONNECT` request and its credentials unencrypted, on a port that expects a TLS handshake. The
/// request is not sent.
///
/// If the proxy listens for plain HTTP, name it with `http://`: `https_proxy=http://host:port`. A
/// proxy that only speaks TLS cannot be used. Declaring a ``Proxy`` does not get around this: it
/// has no TLS mode either.
///
/// The error holds the name of the variable and the scheme, never the value, which can carry
/// credentials.
public struct UnsupportedProxySchemeError: Error, Sendable, Hashable {

    /// The environment variable that holds the proxy, `https_proxy` for instance.
    public let variable: String

    /// The scheme of the proxy URL, in lower case.
    public let scheme: String

    init(_ error: Internals.UnsupportedProxySchemeError) {
        self.variable = error.variable
        self.scheme = error.scheme
    }
}

// MARK: - CustomStringConvertible

extension UnsupportedProxySchemeError: CustomStringConvertible {

    public var description: String {
        Internals.UnsupportedProxySchemeError.message(variable: variable, scheme: scheme)
    }
}
