//
// See LICENSE for this package's licensing information.
//

import Logging

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.URL
#endif

extension Internals.SystemProxyResolver {

    /// The proxy that the conventional environment variables name for `url`, or `nil` for a direct
    /// connection.
    ///
    /// Not tied to a platform so it can be tested everywhere; only the platforms without CFNetwork
    /// call it, since Apple platforms read the system settings instead.
    ///
    /// Follows what curl does, except where said:
    /// - `https` looks only at `https_proxy`. `http_proxy` is for `http`.
    /// - An upper-case `HTTP_PROXY` is read, unlike in curl, which never reads it, and ignored when
    ///   `REQUEST_METHOD` is set (Python's rule, not curl's). A CGI server turns a request's
    ///   `Proxy:` header into that variable (httpoxy), and the request would then pick the proxy
    ///   for the server's own outgoing connections.
    /// - `ALL_PROXY` is not read, and a variable that is set but empty hides the other spelling of
    ///   it (`https_proxy=` with `HTTPS_PROXY=http://proxy:3128` is no proxy). curl reads
    ///   `ALL_PROXY` and skips an empty variable.
    /// - `socks4`, `socks4a` and `socks5` are all spoken as SOCKS5, and the destination is sent as a
    ///   name (the proxy resolves it), as curl does for `socks5h` only.
    /// - `no_proxy` entries are names, suffixes, `host:port`, `*`, and address ranges in CIDR
    ///   notation. A host that is an IP address is only matched as an address, by a range or by
    ///   the same address written either way, never as the end of a name; a trailing dot on a
    ///   name is ignored.
    /// - A value with no scheme (`proxy.corp:3128`) is an HTTP proxy. One that is not a proxy at all
    ///   (`not a url`) goes direct, with a warning in the log that names the variable and not the
    ///   value. An empty value goes direct without one.
    /// - The proxy's scheme is `http`, or one of `socks`, `socks4`, `socks4a`, `socks5` and
    ///   `socks5h`. Any other, `https` included, throws ``Internals/UnsupportedProxySchemeError``:
    ///   the connection to the proxy is plaintext here, so an `https` proxy would get its
    ///   `CONNECT` request and its credentials unencrypted.
    ///
    /// SOCKS credentials that RFC 1929 cannot carry are dropped and reported through `logger`, see
    /// ``Internals/Proxy/droppingUnusableSOCKSCredentials(logger:)``.
    static func proxy(
        forURL url: URL,
        environment: [String: String],
        logger: Logger? = nil
    ) throws -> Internals.Proxy? {
        guard let host = url.host else {
            return nil
        }

        let scheme = url.scheme?.lowercased()

        guard
            !isExcluded(
                host: host,
                port: url.port ?? Self.defaultPort(forScheme: scheme),
                by: environment["no_proxy"] ?? environment["NO_PROXY"]
            )
        else {
            return nil
        }

        var names = scheme == "https" ? ["https_proxy", "HTTPS_PROXY"] : ["http_proxy"]

        if scheme != "https", environment["REQUEST_METHOD"] == nil {
            names.append("HTTP_PROXY")
        }

        guard
            let (variable, value) = names.lazy.compactMap({ name in environment[name].map { (name, $0) } }).first
        else {
            return nil
        }

        // An empty variable is how a proxy is switched off for one process, not a mistake.
        guard !value.isEmpty else {
            return nil
        }

        // The scheme is judged before the rest is read, so that `https://` with nothing, or a port
        // that is not one, after it is refused for its scheme and not skipped as an unusable value.
        if let scheme = Internals.Proxy.Locator.scheme(of: value),
            Internals.Proxy.Locator.connection(forScheme: scheme) == nil
        {
            throw Internals.UnsupportedProxySchemeError(variable: variable, scheme: scheme)
        }

        // A value with no scheme (`proxy.corp:3128`, `user:pw@10.0.0.1:3128`) is an HTTP proxy, as
        // curl, Go and Python read it. Dropping it would send the request around the proxy the
        // environment asks for, and say nothing.
        guard
            let locator = Internals.Proxy.Locator(value),
            let connection = locator.connection
        else {
            Internals.Log.systemProxyValueUnusable(variable: variable).log(level: .warning, logger: logger)

            return nil
        }

        let authorization = credentials(of: locator, connection: connection, logger: logger).map {
            switch connection {
            case .http:
                return Internals.Proxy.Authorization.basic(username: $0.username, password: $0.password)
            case .socks:
                return Internals.Proxy.Authorization.socks(username: $0.username, password: $0.password)
            }
        }

        return .init(
            host: locator.host,
            port: locator.port ?? (connection == .socks ? 1080 : 8080),
            connection: connection,
            authorization: authorization
        )
        .droppingUnusableSOCKSCredentials(logger: logger)
    }

    /// The credentials of a `scheme://user:password@host` value, percent-decoded, the way curl
    /// reads them, for an HTTP proxy (`Proxy-Authorization: Basic`) and a SOCKS one (RFC 1929)
    /// alike. A user with no password (`socks5://user@host`, `http://user@host`) has an empty
    /// one, which both allow. No user means no credentials.
    ///
    /// A user name or a password that is written but does not decode (a bad `%` sequence, or
    /// bytes that are not UTF-8) is not the credential the user wrote, and neither an empty
    /// password nor the proxy without credentials is: both would spend an attempt on credentials
    /// the user never configured. The credentials are dropped as a whole and reported through
    /// `logger`, like the ones RFC 1929 cannot carry.
    ///
    /// Read from the text as it was written (see ``Internals/Proxy/Locator``) and decoded here,
    /// once: `URL(string:)` re-encodes a whole component when it holds a character it does not
    /// accept, a raw `:` in the password for one, and that would leave the `%XX` escapes of the
    /// same password undecoded.
    private static func credentials(
        of locator: Internals.Proxy.Locator,
        connection: Internals.Proxy.ConnectionProtocol,
        logger: Logger?
    ) -> (username: String, password: String)? {
        guard let encodedUsername = locator.encodedUsername else {
            return nil
        }

        let encodedPassword = locator.encodedPassword ?? ""

        guard
            let username = encodedUsername.removingPercentEscapes,
            let password = encodedPassword.removingPercentEscapes
        else {
            Internals.Log.systemProxyCredentialsUndecodable(connection: connection)
                .log(level: .warning, logger: logger)

            return nil
        }

        return (username, password)
    }

    // MARK: - no_proxy

    private static func defaultPort(forScheme scheme: String?) -> Int? {
        switch scheme {
        case "http", "ws":
            return 80
        case "https", "wss":
            return 443
        default:
            return nil
        }
    }

    private static func isExcluded(host: String, port: Int?, by list: String?) -> Bool {
        guard let list, !list.isEmpty else {
            return false
        }

        // `example.com.` is `example.com`: a trailing dot makes a name absolute, and nothing else.
        let host = withoutTrailingDot(unbracketed(host.lowercased()))
        let address = IPAddress(host)

        return
            list
            .split(separator: ",")
            .map { $0.trimming(where: \.isWhitespace).lowercased() }
            .contains { entry in
                !entry.isEmpty && matches(entry: entry, host: host, address: address, port: port)
            }
    }

    private static func matches(entry: String, host: String, address: IPAddress?, port: Int?) -> Bool {
        if entry == "*" {
            return true
        }

        if let slash = entry.lastIndex(of: "/") {
            guard
                let address,
                let range = IPAddress(unbracketed(String(entry[..<slash]))),
                let prefix = Int(entry[entry.index(after: slash)...])
            else {
                return false
            }

            return range.contains(address, prefixLength: prefix)
        }

        let (name, entryPort) = split(entry)

        if let entryPort, entryPort != port {
            return false
        }

        // An address is matched as an address, whichever way either side is written: `::1` is
        // `[0:0:0:0:0:0:0:1]`, and the entry `1.2.3` is not the end of `10.1.2.3`, which a suffix
        // of names would make it. curl does the same.
        if let address {
            guard let entryAddress = IPAddress(unbracketed(name)) else {
                return false
            }

            return entryAddress.bytes == address.bytes
        }

        var bare = withoutTrailingDot(name)

        if bare.hasPrefix("*.") {
            bare = String(bare.dropFirst())
        }

        if bare.hasPrefix(".") {
            bare = String(bare.dropFirst())
        }

        return host == bare || host.hasSuffix(".\(bare)")
    }

    /// `host`, `host:port` and `[v6]:port`. A bare IPv6 address has several colons and no port.
    private static func split(_ entry: String) -> (name: String, port: Int?) {
        if entry.hasPrefix("["), let close = entry.firstIndex(of: "]") {
            let name = String(entry[entry.index(after: entry.startIndex)..<close])
            let rest = entry[entry.index(after: close)...]

            return (name, rest.hasPrefix(":") ? Int(rest.dropFirst()) : nil)
        }

        guard
            entry.filter({ $0 == ":" }).count == 1,
            let colon = entry.firstIndex(of: ":"),
            let port = Int(entry[entry.index(after: colon)...])
        else {
            return (entry, nil)
        }

        return (String(entry[..<colon]), port)
    }

    private static func withoutTrailingDot(_ name: String) -> String {
        name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    private static func unbracketed(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    // MARK: - Addresses

    /// An IPv4 or IPv6 address as its bytes, enough to tell whether a host is inside a range.
    private struct IPAddress {

        let bytes: [UInt8]

        init?(_ string: String) {
            if let bytes = Self.parseIPv4(string) ?? Self.parseIPv6(string) {
                self.bytes = bytes
            } else {
                return nil
            }
        }

        /// Whether `other` is in the range that starts at this address and keeps the first
        /// `prefixLength` bits.
        func contains(_ other: IPAddress, prefixLength: Int) -> Bool {
            guard bytes.count == other.bytes.count, (0...(bytes.count * 8)).contains(prefixLength) else {
                return false
            }

            for index in 0..<bytes.count {
                let bits = min(8, max(0, prefixLength - index * 8))
                let mask = bits == 0 ? UInt8(0) : UInt8(truncatingIfNeeded: 0xFF << (8 - bits))

                if bytes[index] & mask != other.bytes[index] & mask {
                    return false
                }
            }

            return true
        }

        private static func parseIPv4(_ string: String) -> [UInt8]? {
            let parts = string.split(separator: ".", omittingEmptySubsequences: false)

            guard parts.count == 4 else {
                return nil
            }

            var bytes: [UInt8] = []

            for part in parts {
                guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part) else {
                    return nil
                }

                bytes.append(byte)
            }

            return bytes
        }

        private static func parseIPv6(_ string: String) -> [UInt8]? {
            guard string.contains(":") else {
                return nil
            }

            // `::` stands for the zeros left out, and may appear once.
            var halves: [String] = []
            var start = string.startIndex
            var index = string.startIndex

            while index < string.endIndex {
                let next = string.index(after: index)

                if string[index] == ":", next < string.endIndex, string[next] == ":" {
                    halves.append(String(string[start..<index]))
                    start = string.index(after: next)
                    index = start
                } else {
                    index = next
                }
            }

            halves.append(String(string[start...]))

            guard halves.count <= 2 else {
                return nil
            }

            func groups(_ text: String) -> [UInt16]? {
                guard !text.isEmpty else {
                    return []
                }

                var result: [UInt16] = []

                for group in text.split(separator: ":", omittingEmptySubsequences: false) {
                    guard (1...4).contains(group.count), let value = UInt16(group, radix: 16) else {
                        return nil
                    }

                    result.append(value)
                }

                return result
            }

            guard let head = groups(halves[0]) else {
                return nil
            }

            var all = head

            if halves.count == 2 {
                guard let tail = groups(halves[1]), head.count + tail.count < 8 else {
                    return nil
                }

                all += [UInt16](repeating: 0, count: 8 - head.count - tail.count) + tail
            }

            guard all.count == 8 else {
                return nil
            }

            return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        }
    }
}
