//
// See LICENSE for this package's licensing information.
//

extension Internals {

    /// The spelling of the names in a DNS override table, so that the name a request has and the
    /// key of the table meet whichever way each was written.
    ///
    /// Host names are not case sensitive, a name may end in a dot (`example.com.` is the same name
    /// as `example.com`), and a URL writes an IPv6 literal in brackets (`[::1]`) where an address
    /// does not. Without one spelling, `FIRST.test`, `first.test.` and `[::1]` miss a key that
    /// names the same host, and the request goes to the address DNS gives, with its credentials,
    /// and nothing says the override did not apply.
    ///
    /// The rule, which the host lookup of the AsyncHTTPClient fork applies to the host of the
    /// request in the same way:
    ///
    /// - The name is lowercased.
    /// - An IPv6 literal loses its brackets.
    /// - One trailing dot is dropped, unless the name is only that dot.
    package enum DNSOverrideName {

        // MARK: - Package static methods

        /// The key of the table for `origin`, the name a request is made to.
        package static func normalizedOrigin(_ origin: String) -> String {
            let name = origin.lowercased()
            let host = unbracketed(name) ?? name

            guard host.hasSuffix("."), host.count > 1 else {
                return host
            }

            return String(host.dropLast())
        }

        /// The address or name a table sends to for `destination`: an IPv6 literal without
        /// brackets, which is how the connection takes it. Anything else is as written.
        package static func normalizedDestination(_ destination: String) -> String {
            unbracketed(destination) ?? destination
        }

        /// Whether `destination` names nothing: it is empty, only white space, or an empty pair of
        /// brackets. It is looked at as written, before the brackets are taken off.
        package static func isEmptyDestination(_ destination: String) -> Bool {
            destination.allSatisfy(\.isWhitespace) || destination == "[]"
        }

        /// Whether `destination` carries a port (`127.0.0.1:8080`, `example.com:443`), which an
        /// override has no place for: the port stays the one of the request's URL.
        ///
        /// Brackets are looked at after they are dropped, so an IPv6 literal is not mistaken for
        /// one: it has more than one colon.
        package static func hasPort(_ destination: String) -> Bool {
            if destination.hasPrefix("[") {
                return destination.contains("]:")
            }

            return destination.filter { $0 == ":" }.count == 1
        }

        // MARK: - Private static methods

        private static func unbracketed(_ name: String) -> String? {
            guard name.hasPrefix("["), name.hasSuffix("]"), name.count > 2 else {
                return nil
            }

            return String(name.dropFirst().dropLast())
        }
    }
}
