//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.URL
#endif

/// Parses a curl command line into a ``RequestConfiguration``.
///
/// Builds the configuration directly rather than composing a `@PropertyBuilder` tree, since
/// there is no per-flag `Property` to declare: the flags are only known at runtime. Scoped to a
/// documented subset of curl's flags: `-X`/`--request`, `-H`/`--header`, `-d`/`--data`/
/// `--data-raw`/`--data-binary`, `-F`/`--form`, `--form-string`, `-u`/`--user`, `--url` (plus a bare trailing
/// URL), `-G`/`--get`, `-L`/`--location` (with `--max-redirs`), `-k`/`--insecure`, `-x`/`--proxy`,
/// `--socks5`/`--socks5-hostname`, `-U`/`--proxy-user`, `--resolve`, `--compressed`, `--cacert`, and `--cert`/`-E`/`--key`. Anything else is rejected
/// with ``CURLParsingError/Context/unsupportedFlag`` rather than silently ignored.
enum CURLCommandParser {

    // MARK: - Internal types

    /// A parsed command: the ``RequestConfiguration`` itself, plus, for the handful of flags
    /// that are session-level rather than request-level (`-L`, `-k`, `-x`, `--resolve`,
    /// `--compressed`, `--cacert`, `--cert`, `--key`), an edit to apply to
    /// `Make.sessionConfiguration`. `RequestConfiguration` has no field for any of those; they
    /// live on `Internals.Session.Configuration` instead, which is why this can't just be one
    /// richer `RequestConfiguration`.
    struct Command {
        let requestConfiguration: RequestConfiguration
        let sessionConfigurationEdit: (@Sendable (inout Internals.Session.Configuration) -> Void)?
    }

    // MARK: - Internal static methods

    /// Convenience for callers that only need the request itself.
    static func parse(_ command: String) async throws -> RequestConfiguration {
        try await parseCommand(command).requestConfiguration
    }

    /// - Parameter capabilities: What the command may do. A flag that needs one it does not have
    /// throws ``CURLParsingError/Context/unsupportedFlag`` as soon as it is read: this is the
    /// loop over the tokens, so nothing was opened or built by then.
    static func parseCommand(
        _ command: String,
        allowing capabilities: CURLTask.Capabilities = .all
    ) async throws -> Command {
        var tokens = try CURLTokenizer.tokenize(command)

        if tokens.first == "curl" {
            tokens.removeFirst()
        }

        var configuration = RequestConfiguration()
        var explicitMethod: String?
        var dataFragments: [String] = []
        var formItems: [FormItem] = []
        var usesGet = false
        var url: String?
        var hasExplicitContentType = false

        var followsRedirects = false
        var maxRedirects: Int?
        var isInsecure = false
        var proxy: Internals.Proxy?
        var proxyUser: (username: String, password: String, flag: String)?
        var dnsOverrides: [String: String] = [:]
        var isCompressed = false
        var caCertPath: String?
        var certPath: String?
        var keyPath: String?

        var index = tokens.startIndex

        func require(_ capability: CURLTask.Capabilities, for flag: String) throws {
            guard capabilities.contains(capability) else {
                throw CURLParsingError(.unsupportedFlag, token: flag)
            }
        }

        func value(for flag: String) throws -> String {
            index += 1

            guard index < tokens.endIndex else {
                throw CURLParsingError(.malformedArgument, token: flag)
            }

            return tokens[index]
        }

        while index < tokens.endIndex {
            let token = tokens[index]

            switch token {
            case "-X", "--request":
                explicitMethod = try value(for: token)

            case "-H", "--header":
                let (name, headerValue) = try splitOnce(try value(for: token), separator: ":", token: token)

                // curl removes the header when the value is empty (`-H 'Accept:'`).
                if headerValue.isEmpty {
                    configuration.headers.remove(name: name)
                } else {
                    configuration.headers.add(name: name, value: headerValue)
                }

                // `.lowercased()`, not Foundation's `caseInsensitiveCompare(_:)`, which is
                // unavailable under `FoundationEssentials`/Linux.
                if name.lowercased() == "content-type" {
                    hasExplicitContentType = true
                }

            case "-d", "--data", "--data-raw", "--data-binary":
                let data = try value(for: token)

                // curl reads `@file` (and `@-`, stdin) for every data flag but `--data-raw`.
                // Sending the text instead would be a request the command never makes.
                if token != "--data-raw", data.hasPrefix("@") {
                    throw CURLParsingError(.unsupportedFlag, token: token)
                }

                dataFragments.append(data)

            case "-F", "--form":
                let field = try value(for: token)

                if isFile(field) {
                    try require(.localFiles, for: token)
                }

                // `name=<file` sends the content of the file as the value, which is not supported.
                if readsFileContent(field) {
                    throw CURLParsingError(.unsupportedFlag, token: token)
                }

                formItems.append(try makeFormItem(field, flag: token))

            // Text only: curl reads no `@file`, no `<file` and no `;type=` here, so the value is
            // what it says. It is what the descriptor writes for a text field, and what keeps one
            // that starts with `@` or `<` from being read as a file.
            case "--form-string":
                let field = try value(for: token)
                formItems.append(try makeFormString(field, flag: token))

            case "-u", "--user":
                let (username, password) = try splitOnce(try value(for: token), separator: ":", token: token)
                let credentialToken = Data("\(username):\(password)".utf8).base64EncodedString()
                configuration.headers.set(name: "Authorization", value: "Basic \(credentialToken)")

            case "--url":
                let urlValue = try value(for: token)

                // Same rule as a second bare trailing URL below: only one URL total, from whichever
                // form names it. A repeated `--url` is rejected, just like a bare argument.
                guard url == nil else {
                    throw CURLParsingError(.unsupportedFlag, token: "second URL")
                }

                url = urlValue

            case "-G", "--get":
                usesGet = true

            case "-L", "--location":
                followsRedirects = true

            case "--max-redirs":
                let rawValue = try value(for: token)

                // `-1` is curl's "no limit". Any other negative number is not a count.
                guard let count = Int(rawValue), count >= -1 else {
                    throw CURLParsingError(.malformedArgument, token: token)
                }

                maxRedirects = count < 0 ? .max : count

            case "-k", "--insecure":
                try require(.disabledTLSVerification, for: token)
                isInsecure = true

            case "-x", "--proxy":
                try require(.proxy, for: token)
                proxy = try makeProxy(try value(for: token), flag: token)

            // `--socks5 host[:port]`: a SOCKS5 proxy named without a scheme. `--socks5-hostname`
            // is the same here: the destination is always sent to the proxy as a name. A value
            // that names a scheme of its own (`--socks5 socks5h://host`) is a mistake, not a
            // second scheme to honor: it is rejected (the error names the flag, never the value,
            // which may hold credentials); use `-x` for a proxy URL.
            case "--socks5", "--socks5-hostname":
                try require(.proxy, for: token)
                let endpoint = try value(for: token)

                guard !endpoint.contains("://") else {
                    throw CURLParsingError(.malformedArgument, token: token)
                }

                proxy = try makeProxy("socks5://" + endpoint, flag: token)

            // `-U user:password` is the credentials of the proxy, wherever it comes from; the
            // ones written in the proxy's own URL win over it, as in curl. Not percent-decoded:
            // curl decodes only what is inside a URL. The error carries the flag, never the value.
            case "-U", "--proxy-user":
                try require(.proxy, for: token)
                let credentials = try value(for: token)

                guard let colonIndex = credentials.firstIndex(of: ":") else {
                    throw CURLParsingError(.malformedArgument, token: token)
                }

                proxyUser = (
                    String(credentials[credentials.startIndex..<colonIndex]),
                    String(credentials[credentials.index(after: colonIndex)...]),
                    token
                )

            case "--resolve":
                try require(.dnsOverrides, for: token)
                let (host, address) = try makeDNSOverride(try value(for: token), flag: token)
                dnsOverrides[host] = address

            case "--compressed":
                isCompressed = true

            case "--cacert":
                try require(.localFiles, for: token)
                caCertPath = try value(for: token)

            case "--cert", "-E":
                try require(.localFiles, for: token)
                certPath = try value(for: token)

            case "--key":
                try require(.localFiles, for: token)
                keyPath = try value(for: token)

            // Ignored outright, not routed through `value(for:)`/`RequestConfiguration` at all:
            // every one of these only shapes curl's own CLI output (what it prints, and how) and
            // has zero effect on the bytes that go over the wire, so there is nothing to apply. See
            // `CURLParsingError` and `CURLTask`'s own doc comment for why this is a narrow,
            // explicit allowlist rather than "anything unrecognized is a no-op": a flag that *does*
            // change request/response behavior still has to throw, since silently ignoring one of
            // those would make the request actually performed diverge from what the pasted command
            // does.
            case "-s", "--silent", "-S", "--show-error", "-v", "--verbose", "-i", "--include", "-#", "--progress-bar":
                break

            // Same as above, but these also take an argument that has to be consumed so it isn't
            // mistaken for the URL.
            case "-o", "--output", "-w", "--write-out":
                _ = try value(for: token)

            default:
                guard !token.hasPrefix("-") else {
                    throw CURLParsingError(.unsupportedFlag, token: flagPart(of: token))
                }

                // A second URL: the error names no token, since a URL can carry credentials.
                guard url == nil else {
                    throw CURLParsingError(.unsupportedFlag, token: "second URL")
                }

                url = token
            }

            index += 1
        }

        guard let url else {
            throw CURLParsingError(.missingURL)
        }

        try requireHTTPScheme(of: url)

        if let proxyUser {
            guard let currentProxy = proxy else {
                // curl would take a proxy from the environment here, which this package never
                // reads on its own: applying the credentials to nothing would hide that.
                throw CURLParsingError(.unsupportedFlag, token: proxyUser.flag)
            }

            if currentProxy.authorization == nil {
                proxy = Internals.Proxy(
                    host: currentProxy.host,
                    port: currentProxy.port,
                    connection: currentProxy.connectionProtocol,
                    authorization: try proxyAuthorization(
                        username: proxyUser.username,
                        password: proxyUser.password,
                        connection: currentProxy.connectionProtocol,
                        token: proxyUser.flag
                    )
                )
            }
        }

        try await apply(
            url: url,
            explicitMethod: explicitMethod,
            dataFragments: dataFragments,
            formItems: formItems,
            usesGet: usesGet,
            hasExplicitContentType: hasExplicitContentType,
            to: &configuration
        )

        return Command(
            requestConfiguration: configuration,
            sessionConfigurationEdit: makeSessionConfigurationEdit(
                followsRedirects: followsRedirects,
                maxRedirects: maxRedirects,
                isInsecure: isInsecure,
                proxy: proxy,
                dnsOverrides: dnsOverrides,
                isCompressed: isCompressed,
                caCertPath: caCertPath,
                certPath: certPath,
                keyPath: keyPath
            )
        )
    }

    // MARK: - Private static methods

    /// `nil` when none of the session-level flags were given, so a command using only the
    /// documented request-level subset doesn't touch `Make.sessionConfiguration` at all.
    ///
    /// - Important: When non-`nil`, this *always* sets `redirectConfiguration` and
    /// `decompression` explicitly, to curl's own real defaults (no redirects, no decompression)
    /// rather than leaving them `nil`/whatever they already were. Leaving either alone would mean
    /// "no `-L` in this command" silently inherited this package's own default instead of
    /// curl's, which for redirects is the *opposite* of curl's default (see `CURLTask`'s doc
    /// comment). A command with none of these session-level flags skips this distinction
    /// entirely (returns `nil` above), so it doesn't start disabling redirects for commands that
    /// never asked for any of this.
    private static func makeSessionConfigurationEdit(
        followsRedirects: Bool,
        maxRedirects: Int?,
        isInsecure: Bool,
        proxy: Internals.Proxy?,
        dnsOverrides: [String: String],
        isCompressed: Bool,
        caCertPath: String?,
        certPath: String?,
        keyPath: String?
    ) -> (@Sendable (inout Internals.Session.Configuration) -> Void)? {
        guard
            followsRedirects || isInsecure || proxy != nil || !dnsOverrides.isEmpty || isCompressed
                || caCertPath != nil || certPath != nil || keyPath != nil
        else {
            return nil
        }

        return { sessionConfiguration in
            sessionConfiguration.redirectConfiguration =
                followsRedirects
                ? .follow(max: maxRedirects ?? 50, allowCycles: false)
                : .disallow

            sessionConfiguration.decompression =
                isCompressed
                ? .enabled(
                    algorithms: [
                        InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm()),
                        InternalsDecompressionAlgorithmAdapter(algorithm: DeflateAlgorithm()),
                    ],
                    limit: .none
                )
                : .disabled

            if isInsecure || caCertPath != nil || certPath != nil || keyPath != nil {
                var secureConnection = sessionConfiguration.secureConnection ?? .init()

                if isInsecure {
                    // `certificateVerification` is `NIOSSL.CertificateVerification?`, and
                    // `CertificateVerification` itself has a case named `none`: plain `.none`
                    // here resolves to `Optional<CertificateVerification>.none` (nil), not
                    // `CertificateVerification.none`, which leaves verification at its default
                    // (`.fullVerification`) instead of disabling it. `.some(.none)`
                    // disambiguates.
                    secureConnection.certificateVerification = .some(.none)
                }

                if let caCertPath {
                    secureConnection.trustRoots = .file(caCertPath)
                }

                if let certPath {
                    secureConnection.certificateChain = .file(certPath)
                }

                if let keyPath {
                    secureConnection.privateKey = .privateKey(Internals.PrivateKey(keyPath, format: .pem))
                }

                sessionConfiguration.secureConnection = secureConnection
            }

            if let proxy {
                sessionConfiguration.proxy = proxy
            }

            if !dnsOverrides.isEmpty {
                sessionConfiguration.dnsOverride.merge(dnsOverrides) { _, new in new }
            }
        }
    }

    /// The credentials of a proxy in the shape its protocol takes: `Proxy-Authorization` Basic for
    /// HTTP, RFC 1929 user name and password for SOCKS, whose sizes are checked here so that a
    /// command that could never authenticate is rejected while it is parsed. The error names
    /// `token` and never carries the credentials.
    private static func proxyAuthorization(
        username: String,
        password: String,
        connection: Internals.Proxy.ConnectionProtocol,
        token: String
    ) throws -> Internals.Proxy.Authorization {
        let authorization: Internals.Proxy.Authorization

        switch connection {
        case .http:
            authorization = .basic(username: username, password: password)
        case .socks:
            authorization = .socks(username: username, password: password)
        }

        do {
            try authorization.validate(for: connection)
        } catch {
            throw CURLParsingError(.malformedArgument, token: token)
        }

        return authorization
    }

    /// Parses `[scheme://][user[:password]@]host[:port][/path]` (curl's `-x`/`--proxy` argument)
    /// into an `Internals.Proxy`, through ``Internals/Proxy/Locator``, the same reader the
    /// environment variables go through. `socks`/`socks4`/`socks4a`/`socks5`/`socks5h` schemes all
    /// map to `.socks`, since `Internals.Proxy.ConnectionProtocol` doesn't distinguish SOCKS
    /// versions. Defaults to `.http` when no scheme is given, and to port 1080 when no port is
    /// given, matching curl's own defaults.
    ///
    /// Any other scheme is refused, `https://` included: curl opens TLS to such a proxy, and this
    /// package would send `CONNECT` and the credentials to it in plaintext.
    ///
    /// A path after the host is dropped, as curl does (`http://proxy:8080/`), and an IPv6 host is
    /// written in brackets (`http://[::1]:8080`).
    ///
    /// The user name and the password of a proxy are percent-decoded, as curl does for the
    /// credentials in a proxy URL (`socks5://us%40er:p%3Ass@host`, `http://us%40er:p%3Ass@host`),
    /// and a missing password is an empty one (`user@host`), which both SOCKS5 and Basic allow.
    /// Credentials that do not decode (`%zz`, bytes that are not UTF-8) are an error.
    ///
    /// Every error names `flag` (the one the user typed) and never `value`, which can hold the
    /// credentials. The one exception is the scheme of a refused proxy, which is no secret.
    private static func makeProxy(_ value: String, flag: String) throws -> Internals.Proxy {
        // The scheme is judged before the rest is read, so that `https://` with nothing after it
        // is refused for its scheme and not reported as malformed.
        if let scheme = Internals.Proxy.Locator.scheme(of: value),
            Internals.Proxy.Locator.connection(forScheme: scheme) == nil
        {
            throw CURLParsingError(.unsupportedFlag, token: "\(flag) \(scheme)://")
        }

        guard
            let locator = Internals.Proxy.Locator(value),
            let connectionProtocol = locator.connection
        else {
            throw CURLParsingError(.malformedArgument, token: flag)
        }

        var authorization: Internals.Proxy.Authorization?

        if let username = locator.encodedUsername {
            guard
                let decodedUsername = username.removingPercentEscapes,
                let decodedPassword = (locator.encodedPassword ?? "").removingPercentEscapes
            else {
                throw CURLParsingError(.malformedArgument, token: flag)
            }

            authorization = try proxyAuthorization(
                username: decodedUsername,
                password: decodedPassword,
                connection: connectionProtocol,
                token: flag
            )
        }

        return Internals.Proxy(
            host: locator.host,
            port: locator.port ?? 1080,
            connection: connectionProtocol,
            authorization: authorization
        )
    }

    /// Parses curl's `--resolve HOST:PORT:ADDRESS` into `(host, address)`. The port is read (and
    /// validated) but then dropped: `Internals.Session.Configuration.dnsOverride` is a plain
    /// `[hostname: address]` dictionary with no port dimension to carry it in, so a `--resolve`
    /// override applies to every port on that host, not only the one named.
    private static func makeDNSOverride(_ value: String, flag: String) throws -> (host: String, address: String) {
        let components = value.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)

        guard
            components.count == 3,
            !components[0].isEmpty,
            let port = Int(components[1]),
            (0...65_535).contains(port),
            !components[2].isEmpty,
            // The address of curl's own form for an IPv6 one is in brackets (`--resolve
            // example.com:443:[::1]`), which is taken off. A port is not part of an address, and
            // would be read as a host name that does not exist.
            !Internals.DNSOverrideName.hasPort(String(components[2]))
        else {
            throw CURLParsingError(.malformedArgument, token: flag)
        }

        return (
            Internals.DNSOverrideName.normalizedOrigin(String(components[0])),
            Internals.DNSOverrideName.normalizedDestination(String(components[2]))
        )
    }

    private static func apply(
        url: String,
        explicitMethod: String?,
        dataFragments: [String],
        formItems: [FormItem],
        usesGet: Bool,
        hasExplicitContentType: Bool,
        to configuration: inout RequestConfiguration
    ) async throws {
        configuration.baseURL = url
        configuration.method = explicitMethod

        if !formItems.isEmpty {
            configuration.method = explicitMethod ?? "POST"

            var outputs: [FormItem.Output] = []
            outputs.reserveCapacity(formItems.count)

            for item in formItems {
                outputs.append(try await item())
            }

            let builder = FormGroupBuilder(outputs)

            configuration.headers.set(
                name: "Content-Type",
                value: "multipart/form-data; boundary=\"\(builder.boundary)\""
            )

            let body = try RequestBody.checked(buffers: await builder())

            configuration.headers.set(name: "Content-Length", value: String(body.totalSize))
            configuration.body = body
            return
        }

        guard !dataFragments.isEmpty else {
            return
        }

        let joinedData = dataFragments.joined(separator: "&")

        if usesGet {
            let separator = url.contains("?") ? "&" : "?"
            configuration.baseURL = url + separator + joinedData
            return
        }

        configuration.method = explicitMethod ?? "POST"

        if !hasExplicitContentType {
            configuration.headers.set(name: "Content-Type", value: String(ContentType.formURLEncoded))
        }

        let buffer = await Internals.DataBuffer(
            try Charset.utf8.encode(joinedData)
        )

        let body = RequestBody(buffers: [buffer])

        configuration.headers.set(name: "Content-Length", value: String(body.totalSize))
        configuration.body = body
    }

    /// Whether a `-F`/`--form` field is a file (`name=@path`), which is read from this machine.
    private static func isFile(_ field: String) -> Bool {
        guard let separator = field.firstIndex(of: "=") else {
            return false
        }

        return field[field.index(after: separator)...].trimming(where: \.isWhitespace).hasPrefix("@")
    }

    /// Whether a `-F`/`--form` field takes its value from the content of a file (`name=<path`).
    private static func readsFileContent(_ field: String) -> Bool {
        guard let separator = field.firstIndex(of: "=") else {
            return false
        }

        return field[field.index(after: separator)...].trimming(where: \.isWhitespace).hasPrefix("<")
    }

    /// Throws for a URL that names a scheme other than `http` or `https`.
    ///
    /// The documented rule, and a security one: AsyncHTTPClient also takes `unix://`,
    /// `http+unix://` and `https+unix://`, so a pasted command (`curl unix:///var/run/docker.sock/...`)
    /// would otherwise reach a local socket. A URL with no scheme is left to the executor: it
    /// fails there, as it always did. The token is the scheme, not the URL, which may carry credentials.
    private static func requireHTTPScheme(of rawURL: String) throws {
        // What is looked at is what goes out: `RequestConfiguration.url` trims whitespace and
        // slashes off both ends of the base URL, so `" unix:///x"` and `"/unix:///x"` reach the
        // executor as `unix:///x`.
        let url = rawURL.trimmingURLBoundaryCharacters()

        guard let colon = url.firstIndex(of: ":") else {
            return
        }

        let scheme = url[..<colon]

        // RFC 3986 §3.1: `ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`. Anything else before a `:`
        // (`[::1]`, a path) is not a scheme.
        guard
            let first = scheme.first,
            first.isASCII, first.isLetter,
            scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") })
        else {
            return
        }

        let normalized = scheme.lowercased()

        guard normalized == "http" || normalized == "https" else {
            // The scheme only when the URL really has one (`scheme://`): in `alice:secret@host`
            // the text before the colon is a user name.
            let hasAuthority = url[url.index(after: colon)...].hasPrefix("//")

            throw CURLParsingError(.unsupportedFlag, token: hasAuthority ? "\(scheme)://" : "URL scheme")
        }
    }

    /// The short flags of the subset that take no value, which curl lets be written together
    /// (`-sSL`).
    private static let flagsWithoutAValue: Set<Character> = ["s", "S", "v", "i", "L", "G", "k", "#"]

    /// The part of an unrecognized token that is the flag, for an error. The tokenizer does not
    /// split a value that is written attached to its flag, and curl allows `-uadmin:secret`,
    /// `-HAuthorization:...` and `--user=admin:secret`, so the whole token can hold a credential.
    ///
    /// A long flag is cut at its `=` (or `:`, which no flag name has). A short one is cut after the
    /// first letter that is not a flag that takes no value, since curl lets those be written
    /// together (`-sSuadmin:secret` is `-s`, `-S` and `-u` with a value): that letter is the flag
    /// that was refused. A token made only of flags that take no value (`-sSL`) holds no secret and
    /// is kept. A token that was cut says so, so that `-u` is not taken for a flag that is not
    /// supported at all.
    private static func flagPart(of token: String) -> String {
        let attached = " with a value attached"

        if token.hasPrefix("--") {
            return token.firstIndex(where: { $0 == "=" || $0 == ":" }).map { String(token[..<$0]) + attached } ?? token
        }

        let letters = token.dropFirst()

        guard let index = letters.firstIndex(where: { !flagsWithoutAValue.contains($0) }) else {
            return token
        }

        let flag = "-" + String(letters[index])

        return letters.index(after: index) < letters.endIndex ? flag + attached : flag
    }

    /// Parses one `--form-string` field: `name=value`, the value as it is.
    private static func makeFormString(_ field: String, flag: String) throws -> FormItem {
        // Not `splitOnce`: it trims the value, and this one is taken literally.
        guard let separator = field.firstIndex(of: "=") else {
            throw CURLParsingError(.malformedArgument, token: flag)
        }

        return FormItem(
            name: String(field[..<separator]),
            filename: nil,
            additionalHeaders: nil,
            charset: RequestEnvironmentValues().charset,
            urlEncoder: RequestEnvironmentValues().urlEncoder,
            factory: StringPayloadFactory(
                verbatim: String(field[field.index(after: separator)...]),
                contentType: .text
            )
        )
    }

    /// Parses one `-F`/`--form` field: `name=value`, or `name=@path;type=mime` for a file.
    private static func makeFormItem(_ field: String, flag: String) throws -> FormItem {
        let (name, rawValue) = try splitOnce(field, separator: "=", token: flag)

        guard rawValue.hasPrefix("@") else {
            let (verbatim, contentType) = splittingParameter(rawValue, prefix: "type=")

            return FormItem(
                name: name,
                filename: nil,
                additionalHeaders: nil,
                charset: RequestEnvironmentValues().charset,
                urlEncoder: RequestEnvironmentValues().urlEncoder,
                factory: StringPayloadFactory(
                    verbatim: verbatim,
                    contentType: contentType.map { ContentType($0) } ?? .text
                )
            )
        }

        let (filePath, contentType) = splittingParameter(String(rawValue.dropFirst()), prefix: "type=")
        let fileURL = URL(fileURLWithPath: filePath)

        return FormItem(
            name: name,
            filename: fileURL.lastPathComponent,
            additionalHeaders: nil,
            charset: RequestEnvironmentValues().charset,
            urlEncoder: RequestEnvironmentValues().urlEncoder,
            factory: FilePayloadFactory(
                url: fileURL,
                contentType: contentType.map { ContentType($0) } ?? .octetStream
            )
        )
    }

    /// Splits `"value;prefix<rest>"` into `("value", "<rest>")`, or `(value, nil)` when there is
    /// no `;`-separated parameter with that prefix.
    private static func splittingParameter(
        _ string: String,
        prefix: String
    ) -> (value: String, parameter: String?) {
        guard let semicolonIndex = string.firstIndex(of: ";") else {
            return (string, nil)
        }

        let value = String(string[string.startIndex..<semicolonIndex])
        let parameter = string[string.index(after: semicolonIndex)...]

        guard parameter.hasPrefix(prefix) else {
            return (value, nil)
        }

        return (value, String(parameter.dropFirst(prefix.count)))
    }

    private static func splitOnce(
        _ string: String,
        separator: Character,
        token: String
    ) throws -> (String, String) {
        guard let separatorIndex = string.firstIndex(of: separator) else {
            throw CURLParsingError(.malformedArgument, token: token)
        }

        let head = String(string[string.startIndex..<separatorIndex])
            .trimming(where: \.isWhitespace)

        let tail = String(string[string.index(after: separatorIndex)...])
            .trimming(where: \.isWhitespace)

        return (head, tail)
    }
}
