//
// See LICENSE for this package's licensing information.
//

extension Internals.Proxy {

    /// A proxy written the way curl and the `http_proxy` family of environment variables write it,
    /// `[scheme://][user[:password]@]host[:port][/path]`, taken apart by hand.
    ///
    /// Both readers of that text (`CURLTask`'s `-x` and the environment) use this one instead of
    /// `URL(string:)`, which re-encodes the whole component that holds a character it does not
    /// accept, the `%` of an escape included: `http://user:a:b%41@proxy` reads back as the password
    /// `a:b%41`, where curl reads `a:bA`.
    ///
    /// The user name and the password are kept as they were written, still percent-encoded. A
    /// credential can only contain a `@`, a `:` or a `/` when it is encoded, so the user info ends
    /// at the last `@` of the authority, which ends at the first `/`, `?` or `#`.
    package struct Locator: Sendable, Equatable {

        /// The scheme in lower case, or `nil` when the text had none.
        package let scheme: String?

        /// The user name as written, or `nil` when the text had no user info.
        package let encodedUsername: String?

        /// The password as written. Empty for `user@host`, `nil` when there is no user info.
        package let encodedPassword: String?

        /// The host, with the brackets of an IPv6 literal removed.
        package let host: String

        /// The port, or `nil` when the text had none.
        package let port: Int?

        /// `nil` when the text is not a proxy: no host, a host with a space in it, a port that is
        /// not a number from 0 to 65535, a scheme with nothing after it, an unbracketed host with
        /// several colons, or a `scheme:/rest` that is missing a slash (`https:/proxy`) or whose
        /// scheme is not one (`user@host://proxy`).
        package init?(_ value: String) {
            var remainder = Substring(value)
            var scheme: String?

            if let name = Self.scheme(of: value) {
                scheme = name
                remainder = remainder[remainder.index(remainder.startIndex, offsetBy: name.count + 3)...]
            }

            let end = remainder.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })

            if let end {
                remainder = remainder[remainder.startIndex..<end]
            }

            // `https:/proxy` and `user@host://proxy` are not a host with a port that is empty: what
            // ends the authority right after a colon is the rest of something that was meant to be
            // a URL, and no scheme was recognized in front of it.
            if scheme == nil, end != nil, remainder.hasSuffix(":") {
                return nil
            }

            var username: String?
            var password: String?

            if let at = remainder.lastIndex(of: "@") {
                let userInfo = remainder[remainder.startIndex..<at]
                remainder = remainder[remainder.index(after: at)...]

                if let colon = userInfo.firstIndex(of: ":") {
                    username = String(userInfo[userInfo.startIndex..<colon])
                    password = String(userInfo[userInfo.index(after: colon)...])
                } else {
                    username = String(userInfo)
                    password = ""
                }
            }

            // A host has no whitespace or control character: `not a url` is not a proxy, and the
            // callers say so instead of trying to connect to it.
            guard
                let (host, port) = Self.split(hostAndPort: remainder),
                !host.isEmpty,
                !host.contains(where: Self.isNotAllowedInHost)
            else {
                return nil
            }

            self.scheme = scheme
            self.encodedUsername = username
            self.encodedPassword = password
            self.host = host
            self.port = port
        }

        /// What this scheme is, or `nil` for one that is not supported. No scheme is HTTP, which is
        /// what curl does.
        ///
        /// `https` is not supported: the connection to the proxy itself is plaintext here, and
        /// the credentials would travel in it.
        package var connection: ConnectionProtocol? {
            guard let scheme else {
                return .http
            }

            return Self.connection(forScheme: scheme)
        }

        /// The scheme `value` starts with, in lower case, or `nil` when it has none. Read without
        /// looking at what follows, so that a scheme can be judged before the rest is known to be
        /// a proxy at all.
        ///
        /// What comes before the first `:` that is followed by `//` is a scheme only when it is
        /// one (RFC 3986: a letter, then letters, digits, `+`, `-` and `.`). Anything else
        /// (`user@host://proxy`) is not, and is not repeated in an error, since it can hold a user
        /// name. A `:` followed by `//` is looked for first: an earlier `:` inside
        /// `user:pass@host:port` is never followed by `//`. (Neither `range(of:)`, Foundation and
        /// unavailable under `FoundationEssentials`, nor `firstRange(of:)`, gated to macOS 13, is
        /// used.)
        package static func scheme(of value: String) -> String? {
            let value = Substring(value)

            guard
                let colon = value.firstIndex(of: ":"),
                value[value.index(after: colon)...].hasPrefix("//"),
                let first = value.first,
                first.isASCII, first.isLetter,
                value[value.startIndex..<colon].allSatisfy({
                    $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".")
                })
            else {
                return nil
            }

            return value[value.startIndex..<colon].lowercased()
        }

        package static func connection(forScheme scheme: String) -> ConnectionProtocol? {
            switch scheme {
            case "http":
                return .http
            case "socks", "socks4", "socks4a", "socks5", "socks5h":
                return .socks
            default:
                return nil
            }
        }

        // MARK: - Private static methods

        private static func isNotAllowedInHost(_ character: Character) -> Bool {
            if character.isWhitespace || character.isNewline {
                return true
            }

            guard let ascii = character.asciiValue else {
                return false
            }

            return ascii < 0x20 || ascii == 0x7F
        }

        /// `host`, `host:port` and `[v6]`, `[v6]:port`. An empty port (`host:`) is no port.
        private static func split(hostAndPort text: Substring) -> (String, Int?)? {
            let host: String
            var portText: Substring

            if text.hasPrefix("[") {
                guard let close = text.firstIndex(of: "]") else {
                    return nil
                }

                host = Self.decodingZoneSeparator(in: text[text.index(after: text.startIndex)..<close])
                portText = text[text.index(after: close)...]

                if !portText.isEmpty {
                    guard portText.hasPrefix(":") else {
                        return nil
                    }

                    portText = portText.dropFirst()
                }
            } else {
                switch text.filter({ $0 == ":" }).count {
                case 0:
                    host = String(text)
                    portText = ""
                case 1:
                    let colon = text.firstIndex(of: ":")!
                    host = String(text[text.startIndex..<colon])
                    portText = text[text.index(after: colon)...]
                default:
                    return nil
                }
            }

            guard !portText.isEmpty else {
                return (host, nil)
            }

            guard
                portText.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                let port = Int(portText),
                (0...65_535).contains(port)
            else {
                return nil
            }

            return (host, port)
        }

        /// An IPv6 literal writes the `%` that starts its zone as `%25` (RFC 6874), because the
        /// literal sits in a URL: `[fe80::1%25en0]` is the address `fe80::1%en0`, which is what
        /// can be resolved.
        private static func decodingZoneSeparator(in literal: Substring) -> String {
            var result = ""
            var rest = literal[...]

            while let percent = rest.firstIndex(of: "%") {
                result += rest[rest.startIndex..<percent]

                let afterPercent = rest[rest.index(after: percent)...]

                result += "%"
                rest = afterPercent.hasPrefix("25") ? afterPercent.dropFirst(2) : afterPercent
            }

            return result + rest
        }
    }
}
