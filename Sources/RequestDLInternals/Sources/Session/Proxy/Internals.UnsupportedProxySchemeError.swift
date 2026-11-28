//
// See LICENSE for this package's licensing information.
//

extension Internals {

    /// The proxy URL that the environment names uses a scheme this package does not speak to a
    /// proxy: `https`, which would need a TLS connection to the proxy itself, or one it does not
    /// know.
    ///
    /// Going on would send `CONNECT` and the `Proxy-Authorization` header in plaintext to a port
    /// that expects a TLS handshake, and going direct would send around a proxy that the
    /// environment asks for. The request fails instead, with the public
    /// `UnsupportedProxySchemeError`.
    ///
    /// Holds the name of the variable and the scheme, never the value: the value can carry
    /// credentials.
    package struct UnsupportedProxySchemeError: Swift.Error, Sendable, Equatable, CustomStringConvertible {

        /// The environment variable that holds the proxy, `https_proxy` for instance.
        package let variable: String

        /// The scheme of the proxy URL, in lower case.
        package let scheme: String

        package var description: String {
            Self.message(variable: variable, scheme: scheme)
        }

        package init(variable: String, scheme: String) {
            self.variable = variable
            self.scheme = scheme
        }

        /// What the error says, shared with the public error that wraps this one.
        package static func message(variable: String, scheme: String) -> String {
            """
            The proxy named by the environment variable \(variable) uses the scheme "\(scheme)", \
            which is not supported: RequestDL speaks to a proxy in plaintext, over http, or through \
            SOCKS (socks, socks4, socks4a, socks5 or socks5h), and has no TLS connection to a proxy, \
            so an https proxy would receive its CONNECT request and its credentials unencrypted. \
            The request was not sent. If the proxy listens for plain HTTP, write the variable as \
            http://host:port (for example \(variable)=http://host:port); a proxy that only speaks \
            TLS cannot be used. Declaring a Proxy does not get around this: it has no TLS mode \
            either.
            """
        }
    }
}
