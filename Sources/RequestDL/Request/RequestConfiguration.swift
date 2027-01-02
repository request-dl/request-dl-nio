//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Tracing

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.ProcessInfo
import struct Foundation.URLComponents
#endif

#if canImport(NIOCore)
import AsyncHTTPClient
import NIOCore
#endif

/// Configuration object used to define the parameters for an HTTP request.
/// This structure holds details like the base URL, path components, query items,
/// HTTP method, headers, body, and caching policies.
public struct RequestConfiguration: Sendable {

    // MARK: - Public properties

    /// The full URL string constructed from `baseURL`, `pathComponents`, and `queries`.
    ///
    /// The path is in the form that goes on the wire: what a component already carries as a percent
    /// escape (`%2F`, `%25`) is kept, and anything a path may not contain (a space, a non-ASCII
    /// character, a `%` that starts no escape) is encoded. A `%2F` stays inside its segment instead
    /// of becoming another one.
    ///
    /// - Important: The query items are used as they are. Anything reaching ``queries`` is
    /// expected to be percent encoded already, which is what ``URLEncoder`` produces. Encoding
    /// again here would turn every `%20` into `%2520`.
    public var url: String {
        if let exactURL {
            return exactURL
        }

        let cleanBaseURL = baseURL.trimmingURLBoundaryCharacters()
        let pathComponents = pathComponents.joinedAsPath()
        let queries = queries.joined()
        let queriesPathComponent = queries.isEmpty ? "" : "?\(queries)"

        if pathComponents.isEmpty {
            return cleanBaseURL + queriesPathComponent
        } else {
            return "\(cleanBaseURL)/\(pathComponents)\(queriesPathComponent)"
        }
    }

    /// The base URL string for the request. Defaults to an empty string.
    public internal(set) var baseURL: String

    /// An array of path components to be appended to the `baseURL`. Defaults to an empty array.
    ///
    /// Each one is the text of the path, which may already carry percent escapes. See ``url``.
    public internal(set) var pathComponents: [String]

    /// An array of query items to be added to the request URL. Defaults to an empty array.
    ///
    /// - Important: Percent encoded, see ``url``.
    public internal(set) var queries: [QueryItem]

    /// The HTTP method for the request (e.g., "GET", "POST"). Defaults to `nil`, which implies "GET".
    public internal(set) var method: String?

    /// A collection of HTTP headers to be included in the request. Defaults to an empty header set.
    public internal(set) var headers: HTTPHeaders

    /// The body of the request. Can be `nil` for requests without a body. Defaults to `nil`.
    public internal(set) var body: RequestBody?

    /// The cache policy settings for this request configuration. Defaults to an empty set.
    public internal(set) var cachePolicy: DataCache.Policy.Set

    /// The strategy to use for handling cached data. Defaults to `.ignoreCachedData`.
    public internal(set) var cacheStrategy: CacheStrategy

    /// The `ServiceContext` to bind while this request executes. Defaults to `nil`, which leaves
    /// whatever `ServiceContext.current` task-local is already ambient untouched. Only set this
    /// to explicitly override it for this request, independent of the calling task's own state.
    public internal(set) var serviceContext: ServiceContext?

    // MARK: - Internal properties

    /// Only a bodyless GET is cacheable.
    ///
    /// - Important: Must compare the method uppercased. It comes from the caller as a free
    /// string: without normalizing, `.method("get")` disables caching outright while still
    /// behaving as a GET everywhere else. Same normalisation as the query-versus-body decision
    /// in `PayloadNode`.
    var isCacheEnabled: Bool {
        let method = method?.uppercased()
        return body == nil && !cachePolicy.isEmpty && (method == nil || method == "GET")
    }

    /// Whether a successful response to this request removes the stored response of its URL (RFC
    /// 9111 §4.4): an unsafe method, sent with a cache configured. The entry is kept per URL, so
    /// the one removal takes every `Vary` variant and identity of it.
    var invalidatesStoredResponse: Bool {
        guard !cachePolicy.isEmpty, let method = method?.uppercased() else {
            return false
        }

        return ["POST", "PUT", "PATCH", "DELETE"].contains(method)
    }

    /// How the body is cut into chunks: what a ``ReadingMode`` property asked for, or, when none
    /// did, ``defaultReadingMode``.
    var readingMode: Internals.DownloadStep.ReadingMode {
        get { explicitReadingMode ?? defaultReadingMode }
        set { explicitReadingMode = newValue }
    }

    /// What ``readingMode`` is when no ``ReadingMode`` property set one: the pieces the client
    /// received, with no cutting and no waiting for a piece to fill. Until 4.7.0 this was
    /// `.length(1_024)`, which cost an element of the stream per kilobyte. A property the caller
    /// wrote always wins over it, and a task can ask for another one (see `RawTask`).
    var defaultReadingMode: Internals.DownloadStep.ReadingMode = .passthrough

    private var explicitReadingMode: Internals.DownloadStep.ReadingMode?

    /// The cookie jar this request takes part in, and whether it wrote this request's `Cookie`
    /// header. `nil` when its session has no jar. Set by `RawTask` right before the request is
    /// executed, so that the cache sees the `Cookie` header it is going to be sent with.
    var cookies: Internals.CookieContext?

    /// `true` only when the `User-Agent` currently in ``headers`` is exactly RequestDL's own
    /// untouched default (``UserAgentHeader/init()``): no other `User-Agent` node has written
    /// to it since. Kept up to date by `markUserAgentWritten(isDefault:)` as `HeaderNode`s fold
    /// into this configuration.
    ///
    /// Lets `.urlSession` drop the header and defer to URLSession's own native
    /// `CFNetwork`/`Darwin` report (see `dropDefaultUserAgentForNativeReporting()`) without
    /// ever touching a value the caller actually asked for.
    private(set) var hasDefaultUserAgent = false

    /// Whether any `User-Agent` node has folded in yet. Once true, a second write (default or
    /// not) means the header is no longer purely RequestDL's untouched default, so
    /// `hasDefaultUserAgent` latches to `false` for the rest of resolution.
    private var didWriteUserAgent = false

    /// Captured from `inputs.environment.compression` at `_makeProperty` time by whichever
    /// `Property` builds the node that produces ``body`` (`Payload`, `Form`, `FormGroup`). It is not
    /// read from inside a node's own `make(_:)`, since `PropertyNode.make(_:)` has no
    /// `environment` of its own to read. `nil` when no `Property.compression(_:onDuplicateHeader
    /// :shouldCompressBodyData:)` is in scope, or when nothing in the tree ever produces a body
    /// for it to apply to.
    var compression: (any Internals.CompressionAlgorithm)?
    var compressionDuplicateHeaderBehavior: Internals.Compression.DuplicateHeaderBehavior = .error
    var shouldCompressBodyData: (@Sendable (Int) -> Bool)?

    /// Whether a `.urlSession` response with no `Content-Length` is checked with a `Range` request
    /// before it is cached, instead of being left out of the cache. Set by
    /// ``Property/cacheCompletenessProbe(_:)``.
    var probesCacheCompleteness = false

    /// The account this request declares it is made for (see ``CacheIdentity``), as written.
    /// Only the cache reads it; it is not part of the cache key.
    var cacheIdentity: String?

    /// Whether the requests of a resumable upload that go to another origin than this one, where
    /// the server sent them, keep the headers that identify the caller. Set by the upload itself
    /// from `forwardsCredentialsToOtherOrigins`, never by a node.
    var forwardsCredentialsToOtherOrigins = false

    /// The lowercased names of the headers the caller marked `hiddenOnRedirect(_:)`, whichever
    /// scope, for the requests of a resumable upload that go to another origin than this one. A
    /// redirect to another origin removes them, and so does the server sending the upload there.
    /// Set by the upload itself, from the session's configuration, never by a node.
    var headersHiddenAtOtherOrigins: Set<String> = []

    /// A URL that is ``url`` exactly as it is, with none of the trimming and joining that builds
    /// it from ``baseURL``, ``pathComponents`` and ``queries``. Only a resumable upload sets it,
    /// for the URL a server gave it, where a trailing slash is part of the resource's name.
    var exactURL: String?

    // MARK: - Inits

    init() {
        self.baseURL = ""
        self.pathComponents = []
        self.queries = []
        self.method = nil
        self.headers = .init()
        self.body = nil
        self.cachePolicy = []
        self.cacheStrategy = .ignoreCachedData
        self.serviceContext = nil
    }

    // MARK: - Internal methods

    /// Records that a `User-Agent` `HeaderNode` folded into ``headers``, updating
    /// ``hasDefaultUserAgent`` accordingly. Called once per `User-Agent` node, in tree order.
    mutating func markUserAgentWritten(isDefault: Bool) {
        hasDefaultUserAgent = !didWriteUserAgent && isDefault
        didWriteUserAgent = true
    }

    /// Removes RequestDL's own default `User-Agent`, when present untouched, so the executor
    /// that actually sends this request can report itself instead.
    ///
    /// Only ever call this for the `.urlSession` executor: URLSession synthesizes its own
    /// accurate `AppName/version Darwin/version CFNetwork/version` header whenever a request
    /// carries none at all, and RequestDL's neutral default would otherwise suppress that native
    /// report. NIO and NIOTransportServices never synthesize a `User-Agent` of their own, so
    /// dropping it there would just send the request with none: worse than RequestDL's
    /// transport-agnostic default, not more honest. A no-op whenever the caller supplied their
    /// own value: only the untouched default is eligible.
    mutating func dropDefaultUserAgentForNativeReporting() {
        guard hasDefaultUserAgent else {
            return
        }

        headers.remove(name: "User-Agent")
        hasDefaultUserAgent = false
    }

    /// RequestDL's default `User-Agent` (what ``UserAgentHeader/init()`` writes), when the request
    /// has none.
    ///
    /// For `.nio` and `.nioTransportServices`, which write no `User-Agent` of their own and are
    /// refused by servers that want one (the GitHub API answers `403`), where `.urlSession` sends
    /// the system's. A request that already has one keeps it, whatever it is, and so does an
    /// explicit ``UserAgentHeader/init()``, which is that same value.
    mutating func addDefaultUserAgentIfMissing() {
        guard !headers.contains(name: "User-Agent") else {
            return
        }

        headers.set(name: "User-Agent", value: Self.defaultUserAgent)
    }

    /// The `User-Agent` step every request goes through before it is sent, whichever request it
    /// is: the one the caller made, and the `HEAD` a cache revalidation sends in its place.
    ///
    /// `.urlSession` reports the system's own in place of RequestDL's untouched default
    /// (``dropDefaultUserAgentForNativeReporting()``); `.nio` and `.nioTransportServices` send none
    /// of their own, so they get RequestDL's when there is none
    /// (``addDefaultUserAgentIfMissing()``).
    mutating func applyDefaultUserAgent(isURLSessionExecutor: Bool) {
        if isURLSessionExecutor {
            dropDefaultUserAgentForNativeReporting()
        } else {
            addDefaultUserAgentIfMissing()
        }
    }

    /// Computed once: none of its inputs change while the process is running.
    private static let defaultUserAgent = ProcessInfo.processInfo.userAgent

    #if canImport(NIOCore)
    /// - Parameter eventLoop: Hosts the task that streams the body, when there is one. See
    /// ``RequestBody/connect(writer:body:eventLoop:gate:exchange:)``.
    /// - Parameter uploadGate: Pauses the body between chunks while shut: an
    /// `Internals.TransferControl`'s `gate`. `nil` never pauses.
    /// - Parameter uploadExchange: Ends the task that streams the body with the exchange; see
    /// ``RequestBody/build(eventLoop:gate:exchange:)``.
    func build(
        eventLoop: EventLoop,
        uploadGate: Internals.FlowControlWindow? = nil,
        uploadExchange: Internals.UploadExchange? = nil
    ) throws -> HTTPClient.Request {
        try build(
            url: url,
            eventLoop: eventLoop,
            uploadGate: uploadGate,
            uploadExchange: uploadExchange
        )
    }

    /// ``build(eventLoop:uploadGate:uploadExchange:)`` for a caller that has ``url`` already, which
    /// is built from the string pieces every time it is read.
    ///
    /// - Parameter url: This configuration's ``url``.
    func build(
        url: String,
        eventLoop: EventLoop,
        uploadGate: Internals.FlowControlWindow? = nil,
        uploadExchange: Internals.UploadExchange? = nil
    ) throws -> HTTPClient.Request {
        // AsyncHTTPClient turns a method it does not know into `.RAW(value:)` and writes it on the
        // request line as it is, so a `\r\n` in it starts a request of the caller's own.
        if let method {
            try Internals.MethodValidation.validate(method)
        }

        // AsyncHTTPClient lets an empty header name through; the rule is the one `.urlSession` has.
        try Internals.HeaderValidation.validate(headers)

        // A port that does not fit in 16 bits is not an error for `HTTPClient.Request`: NIOCore
        // traps on it when the connection target is made, and the process ends.
        try validatePort(url: url)

        return try HTTPClient.Request(
            url: url,
            method: method.map { .init(rawValue: $0) } ?? .GET,
            headers: headers.build(),
            body: body?.build(eventLoop: eventLoop, gate: uploadGate, exchange: uploadExchange)
        )
    }
    #endif
}

extension RequestConfiguration {

    /// Refuses a URL whose port is not a number from 0 to 65535 with the public `FlexibleURLError`,
    /// the one a `FlexibleURL` gives for the same URL (a `BaseURL` has its own, `BaseURLError`):
    /// this is where a URL that did not come from a property (a `CURLTask` command, the
    /// `Location` of a resumable upload) meets the rule, when the request is built and not when it
    /// is resolved. What the error carries of the URL is in
    /// ``describing(url:)``.
    fileprivate func validatePort(url: String) throws {
        guard Internals.URLPortValidation.isValid(url: url) else {
            throw FlexibleURLError(context: .invalidURL, url: Self.describing(url: url))
        }
    }

    /// `url` as an error says it: with no user, password, query or fragment. A URL that did not
    /// come from a property is one a caller did not write as a URL (a command line, an answer of a
    /// server), and its query is often the capability the server gave the upload; an error ends up
    /// in logs.
    ///
    /// Only what cannot be a secret is kept. A password can hold what a parser reads as the end of
    /// the authority (a `/`, a `?`, a `#`) or no `@` at all (a full-width one, a `%40`), so a
    /// parser is not trusted to have found the userinfo, and the userinfo is what is looked for:
    ///
    /// - A URL that parses and has a user or a password: the URL without them. Where the
    ///   parser found them, it found where they end.
    /// - A URL with an `@`, a `%40`, a full-width `@` or a small `@` (U+FF20, U+FE6B) anywhere
    ///   in it, and no user or password found (what the parser took for a host and a port may be
    ///   the start of a password): its scheme and nothing else. That includes an `@` that is only
    ///   in a query: the error is not worth a guess about it.
    /// - A URL with none of them has no userinfo, so what is wrong with it (a port that is not a
    ///   number, a host with colons) is shown: the URL without its query and fragment.
    ///
    /// Text with no `://` is not a URL the error can say anything about and is not shown.
    fileprivate static func describing(url: String) -> String {
        let mayHaveUserInfo = Self.mayHaveUserInfo(url)

        if var components = URLComponents(string: url), let scheme = components.scheme, components.host != nil {
            guard components.user != nil || components.password != nil || !mayHaveUserInfo else {
                return scheme + "://" + URLUserInfo.placeholder
            }

            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil

            return components.string ?? scheme + "://" + URLUserInfo.placeholder
        }

        guard let colon = url.firstIndex(of: ":"), url[url.index(after: colon)...].hasPrefix("//") else {
            return url.isEmpty ? url : URLUserInfo.placeholder
        }

        guard !mayHaveUserInfo else {
            return String(url[...colon]) + "//" + URLUserInfo.placeholder
        }

        return String(url[..<(url.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? url.endIndex)])
    }

    /// `text` has what ends a userinfo, in any of its spellings.
    private static func mayHaveUserInfo(_ text: String) -> Bool {
        let endings: Set<Unicode.Scalar> = ["@", "\u{FF20}", "\u{FE6B}"]

        if text.unicodeScalars.contains(where: endings.contains) {
            return true
        }

        var rest = text[...]

        while let percent = rest.firstIndex(of: "%") {
            rest = rest[rest.index(after: percent)...]

            if rest.hasPrefix("40") {
                return true
            }
        }

        return false
    }
}

#if canImport(Darwin)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension RequestConfiguration {

    /// `URLSession` counterpart to `build(eventLoop:)`. It needs no `EventLoop`, since it drains
    /// `RequestBody` through its internal `bytesSequence`, not its public, `Data`-yielding
    /// `AsyncSequence` conformance, the `EventLoopFuture`-driven streaming path `build(eventLoop:)`
    /// uses.
    ///
    /// `bytesSequence` plus ``Internals/Bytes/append(to:)``, not `for try await chunk in body`
    /// plus `data.append(chunk)`. The public sequence would force every chunk through
    /// `Internals.Bytes.asData()` first, materializing (and, for a `ByteBuffer`-backed chunk,
    /// caching) a standalone `Data` only for `Data.append(contentsOf:)` to copy out of right
    /// after, paying the copy twice for a body this method is about to fully drain anyway.
    /// `append(to:)` copies each chunk into `data` directly, once.
    ///
    /// Non-streaming: the whole body is buffered into `Data` before the request is returned. See
    /// `buildURLRequestWithoutBody()` for the streamed-upload counterpart, which drains `body`
    /// itself, into memory too, for anything under
    /// `Internals.URLSessionUploadFile.inMemoryThreshold`, or a temporary file for anything larger.
    func buildURLRequest() async throws -> URLRequest {
        var request = try buildURLRequestWithoutBody()

        if let body {
            var data = Data()
            data.reserveCapacity(body.totalSize)

            for try await chunk in body.bytesSequence {
                chunk.append(to: &data)
            }

            request.httpBody = data
        }

        return request
    }

    /// URL/method/headers only; this deliberately never touches `body`. Pairs with
    /// `Internals.URLSessionClient.execute(request:streaming:delegate:onUploadProgress:)`, which
    /// drives `body` itself, via `uploadTask(with:from:)` or `uploadTask(with:fromFile:)`
    /// depending on size, see `Internals.URLSessionUploadFile`; both
    /// ignore whatever `httpBody`/`httpBodyStream` the request carries, so setting either here
    /// would be dead weight the caller has to know to not rely on rather than something actually
    /// used.
    func buildURLRequestWithoutBody() throws -> URLRequest {
        // Before the URL is parsed: the one that is refused for its port can be one `URL(string:)`
        // refuses too, and an error that carries it carries what is in it.
        //
        // `URLSession` answers a port that does not fit with a connection error: the same one the
        // other executor gives is thrown here.
        let url = url
        try validatePort(url: url)

        guard let requestURL = URL(string: url) else {
            throw InvalidRequestURLError(url: Self.describing(url: url))
        }

        // Before anything is added: `URLRequest` checks nothing, so a name of `X-A: injected` would
        // go out as the line `X-A: injected: v` and a NUL in a value as a NUL. `.nio` refuses both
        // (AsyncHTTPClient validates every request it sends), and so does this, with the same error.
        try Internals.HeaderValidation.validate(headers)

        // `URLRequest` checks nothing here either, and CFNetwork writes `httpMethod` on the request
        // line as it is: a `\r\n` in it starts a request of the caller's own.
        if let method {
            try Internals.MethodValidation.validate(method)
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = method ?? "GET"

        // Overrides `URLRequest`'s own default (`.useProtocolCachePolicy`), which, independent
        // of RequestDL's own `Internals.CacheControl`/`DataCache`, lets URLSession's own
        // `URLCache` answer from its own state before ever reaching the network. RequestDL owns
        // caching entirely itself; a second, invisible cache layer underneath URLSession does
        // nothing useful and only risks disagreeing with it.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        for (name, value) in headers {
            guard name.caseInsensitiveCompare("Cache-Control") == .orderedSame else {
                request.addValue(value, forHTTPHeaderField: name)
                continue
            }

            // `only-if-cached` is stripped from the wire header: CFNetwork itself, underneath
            // URLSession, honors this directive against its *own* cache before the request above
            // ever applies. Regardless of `request.cachePolicy`, a `Cache-Control:
            // only-if-cached` request URLSession has nothing cached for fails outright with
            // `NSURLErrorDomain` -2000 ("can't load from network").
            //
            // `Internals.CacheControl` already resolved what this directive means for RequestDL's
            // own cache before this request is ever built (see `effectiveCacheStrategy`). By the
            // time execution reaches here, forwarding it verbatim would only hand the same
            // decision to a second, stricter cache this package doesn't control and never asked
            // to be consulted only conditionally in the first place.
            let remaining =
                value
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.caseInsensitiveCompare("only-if-cached") != .orderedSame }

            guard !remaining.isEmpty else {
                continue
            }

            request.addValue(remaining.joined(separator: ", "), forHTTPHeaderField: name)
        }

        return request
    }
}

/// `url` failed to parse as a `Foundation.URL`. Mirrors `build(eventLoop:)`'s own failure mode,
/// where `HTTPClient.Request`'s URL parser rejects the same kind of malformed string.
struct InvalidRequestURLError: Error, Sendable {
    let url: String
}

#endif

// MARK: - String extension

extension String {

    /// Trims the separators that would otherwise be doubled when this is joined with a path.
    ///
    /// Only whitespace and slashes, at both ends. `"https://example.com/"` loses its trailing
    /// slash, and everything inside is left alone.
    ///
    /// - Important: Must not narrow this down to `.trimmingCharacters(in: .urlHostAllowed.inverted)`
    /// approximated by hand as "alphanumerics and `-._~`": that set is much narrower than
    /// `urlHostAllowed`, which also carries `[` and `]`, so a base URL with an IPv6 literal would
    /// get mangled: `http://[::1]` coming back as `http://[::1`. Naming what is actually being
    /// removed (whitespace and slashes) is both correct and impossible to get wrong the same way.
    func trimmingURLBoundaryCharacters() -> String {
        trimmingWhitespace(includingSlashes: true)
    }
}
