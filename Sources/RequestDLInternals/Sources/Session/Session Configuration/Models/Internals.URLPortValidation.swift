//
// See LICENSE for this package's licensing information.
//

extension Internals {

    /// The rule the port of a URL must meet before the URL is handed to an executor.
    ///
    /// A port is `*DIGIT` and fits in 16 bits (RFC 3986 §3.2.3, RFC 9110 §4.2). `Foundation.URL`
    /// parses `http://127.0.0.1:99999/` without complaint, and on `.nio` and
    /// `.nioTransportServices` the number goes on to NIOCore's `in_port_t(port)`, which does not
    /// throw for a value that does not fit: it traps, and the process ends. The URL can be a
    /// `BaseURL` a caller typed or a `Location` a server sent. `URLSession` answers the same URL
    /// with `NSURLErrorCannotConnectToHost`, so the rule is checked on both executors and a bad
    /// port is the same error whichever one runs the request.
    ///
    /// The check reads the text of the authority itself instead of asking `Foundation.URL` for
    /// `port`, which is where the platforms differ.
    package enum URLPortValidation {

        // MARK: - Package static methods

        /// Whether the port of `url`, if it names one, is a number from 0 to 65535.
        ///
        /// A string with no `"://"` has no authority to check and is left to whoever parses it.
        package static func isValid(url: String) -> Bool {
            // By hand: `String.firstRange(of:)` needs a newer OS than this package supports. The
            // first `:` ends the scheme, and an authority follows only when `//` comes right after.
            guard let colon = url.firstIndex(of: ":") else {
                return true
            }

            let afterColon = url[url.index(after: colon)...]

            guard afterColon.hasPrefix("//") else {
                return true
            }

            let afterScheme = afterColon.dropFirst(2)

            let authority = afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != "\\" }

            // In a URL, a host that is not in brackets has at most one `:`, the one of its port
            // (what comes before an `@` is the userinfo, and is not looked at). More than one is not
            // a place to connect to, whatever follows the last: `u:p＠host:12ab`, with a full-width
            // `@`, is a host called `u` and a password-looking port. `isValid(hostAndPort:)` is not
            // as strict: `BaseURL` takes a bare `::1` and leaves it to whoever parses it.
            var authorityWithoutUserInfo = authority

            if let at = authority.lastIndex(of: "@") {
                authorityWithoutUserInfo = authority[authority.index(after: at)...]
            }

            if !authorityWithoutUserInfo.hasPrefix("["), authorityWithoutUserInfo.filter({ $0 == ":" }).count > 1 {
                return false
            }

            return isValid(hostAndPort: authority)
        }

        /// Whether `hostAndPort` (`host`, `host:port` or `[ipv6]:port`, as `BaseURL` takes it, with
        /// or without the userinfo of an authority) has a valid port, or none.
        package static func isValid<S: StringProtocol>(hostAndPort: S) -> Bool {
            var text = Substring(hostAndPort)

            if let at = text.lastIndex(of: "@") {
                text = text[text.index(after: at)...]
            }

            let portText: Substring

            if text.hasPrefix("[") {
                guard let closing = text.firstIndex(of: "]") else {
                    return true
                }

                let rest = text[text.index(after: closing)...]

                guard !rest.isEmpty else {
                    return true
                }

                guard rest.first == ":" else {
                    return true
                }

                portText = rest.dropFirst()
            } else {
                // More than one `:` outside brackets is not a `host:port`: nothing here to judge.
                guard text.filter({ $0 == ":" }).count == 1, let colon = text.lastIndex(of: ":") else {
                    return true
                }

                portText = text[text.index(after: colon)...]
            }

            return isValid(port: portText)
        }

        /// Whether `port` is empty (`host:`, which means the scheme's default) or decimal digits
        /// whose value is at most 65535.
        package static func isValid(port: Substring) -> Bool {
            guard !port.isEmpty else {
                return true
            }

            guard port.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }

            // Leading zeros do not change the value, and a long run of them must not overflow.
            let significant = port.drop(while: { $0 == "0" })

            guard significant.count <= 5 else {
                return false
            }

            return significant.isEmpty || (Int(significant).map { $0 <= 65535 } ?? false)
        }

        /// Whether `port`, as a parsed `URLComponents.port`, is a number from 0 to 65535.
        package static func isValid(port: Int) -> Bool {
            (0...65535).contains(port)
        }
    }
}
