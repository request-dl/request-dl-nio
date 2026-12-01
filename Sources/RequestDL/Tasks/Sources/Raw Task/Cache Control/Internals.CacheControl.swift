//
// See LICENSE for this package's licensing information.
//

import Crypto
import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.Date
import struct Foundation.URL
import struct Foundation.URLComponents
import struct Foundation.UUID
#endif

extension Internals {

    struct CacheControl: Sendable {

        enum Output {
            case task(SessionTask)
            /// Nothing served from the cache: the request has to go out. `revalidation` is what was
            /// measured on the way, when the cache was consulted by a conditional request that did
            /// not settle the matter, and comes before whatever the request itself measures.
            ///
            /// `conditional` is set when the entry that was found is stale but has a validator: the
            /// request goes out asking whether it is still the answer, and a `304` is answered with
            /// the entry.
            case cache(
                (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)?,
                revalidation: [Internals.TransactionMetrics],
                conditional: Conditional? = nil
            )
        }

        /// A stored response that the request itself asks the origin about (RFC 9111 §4.3.1):
        /// `headers` are added to it, and a `304` that answers it is given the stored response.
        struct Conditional: Sendable {

            /// `If-None-Match` and `If-Modified-Since`, from the stored response.
            let headers: [(name: String, value: String)]

            /// The stored response, with the headers of the `304` that confirmed it, for the head
            /// of `notModified` to stand in for. `metrics` is where the request recorded its
            /// transaction, and the cache's own is added to it.
            ///
            /// The seed that comes with the response is what ends it, and has to live as long as
            /// the response does.
            ///
            /// - Throws: ``CachedResponseUnavailableError`` when the stored response cannot be
            /// given for this `304`: it came from the target of a redirect, or names another
            /// entity, or the stored response cannot be read. The caller makes the request again
            /// without conditions.
            let notModified:
                @Sendable (Internals.ResponseHead, Internals.RequestMetricsCollector?) async throws
                    -> (response: Internals.AsyncResponse, seed: Internals.TaskSeed)
        }

        // MARK: - Internal properties

        let requestConfiguration: RequestConfiguration
        let dataCache: DataCache
        let logger: Internals.TaskLogger?

        /// Whether the request runs on `.urlSession`, the one executor that cannot tell a chunked
        /// body that ended from one that was cut (see ``lacksProofOfCompleteness(_:)``).
        var isURLSessionExecutor = false

        /// The `Accept-Encoding` the executor adds to a request that has none of its own, from the
        /// session's decompression settings: what this session asks for, and so which encodings of
        /// a body it decodes. `nil` when it adds nothing.
        ///
        /// What a stored body is depends on it (see ``bodyEncodingField``), and `Vary:
        /// Accept-Encoding` is about it, though the header is added only when the request is sent,
        /// after the one this reads.
        var announcedAcceptEncoding: String?

        /// What runs the completeness probe of a response `.urlSession` cannot vouch for. `nil`
        /// leaves such a response out of the cache without asking.
        var completenessProbeClient: (any RequestExecutingClient)?

        /// Awaited by the cache writer before it allocates its buffer, and so before it reads the
        /// first chunk. Nothing sets it outside the tests, which hold the writer back with it to
        /// have a download run far ahead of the cache without depending on how the two happen to
        /// be scheduled.
        var beforeWriting: (@Sendable () async -> Void)?

        // MARK: - Internal methods

        func callAsFunction(_ client: any RequestExecutingClient) async -> Output {
            let startedAt = Date()
            let revalidation = Internals.RequestMetricsCollector()

            logger?.log(
                level: .debug,
                "Evaluating cache for request",
                additionalMetadata: [
                    "cache_strategy": .stringConvertible(String(describing: requestConfiguration.cacheStrategy))
                ]
            )

            var conditional: Conditional?

            // A request that has conditions or a range of its own is asking about the origin's
            // response, and what it is told is what the origin says of those: a stored response is
            // not given for it (RFC 9111 §4.3.2), unless it asked for nothing else.
            let bypassesStored = hasOwnConditions && effectiveCacheStrategy != .useCachedDataOnly

            if effectiveCacheStrategy != .ignoreCachedData, !bypassesStored {
                if let cachedData = await storedCachedData() {
                    let cachedSessionTask = await checkIfCachedDataStillValid(
                        client: client,
                        cached: cachedData,
                        startedAt: startedAt,
                        revalidation: revalidation
                    )

                    if let cachedSessionTask {
                        logger?.log(level: .debug, "Cache hit - returning cached session task")
                        return .task(cachedSessionTask)
                    }

                    conditional = await makeConditional(for: cachedData)
                } else if case .useCachedDataOnly = effectiveCacheStrategy {
                    logger?.log(
                        level: .warning,
                        "No cached data available, but strategy is 'useCachedDataOnly', returning error"
                    )
                    return .task(emptyCachedDataTask())
                }
            } else if bypassesStored {
                logger?.log(level: .info, "Cache not read - the request has conditions or a range of its own")
            } else {
                logger?.log(level: .info, "Cache ignored by strategy: ignoreCachedData")
            }

            return .cache(
                try? await cacheIfNeeded(
                    dataCache: dataCache,
                    requestConfiguration: requestConfiguration
                ),
                revalidation: revalidation.transactions(),
                conditional: conditional
            )
        }

        // MARK: - Private methods

        /// The response handed back when the caller demanded cached data and there is none.
        ///
        /// - Note: Was written out twice, identically. Once is enough.
        private func emptyCachedDataTask() -> SessionTask {
            SessionTask(
                Internals.AsyncResponse(
                    logger: logger,
                    uploadingBytes: .zero,
                    upload: .empty(),
                    decompressionDispatch: .skip,
                    readingMode: requestConfiguration.readingMode,
                    head: .throwing(EmptyCachedDataError()),
                    download: .empty()
                )
            )
        }

        private func storedCachedData() async -> CachedData? {
            guard requestConfiguration.isCacheEnabled else {
                return nil
            }

            guard
                let cachedData = await dataCache.getCachedData(
                    forKey: requestConfiguration.url,
                    policy: requestConfiguration.cachePolicy
                ),
                matchesVary(of: cachedData.cachedResponse)
            else {
                return nil
            }

            // What a redirect led to is not what this URL answers (see `cacheIfNeeded`), and the
            // releases before this one stored it under the URL that was requested: `.urlSession`
            // kept the final URL as the response's, so `/latest` went on answering with `/v1` for
            // as long as the entry was fresh. Not served, and not kept either, since nothing
            // will ever find it right.
            if Self.isRedirected(cachedData.cachedResponse.response, from: requestConfiguration.url) {
                logger?.log(
                    level: .info,
                    "Cache entry ignored - it answered a redirect, not the URL that was requested"
                )

                await dataCache.remove(
                    forKey: requestConfiguration.url,
                    ifDated: cachedData.cachedResponse.date
                )

                return nil
            }

            return cachedData
        }

        /// Whether the stored response may be given to this request, given the headers its
        /// `Vary` says it depends on (RFC 9111 §4.1).
        ///
        /// A stored response is kept per URL, so a request that disagrees is a miss, and its own
        /// response replaces the stored one.
        private func matchesVary(of cachedResponse: CachedResponse) -> Bool {
            guard matchesCredentials(of: cachedResponse), matchesBodyEncoding(of: cachedResponse) else {
                return false
            }

            let responseHeaders = RequestDL.HTTPHeaders(
                cachedResponse.response.headers.map { ($0.name, $0.value) }
            )

            switch varyFields(of: responseHeaders) {
            case .none:
                return true

            case .any:
                return false

            case .fields(let fields):
                guard let recorded = cachedResponse.varyRequestHeaders else {
                    return false
                }

                // The identity, which matched above, stands in for the credential headers.
                let standInForIdentity =
                    requestIdentityDigest != nil && recorded[Self.identityField] != nil
                    ? Self.credentialFields
                    : []

                return fields.allSatisfy {
                    standInForIdentity.contains($0) || recorded[$0] == requestValue(forVaryField: $0)
                }
            }
        }

        /// Whether this session decodes a body the way the one that stored the response did, for a
        /// response that names a `Content-Encoding`. See ``bodyEncodingField``.
        private func matchesBodyEncoding(of cachedResponse: CachedResponse) -> Bool {
            guard
                let recorded = cachedResponse.varyRequestHeaders?[Self.bodyEncodingField],
                Self.isEncoded(cachedResponse.response)
            else {
                return true
            }

            return recorded == (announcedAcceptEncoding ?? "")
        }

        /// Whether a response with these headers names an encoding other than `identity`.
        private static func isEncoded(_ head: Internals.ResponseHead) -> Bool {
            head.headerValues(named: "Content-Encoding")
                .flatMap { $0.split(separator: ",") }
                .map { $0.trimming(where: \.isWhitespace).lowercased() }
                .contains { !$0.isEmpty && $0 != "identity" }
        }

        /// The request headers that identify an account: `Authorization`, `Cookie` and
        /// `Proxy-Authorization`, by lowercased name. A `Cookie` is one the caller put on the
        /// request by hand, or one the session's `CookieJar` added: `RawTask` adds it before this
        /// is built, so a response fetched with a jar's cookies is never found by a request
        /// without them.
        private static let credentialFields = ["authorization", "cookie", "proxy-authorization"]

        /// Whether the stored response was stored for the credentials this request sends, or for
        /// the account it declares.
        ///
        /// `DataCache` keys entries by URL alone and is commonly one store for the whole process
        /// (`DataCache.shared`), so an app where more than one account is signed in over its
        /// lifetime could be given one account's response by another. A response stored for a
        /// request that carried credentials therefore records which ones (as digests, see
        /// ``requestValue(forVaryField:)``), and is given only to a request that sends the same:
        /// not to another account, and not to a request with no credentials at all. A response
        /// stored for a request with none carries no such record and is given to any request, as
        /// it always was.
        ///
        /// A request that declares a ``CacheIdentity`` is told apart by that instead, because the
        /// credentials of one account change (a refreshed token, a re-issued session cookie): its
        /// response records one digest of the identity (``identityField``) and no credential, and
        /// is given to a request that declares the same identity, and to no other. A request
        /// without an identity is not given a response that has one. A request with an identity is
        /// not given a response that was stored for credentials and no identity, since whose it
        /// is cannot be told; it is given one stored for none, which is public.
        private func matchesCredentials(of cachedResponse: CachedResponse) -> Bool {
            let recorded = cachedResponse.varyRequestHeaders
            let storedIdentity = recorded?[Self.identityField]

            if let requestIdentity = requestIdentityDigest {
                if let storedIdentity {
                    return storedIdentity == requestIdentity
                }

                return !recordsCredentials(recorded)
            }

            guard storedIdentity == nil else {
                return false
            }

            guard let recorded, recordsCredentials(recorded) else {
                return true
            }

            return Self.credentialFields.allSatisfy {
                recorded[$0] == requestValue(forVaryField: $0) || ($0 == "cookie" && coversRecordedCookies(recorded))
            }
        }

        /// Whether the record was written for a request that carried credentials: all three
        /// credential headers are in it.
        private func recordsCredentials(_ recorded: [String: String]?) -> Bool {
            guard let recorded else {
                return false
            }

            return Self.credentialFields.allSatisfy { recorded[$0] != nil }
        }

        /// Where a stored response keeps the digest of the ``CacheIdentity`` it was stored for.
        ///
        /// Not a header name, so it never collides with a `Vary` field: the `:` is not a character
        /// a field name can have. A name that was one made a response that varies on it a
        /// permanent miss, since the record held the digest where it kept the request's value.
        static let identityField = ":request-dl-identity"

        /// Where a stored response that names a `Content-Encoding` keeps the settings that decided
        /// whether its body was decoded (``announcedAcceptEncoding``). Not a header name, see
        /// ``identityField``.
        ///
        /// Each header and body are stored as they reached the caller, and the header keeps naming
        /// the encoding after a transport decoded it. A body stored by a session that decodes
        /// would be given labelled as encoded to one that does not (the code that decodes it by
        /// hand fails on it), and the other way round the caller gets bytes still compressed, which
        /// is what the network would not have given it. An entry without the record, stored before
        /// it existed, is given as before.
        static let bodyEncodingField = ":request-dl-body-encoding"

        /// The digest of the identity this request declares, or `nil` when it declares none.
        ///
        /// Leading and trailing whitespace does not count, and an identity that is empty after
        /// that is none: such a request is told apart by its credentials, which is the safe side
        /// (it is never taken for another account's). Digested with a field of its own, so that
        /// the same bytes as a credential are not the same value, and so that the identity is not
        /// written to the record as it is.
        ///
        /// When the cache has an `encryptionKey` the record is sealed, and the digest in it is an
        /// HMAC under a key derived from the key (`hmac-sha256:`) as well: a second layer, not the
        /// protection. Without one it is the plain SHA-256 (`sha256:`), which is not a secret: an
        /// identity with little entropy (a numeric user ID, an email address) can be recovered
        /// from a record someone can read, and that record has the response in plain text too.
        ///
        /// A record written with the other kind of digest, or
        /// under another key, does not match: it is a miss, and is replaced by the response.
        private var requestIdentityDigest: String? {
            guard let identity = requestConfiguration.cacheIdentity?.trimming(where: \.isWhitespace),
                !identity.isEmpty
            else {
                return nil
            }

            guard let encryptionKey = dataCache.encryptionKey else {
                return Self.digest(ofCredential: identity, field: "cache-identity")
            }

            return Self.keyedDigest(ofIdentity: identity, key: encryptionKey)
        }

        /// An HMAC-SHA256 of the identity under a key derived from the encryption key with a label
        /// of its own, so that the key that seals the entries (and the one that names them) is
        /// never used as a MAC key for this as well.
        static func keyedDigest(ofIdentity identity: String, key: DataCache.EncryptionKey) -> String {
            let identityKey = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: key.symmetricKey,
                info: Data("request-dl.cache.identity.v1".utf8),
                outputByteCount: 32
            )

            let mac = HMAC<SHA256>.authenticationCode(
                for: Data("request-dl.cache.credential.v1\ncache-identity\n\(identity)".utf8),
                using: identityKey
            )

            return "hmac-sha256:" + hex(of: mac)
        }

        private static func hex<Bytes: Sequence>(of bytes: Bytes) -> String where Bytes.Element == UInt8 {
            bytes.map { byte in
                let digits = String(byte, radix: 16)
                return digits.count == 1 ? "0" + digits : digits
            }
            .joined()
        }

        /// Where a stored response keeps the digest of each cookie it was fetched with, comma
        /// separated, next to the digest of the whole header. Not a header name (see
        /// ``identityField``), so it never collides with a `Vary` field.
        static let cookiePairsField = ":request-dl-cookie-pairs"

        /// Whether this request sends every cookie the stored response was fetched with, and
        /// maybe more.
        ///
        /// The digest of the whole `Cookie` header changes as soon as a jar gains a cookie that
        /// has nothing to do with who is signed in (an analytics id, a refreshed preference), and
        /// the stored response stopped being found: `.useCachedDataOnly` failed offline with the
        /// data on disk. What identifies the account is in the cookies the response was fetched
        /// with, and a request that sends all of them is the same account; one that sends other
        /// values, or none, is not, and still does not get it. Records written before this one
        /// have no list and are matched as they were, by the whole header.
        private func coversRecordedCookies(_ recorded: [String: String]) -> Bool {
            guard let recordedPairs = recorded[Self.cookiePairsField], !recordedPairs.isEmpty else {
                return false
            }

            return Set(recordedPairs.split(separator: ",").map(String.init)).isSubset(of: requestCookiePairDigests())
        }

        /// A digest for each `name=value` the request sends in its `Cookie` header.
        private func requestCookiePairDigests() -> Set<String> {
            Set(
                (requestConfiguration.headers["cookie"] ?? [])
                    .flatMap { $0.split(separator: ";") }
                    .map { $0.trimming(where: \.isWhitespace) }
                    .filter { !$0.isEmpty }
                    .map { Self.digest(ofCredential: $0, field: "cookie-pair") }
            )
        }

        private enum Vary {
            case none
            case any
            case fields([String])
        }

        private func varyFields(of responseHeaders: RequestDL.HTTPHeaders) -> Vary {
            let fields = directives(responseHeaders["Vary"] ?? [])
                .map { $0.lowercased() }
                .filter { !$0.isEmpty }

            if fields.contains("*") {
                return .any
            }

            return fields.isEmpty ? .none : .fields(Array(Set(fields)).sorted())
        }

        /// What this request sends for `field`, normalized the way it is recorded.
        ///
        /// For a credential header (`credentialFields`) it is a digest, never the value: the
        /// record is written to disk as it is, and unless the cache has an `encryptionKey` that
        /// is in the clear. A header the request does not send is `""`, so that "no credential"
        /// is told apart from any credential.
        private func requestValue(forVaryField field: String) -> String {
            var value = (requestConfiguration.headers[field] ?? [])
                .map { $0.trimming(where: \.isWhitespace) }
                .joined(separator: ", ")

            // Added by the executor when the request is sent, so not among the headers yet, and
            // what the response varies on is what was sent.
            if field == "accept-encoding", value.isEmpty {
                value = announcedAcceptEncoding ?? ""
            }

            guard Self.credentialFields.contains(field), !value.isEmpty else {
                return value
            }

            return Self.digest(ofCredential: value, field: field)
        }

        /// A SHA-256 of the credential, with the field name and a fixed prefix in front so the
        /// same bytes under another header, or in another place, do not give the same digest.
        ///
        /// A bearer token or a random session identifier cannot be recovered from it. A
        /// credential with little entropy (a Basic password) can be guessed from a record someone
        /// can read, which is what `DataCache.EncryptionKey` is for.
        static func digest(ofCredential value: String, field: String) -> String {
            let hash = SHA256.hash(data: Data("request-dl.cache.credential.v1\n\(field)\n\(value)".utf8))

            return "sha256:" + hex(of: hash)
        }

        /// The strategy actually applied, folding request-side ``CacheHeader`` directives on top
        /// of ``RequestConfiguration/cacheStrategy``.
        ///
        /// - Important: Only ever escalates towards a more network-averse strategy, never
        /// loosens what `.cacheStrategy(_:)` explicitly configured. Order-independent by
        /// construction, since it reads both inputs fresh rather than letting one `PropertyNode`
        /// overwrite what another wrote.
        private var effectiveCacheStrategy: CacheStrategy {
            // Read straight off the outgoing `Cache-Control` request header, not a typed
            // side-channel set by `CacheHeader`'s own `PropertyNode`. `HeaderGroup` (and
            // `Proxy.connectHeaders`/`Form`'s per-part headers) reconstruct their subtree by
            // searching for `LeafNode<HeaderNode>` specifically; a `CacheHeader` wrapped in
            // anything but a plain `HeaderNode` becomes invisible to that search and gets
            // silently dropped whenever it's nested inside one of those. Deriving from the
            // already-serialized header sidesteps the node-graph representation entirely, so it
            // keeps working no matter how the header got there: `CacheHeader`, a raw
            // `Headers { "Cache-Control": ... }`, nested in a group, or anything else.
            let requestDirectives = directives(requestConfiguration.headers["Cache-Control"] ?? [])
                .map { $0.lowercased() }

            // Gated on `isCacheEnabled`: `only-if-cached` addresses *any* cache in the request
            // path (a CDN or proxy downstream), which is a distinct thing from this package's own
            // on-disk cache. Escalating unconditionally would force `EmptyCachedDataError` on
            // every request carrying the directive even when the developer never opted into
            // local caching via `.cachePolicy(_:)`, turning a pure wire-level signal into an
            // always-on local failure.
            if requestDirectives.contains("only-if-cached"), requestConfiguration.isCacheEnabled {
                return .useCachedDataOnly
            }

            let requiresRevalidation = requestDirectives.contains {
                $0 == "no-cache" || $0.hasPrefix("no-cache=")
            }

            if requiresRevalidation, requestConfiguration.cacheStrategy == .returnCachedDataElseLoad {
                return .reloadAndValidateCachedData
            }

            return requestConfiguration.cacheStrategy
        }

        /// Whether the outgoing request declares `no-store` (RFC 7234 §5.2.1.5): this response
        /// must not be persisted to this package's on-disk cache.
        private var requestForbidsStoring: Bool {
            directives(requestConfiguration.headers["Cache-Control"] ?? [])
                .contains { $0.lowercased() == "no-store" }
        }

        /// Whether the outgoing request carries an `Authorization`, `Cookie` or
        /// `Proxy-Authorization` header.
        ///
        /// A response to such a request is stored, as a private cache may store it (RFC 9111
        /// §3.5 restricts only shared caches), but for those credentials and no others: see
        /// ``matchesCredentials(of:)``.
        private var requestCarriesCredentials: Bool {
            Self.credentialFields.contains { !(requestConfiguration.headers[$0] ?? []).isEmpty }
        }

        private func checkIfCachedDataStillValid(
            client: any RequestExecutingClient,
            cached cachedData: CachedData,
            startedAt: Date,
            revalidation: Internals.RequestMetricsCollector
        ) async -> SessionTask? {
            switch effectiveCacheStrategy {
            case .ignoreCachedData:
                return nil

            case .useCachedDataOnly:
                // The caller asked for what is stored, however old (as `returnCacheDataDontLoad`
                // does, and OkHttp's `FORCE_CACHE`, which accepts any staleness): its freshness is
                // not looked at, and it is not removed for its age. What cannot be given stale is
                // an entry that says it must be validated first (RFC 9111 §4.2.4 and §5.2.2.2),
                // and that is left where it is for a request that can validate it.
                if !isFresh(cachedData), requiresValidationWhenStale(cachedData) {
                    logger?.log(
                        level: .info,
                        "Cached data is stale and must be revalidated, but strategy is 'useCachedDataOnly'"
                    )
                    return emptyCachedDataTask()
                }

                return await makeCachedSession(
                    cachedData,
                    startedAt: startedAt,
                    revalidation: revalidation,
                    validated: true
                ) ?? emptyCachedDataTask()

            case .returnCachedDataElseLoad:
                return await makeCachedSession(cachedData, startedAt: startedAt, revalidation: revalidation)

            case .reloadAndValidateCachedData:
                guard
                    let cachedData = await validateCachedData(
                        client: client,
                        dataCache: dataCache,
                        cached: cachedData,
                        requestConfiguration: requestConfiguration,
                        revalidation: revalidation
                    )
                else { return nil }

                // Just confirmed by the origin, so its freshness lifetime does not decide whether
                // it is served now.
                return await makeCachedSession(
                    cachedData,
                    startedAt: startedAt,
                    revalidation: revalidation,
                    validated: true
                )
            }
        }

        /// - Parameter validated: The entry was just confirmed by the origin (a `304`, or a
        ///   response whose validators match). RFC 9111 §4.3.4 lets that response be used for the
        ///   request that triggered the validation even when its freshness lifetime is already
        ///   over, as with `max-age=0` or an `Expires` in the past, so only the checks that are
        ///   about the stored body are applied. Without it such an entry was removed right after
        ///   it was renewed and the body was downloaded again.
        ///
        /// Every removal here is of the entry as it was read (`cachedData.cachedResponse.date`),
        /// not of whatever is under the key by then: a revalidation that ran alongside this
        /// request may have renewed it, which moves its body, and the entry that replaced this one
        /// is not the one that failed to be read.
        func makeCachedSession(
            _ cachedData: CachedData,
            startedAt: Date,
            revalidation: Internals.RequestMetricsCollector,
            validated: Bool = false,
            isRetry: Bool = false
        ) async -> SessionTask? {
            let readDate = cachedData.cachedResponse.date

            // A body that does not match what the response says of it is of no use to anyone, and
            // is removed. An entry that is only old is not: it is what `useCachedDataOnly` serves
            // when the network is gone, and a response that replaces it takes its place.
            if !isBodyConsistent(cachedData) {
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: readDate)
                return nil
            }

            if !validated, !isFresh(cachedData) {
                return nil
            }

            // The first piece is read before anything is promised to the caller. An entry that
            // cannot be read (it fails to authenticate, or its files are gone) is a miss: once
            // the response is handed out, the only thing left to do with it is fail the stream.
            var body = cachedData.buffer

            guard let firstPiece = await Self.readPiece(of: &body) else {
                logger?.log(level: .debug, "Cache entry could not be read - treating it as a miss")
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: readDate)

                // Renewed while it was being read: what is under the key now is that entry, whole,
                // and reading it is the answer. Only once, and only for a different entry.
                if !isRetry,
                    let renewed = await dataCache.getCachedData(
                        forKey: requestConfiguration.url,
                        policy: requestConfiguration.cachePolicy
                    ),
                    renewed.cachedResponse.date != readDate
                {
                    return await makeCachedSession(
                        renewed,
                        startedAt: startedAt,
                        revalidation: revalidation,
                        validated: validated,
                        isRetry: true
                    )
                }

                return nil
            }

            let window = Internals.FlowControlWindow()

            let download = await Internals.DownloadBuffer(
                readingMode: requestConfiguration.readingMode,
                flowControl: window
            )

            let dataCache = dataCache
            let key = requestConfiguration.url

            // At the priority of the request, not a low one: the response is read by the caller of
            // this request, which is waiting on exactly what this feeds it.
            Self.startReplay(body, startingWith: firstPiece, into: download, window: window) {
                await dataCache.remove(forKey: key, ifDated: readDate)
            }

            // Nothing crossed the wire for this response, but it is still part of what happened to
            // the request: the revalidation that confirmed it came first, when there was one.
            let now = Date()
            let metrics = Internals.RequestMetricsCollector()

            for transaction in revalidation.transactions() {
                metrics.append(transaction)
            }

            metrics.append(
                Internals.TransactionMetrics(
                    source: .cache,
                    url: URL(string: requestConfiguration.url),
                    fetchStart: startedAt,
                    responseStart: now,
                    responseEnd: now
                )
            )

            return SessionTask(
                seed: .init {
                    // Wakes the replay if it is waiting for room, so it ends instead of staying
                    // parked on a reader that is gone.
                    window.release()
                    download.failed(Internals.TaskCancelledError())
                    download.close()
                },
                response: .init(
                    logger: logger,
                    uploadingBytes: .zero,
                    upload: .empty(),
                    decompressionDispatch: .skip,
                    readingMode: requestConfiguration.readingMode,
                    head: .constant(cachedData.cachedResponse.response),
                    download: download.stream
                ),
                metrics: metrics
            )
        }

        /// How much of a cached body is handed to the download buffer at a time.
        ///
        /// Large enough that a big entry is not read one reading-mode chunk (1 KiB by default)
        /// per trip to the file system, and small enough that the window is consulted often.
        static let replayPieceSize = 65_536

        /// Starts ``replay(_:startingWith:into:window:onUnreadable:)`` as an unstructured task.
        ///
        /// Not detached, and with no priority of its own: it inherits the one of the caller. The
        /// reader of `download` waits for what the replay feeds it, so a fixed low priority here
        /// is a priority inversion, a cached response stalled behind unrelated background work.
        @discardableResult
        static func startReplay(
            _ body: Internals.AnyBuffer,
            startingWith firstPiece: [UInt8] = [],
            into download: Internals.DownloadBuffer,
            window: Internals.FlowControlWindow,
            onUnreadable: (@Sendable () async -> Void)? = nil
        ) -> _Concurrency.Task<Void, Never> {
            _Concurrency.Task {
                await replay(body, startingWith: firstPiece, into: download, window: window, onUnreadable: onUnreadable)
            }
        }

        /// Feeds a cached body into `download`, one piece at a time, and waits for room in `window`
        /// between pieces.
        ///
        /// Handing the whole body over in one `append` read it into the download buffer's stream
        /// regardless of how fast the response was being read, so a large entry sat in memory
        /// whole behind a slow reader, which a response from the network never does.
        ///
        /// Ends, closing `download`, when the body is done, when `window` is released (the reader
        /// is gone or the task was cancelled), or when the entry cannot be read, which fails
        /// `download` instead of ending it as if the body were complete.
        ///
        /// - Parameters:
        ///   - firstPiece: What ``readPiece(of:)`` already took from the start of `body`, handed
        ///   over first.
        ///   - onUnreadable: Runs, before `download` is failed, when a later piece cannot be read.
        ///   The caller drops the entry there: the first piece vouches for the first chunk only,
        ///   and an entry left behind would fail at the same place on every request while it is
        ///   fresh.
        static func replay(
            _ body: Internals.AnyBuffer,
            startingWith firstPiece: [UInt8] = [],
            into download: Internals.DownloadBuffer,
            window: Internals.FlowControlWindow,
            onUnreadable: (@Sendable () async -> Void)? = nil
        ) async {
            var body = body

            if !firstPiece.isEmpty, !window.isReleased {
                download.append(Internals.Chunk(firstPiece))
            }

            while body.readableBytes > .zero, !window.isReleased {
                await window.waitUntilWritable()

                guard !window.isReleased else {
                    break
                }

                guard let piece = await readPiece(of: &body), !piece.isEmpty else {
                    await onUnreadable?()
                    download.failed(AsyncBytesReadError())
                    break
                }

                download.append(Internals.Chunk(piece))
            }

            download.close()
        }

        /// Takes the next piece off `body`, at most ``replayPieceSize`` bytes.
        ///
        /// - Returns: The piece, empty for a body with nothing left to read, and `nil` when what is
        /// left cannot be read: a stored body that fails to decrypt, or whose file is gone.
        static func readPiece(of body: inout Internals.AnyBuffer) async -> [UInt8]? {
            guard body.readableBytes > .zero else {
                return []
            }

            guard let piece = await body.readBytes(min(body.readableBytes, replayPieceSize)), !piece.isEmpty else {
                return nil
            }

            return piece
        }

        /// Asks the origin about a stored response that is not fresh, with the request that is going
        /// out anyway (RFC 9111 §4.3.1), instead of downloading the body again to find out that it
        /// did not change.
        ///
        /// Only for `returnCachedDataElseLoad`, the strategy that loads a stale response: the
        /// others either confirm it first (`reloadAndValidateCachedData`) or never load. Not for a
        /// request that has conditions or a range of its own, where what comes back is about those,
        /// and not for an entry that cannot be read, which the request replaces.
        private func makeConditional(for cachedData: CachedData) async -> Conditional? {
            guard
                effectiveCacheStrategy == .returnCachedDataElseLoad,
                requestConfiguration.isCacheEnabled,
                isBodyConsistent(cachedData),
                !hasOwnConditions
            else {
                return nil
            }

            let response = cachedData.response.headers
            var headers: [(name: String, value: String)] = []

            // A weak entity tag is as good as a strong one for `If-None-Match` (RFC 9110 §13.1.2),
            // and every `ETag` the response carried is sent, as the `HEAD` of a revalidation does.
            if let entityTags = response["ETag"], !entityTags.isEmpty {
                headers.append(("If-None-Match", entityTags.joined(separator: ", ")))
            }

            // With an entity tag, `If-Modified-Since` is ignored by the server (RFC 9110 §13.1.3),
            // but is still sent: an origin behind a cache that only knows dates would otherwise
            // get nothing to ask with.
            if let lastModified = response["Last-Modified"]?.first {
                headers.append(("If-Modified-Since", lastModified))
            }

            guard !headers.isEmpty else {
                return nil
            }

            // The first piece is read now, before the request goes out: an entry that fails to
            // open is not worth asking about.
            var body = cachedData.buffer

            guard await Self.readPiece(of: &body) != nil else {
                return nil
            }

            let control = self

            return Conditional(headers: headers) { head, metrics in
                try await control.serveNotModified(head, confirming: cachedData, metrics: metrics)
            }
        }

        /// Whether the request carries a condition or a range of its own.
        private var hasOwnConditions: Bool {
            Self.conditionalFields.contains { !(requestConfiguration.headers[$0] ?? []).isEmpty }
        }

        /// The request headers that make a request conditional or partial, and the request is not
        /// asked about the stored response when it has one of them.
        private static let conditionalFields = [
            "If-None-Match", "If-Modified-Since", "If-Match", "If-Unmodified-Since", "If-Range", "Range",
        ]

        /// Whether a `304` is about the stored response: when it carries an `ETag` and the stored
        /// response has one, they have to be the same entity (RFC 9111 §4.3.4, compared weakly as
        /// `If-None-Match` is, RFC 9110 §8.8.3.2). A `304` that names another one confirms nothing
        /// that is stored, and must not relabel the stored body with it.
        private static func confirms(_ headers: RequestDL.HTTPHeaders, _ stored: CachedResponse) -> Bool {
            // One entity tag to a header, whatever it holds: a comma can be part of the tag.
            func opaque(_ values: [String]) -> Set<String> {
                Set(
                    values
                        .map { $0.trimming(where: \.isWhitespace) }
                        .map { $0.hasPrefix("W/") ? String($0.dropFirst(2)) : $0 }
                )
            }

            let sent = opaque(headers["ETag"] ?? [])
            let kept = opaque(stored.response.headerValues(named: "ETag"))

            return sent.isEmpty || kept.isEmpty || !sent.isDisjoint(with: kept)
        }

        /// The response to give for a `304` that answered ``makeConditional(for:)``'s request.
        ///
        /// The stored response is renewed with the headers of the `304` (RFC 9111 §4.3.4) as a
        /// revalidation does, and what is given is the renewed entry: with its body, and the
        /// status and headers it has now.
        private func serveNotModified(
            _ head: Internals.ResponseHead,
            confirming cachedData: CachedData,
            metrics: Internals.RequestMetricsCollector?
        ) async throws -> (response: Internals.AsyncResponse, seed: Internals.TaskSeed) {
            let startedAt = Date()

            // A `304` from somewhere the request was sent on to is not about the stored response.
            // The URL answers with a redirect now, and what is stored under it is not one: it is
            // removed, or every request would send its validators on to the target and be made
            // again.
            guard !Self.isRedirected(head, from: requestConfiguration.url) else {
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: cachedData.cachedResponse.date)
                throw CachedResponseUnavailableError()
            }

            // A hop of the redirects that led here was sent cookies the request did not carry, so the
            // `304` is about other credentials than the ones the shared entry was stored for, and is
            // not what extends its life or what is served. The entry is not outdated for that, and is
            // left as it is, as it is by the revalidation `HEAD` and by what is stored.
            guard !(requestConfiguration.cookies?.hasSentCookiesTheRequestDidNot ?? false) else {
                logger?.log(level: .info, "Cache not served - a redirect carried cookies the request did not")
                throw CachedResponseUnavailableError()
            }

            let headers = RequestDL.HTTPHeaders(head.headers.map { ($0.name, $0.value) })

            // The origin says the current entity is another one, so what is stored is outdated as
            // well, and is removed for the same reason.
            guard Self.confirms(headers, cachedData.cachedResponse) else {
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: cachedData.cachedResponse.date)
                throw CachedResponseUnavailableError()
            }

            // What the origin confirmed is used for this request and not kept.
            let forbidsStoring = directives(headers["Cache-Control"] ?? []).contains { $0.lowercased() == "no-store" }

            var served = cachedData

            if forbidsStoring {
                logger?.log(level: .info, "Cache not renewed - the 304 says no-store")
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: cachedData.cachedResponse.date)
            } else if let updated = await renew(cachedData, with: headers) {
                served = updated
            }

            let collector = Internals.RequestMetricsCollector()

            guard
                let session = await makeCachedSession(
                    served,
                    startedAt: startedAt,
                    revalidation: collector,
                    validated: true
                )
            else {
                throw CachedResponseUnavailableError()
            }

            for transaction in session.metrics?.transactions() ?? [] {
                metrics?.append(transaction)
            }

            return (session.response, session.seed)
        }

        /// The stored response of `cachedData`, rewritten with the headers of the `304` that
        /// confirmed it, and read back.
        ///
        /// What is stored afterwards has to be this entry. The conditional request is a round
        /// trip, and the key can be written meanwhile by a request that did not match it (another
        /// account, a different `Vary`): that record is not what was confirmed, and is handed to no
        /// one on the strength of this response. Another revalidation of the same entry may have
        /// got there first, and what it left is just as good. The entry is checked against this
        /// request again for the same reason, since nothing above did.
        ///
        /// Written back whether or not a header changed. What revalidating confirms is that the
        /// stored response is current as of now (RFC 9111 §4.3.4), and that is carried by
        /// `CachedResponse.date`, which a server repeating the same `Cache-Control` leaves looking
        /// just as old as it was.
        private func renew(_ cachedData: CachedData, with headers: RequestDL.HTTPHeaders) async -> CachedData? {
            let modifiedHeaders = updateCacheHeaders(
                RequestDL.HTTPHeaders(cachedData.cachedResponse.response.headers.map { ($0.name, $0.value) }),
                with: headers
            )

            let cachedResponse = updateCachedResponse(cachedData.cachedResponse, with: modifiedHeaders)

            guard
                let updated = await dataCache.renewCached(
                    key: requestConfiguration.url,
                    cachedResponse: cachedResponse,
                    expecting: cachedData.cachedResponse,
                    policy: requestConfiguration.cachePolicy
                ),
                matchesVary(of: updated.cachedResponse)
            else {
                return nil
            }

            return updated
        }

        private func validateCachedData(
            client: any RequestExecutingClient,
            dataCache: DataCache,
            cached cachedData: CachedData,
            requestConfiguration: RequestConfiguration,
            revalidation: Internals.RequestMetricsCollector
        ) async -> CachedData? {
            guard
                let headers = await getUpdatedHeadersForCache(
                    client: client,
                    cached: cachedData,
                    revalidation: revalidation
                )
            else { return nil }

            // The origin says what it confirmed must not be stored. It is not kept, and it is not
            // used either: the request is answered from the network instead.
            if directives(headers["Cache-Control"] ?? []).contains(where: { $0.lowercased() == "no-store" }) {
                logger?.log(level: .info, "Cache not renewed - the validation response says no-store")
                await dataCache.remove(forKey: requestConfiguration.url, ifDated: cachedData.cachedResponse.date)
                return nil
            }

            return await renew(cachedData, with: headers)
        }

        private func getUpdatedHeadersForCache(
            client: any RequestExecutingClient,
            cached cachedData: CachedData,
            revalidation: Internals.RequestMetricsCollector
        ) async -> RequestDL.HTTPHeaders? {
            // Nothing to confirm it with: the answer to a `HEAD` can only be "a response", and one
            // that has neither validator is never accepted below. The request that follows is the
            // same either way, so this one is not sent.
            guard hasValidator(cachedData.response.headers) else {
                logger?.log(level: .info, "Cache not validated - the entry has no ETag or Last-Modified to send")
                return nil
            }

            var requestConfiguration = requestConfiguration
            requestConfiguration.method = "HEAD"

            // The `HEAD` goes straight to the client, not through the step of `RawTask` that gives
            // a request its `User-Agent`: a server that refuses a request with none would answer
            // every revalidation with an error and turn it into a full download.
            requestConfiguration.applyDefaultUserAgent(isURLSessionExecutor: isURLSessionExecutor)

            // Conditional request headers. Copying `ETag` and `Last-Modified` straight onto the
            // request tells the server nothing: those are response headers. A server only
            // answers 304 when it is asked with `If-None-Match` or `If-Modified-Since`: without
            // these the 304 branch below is unreachable and every revalidation downloads the
            // whole body again.
            setConditionalHeader(
                &requestConfiguration.headers,
                named: "If-None-Match",
                from: cachedData.response.headers["ETag"]
            )

            setConditionalHeader(
                &requestConfiguration.headers,
                named: "If-Modified-Since",
                from: cachedData.response.headers["Last-Modified"]
            )

            guard
                let head = try? await client.revalidationHead(
                    configuration: requestConfiguration,
                    logger: logger,
                    metrics: revalidation
                )
            else { return nil }

            // A redirect hop of the conditional request was sent cookies the request did not carry:
            // what it confirms is about other credentials than the ones the entry was stored for,
            // and must not extend the life of the shared entry.
            if requestConfiguration.cookies?.hasSentCookiesTheRequestDidNot ?? false {
                logger?.log(level: .info, "Cache not validated - a redirect carried cookies the request did not")
                return nil
            }

            if head.status.code == 304 {
                logger?.log(level: .info, "Cache validated (304 Not Modified), reusing cached data")
                // The fresh 304 response's own headers, not the stale cached ones: a 304 is where
                // the server sends an updated `Cache-Control`/`Expires` to extend freshness (RFC
                // 9111 §4.3.4), and `updateCacheHeaders` below only refreshes a directive from what
                // this method returns. Returning the cached headers would make both sides of that
                // comparison identical, so `validateCachedData` would never refresh
                // `CachedResponse.date` and revalidation could never extend an already-stale
                // entry's life.
                let headers = RequestDL.HTTPHeaders(head.headers.map { ($0.name, $0.value) })

                guard Self.confirms(headers, cachedData.cachedResponse) else {
                    logger?.log(level: .info, "Cache invalidated (the 304 names another ETag), will fetch fresh data")
                    return nil
                }

                return headers
            }

            // Both sides defaulted before comparing. `response.headers[name]` is optional and the
            // cached side has `?? []` applied, so a server that sends neither header would compare
            // `nil` against `[]`, which is not equal, and invalidate an entry that is in fact
            // unchanged.
            //
            // `hasValidatorEvidence` tracks whether at least one of the two validators was actually
            // present (not just equal) to compare. Without it, a non-304 response carrying neither
            // `ETag` nor `Last-Modified` would compare `[] == []` on every iteration, vacuously
            // "matching", and the cached entry would be treated as still valid with nothing behind
            // that conclusion: a HEAD answered with 404, 410, or 503 (or a plain 200 the server
            // chose not to make conditional) means the origin itself did not say "unchanged".
            var hasValidatorEvidence = false

            for name in ["Last-Modified", "ETag"] {
                let fresh = head.headerValues(named: name)
                let cached = cachedData.response.headers[name] ?? []

                guard fresh == cached else {
                    logger?.log(
                        level: .info,
                        "Cache invalidated (status: \(head.status.code)), will fetch fresh data"
                    )
                    return nil
                }

                if !fresh.isEmpty {
                    hasValidatorEvidence = true
                }
            }

            // A `HEAD` that matches the validators and reports another size than the stored one is
            // not the same representation (RFC 9111 §4.3.5): the stored body is not served.
            let storedLength = cachedData.response.headers["Content-Length"] ?? []
            let freshLength = head.headerValues(named: "Content-Length")

            if !storedLength.isEmpty, !freshLength.isEmpty, storedLength != freshLength {
                logger?.log(
                    level: .info,
                    "Cache invalidated (the HEAD reports another Content-Length), will fetch fresh data"
                )
                return nil
            }

            guard hasValidatorEvidence else {
                logger?.log(
                    level: .info,
                    "Cache invalidated (status: \(head.status.code), no validators to compare), will fetch fresh data"
                )
                return nil
            }

            return RequestDL.HTTPHeaders(head.headers.map { ($0.name, $0.value) })
        }

        /// Whether a response has an `ETag` or a `Last-Modified`, which is what a request that
        /// confirms it is made of.
        private func hasValidator(_ headers: RequestDL.HTTPHeaders) -> Bool {
            !(headers["ETag"] ?? []).isEmpty || !(headers["Last-Modified"] ?? []).isEmpty
        }

        /// Sets a conditional request header from the values the cached response carries.
        private func setConditionalHeader(
            _ headers: inout RequestDL.HTTPHeaders,
            named name: String,
            from values: [String]?
        ) {
            guard let values, !values.isEmpty else {
                return
            }

            headers.remove(name: name)

            for value in values {
                headers.add(name: name, value: value)
            }
        }

        /// Updates the stored response with the headers of the `304` that confirmed it (RFC 9111
        /// §3.2, §4.3.4): each header the `304` carries replaces every instance of it in the stored
        /// response, except the ones that describe the body or the connection (see
        /// ``CachedResponse/headersNotUpdatedByRevalidation``), which a `304` does not speak for.
        ///
        /// - Important: The new value has to win, as a whole. `Cache-Control` is replaced, not
        /// merged directive by directive: what the server stopped saying it no longer says, and a
        /// `max-age` that stays outranks the `Expires` the `304` sends (RFC 9111 §5.3), so the
        /// server could never shorten a lifetime but by repeating it. `ETag`, `Last-Modified` and
        /// `Date` are replaced too, so the next conditional request carries the validator the
        /// server has now.
        private func updateCacheHeaders(
            _ cachedHeaders: RequestDL.HTTPHeaders,
            with newHeaders: RequestDL.HTTPHeaders
        ) -> RequestDL.HTTPHeaders {
            var merged = cachedHeaders

            var names: [String] = []

            for header in newHeaders where !names.contains(where: { $0.lowercased() == header.name.lowercased() }) {
                names.append(header.name)
            }

            // What the `304` says is for the connection it came on (RFC 9110 §7.6.1) is not the
            // response's.
            let nominated = Set(
                (newHeaders["Connection"] ?? [])
                    .flatMap { $0.split(separator: ",") }
                    .map { $0.trimming(where: \.isWhitespace).lowercased() }
            )

            for name in names
            where !CachedResponse.headersNotUpdatedByRevalidation.contains(name.lowercased())
                && !nominated.contains(name.lowercased())
            {
                replaceHeader(&merged, with: newHeaders, for: name)
            }

            // `Age` is how old the response already was when it was received, counted from there
            // on. What was just confirmed is as old as this response says, which is no age at all
            // when it carries none. Left in place, the one the stored response arrived with would
            // be added to the age of an entry whose clock has just restarted.
            merged.remove(name: "Age")

            for value in newHeaders["Age"] ?? [] {
                merged.add(name: "Age", value: value)
            }

            return merged
        }

        private func replaceHeader(
            _ headers: inout RequestDL.HTTPHeaders,
            with newHeaders: RequestDL.HTTPHeaders,
            for name: String
        ) {
            guard let values = newHeaders[name], !values.isEmpty else {
                return
            }

            guard headers[name] ?? [] != values else {
                return
            }

            headers.remove(name: name)

            for value in values {
                headers.add(name: name, value: value)
            }
        }

        private func updateCachedResponse(
            _ cachedResponse: CachedResponse,
            with updatedHeaders: RequestDL.HTTPHeaders
        ) -> CachedResponse {
            .init(
                response: .init(
                    url: cachedResponse.response.url,
                    status: cachedResponse.response.status,
                    version: cachedResponse.response.version,
                    headers: updatedHeaders.map { Internals.ResponseHead.HeaderField(name: $0.name, value: $0.value) },
                    isKeepAlive: cachedResponse.response.isKeepAlive
                ),
                policy: cachedResponse.policy,
                varyRequestHeaders: cachedResponse.varyRequestHeaders,
                entryID: cachedResponse.entryID
            )
        }

        private func isAny(_ vary: Vary) -> Bool {
            if case .any = vary {
                return true
            }

            return false
        }

        /// Whether a response with this status may be stored at all: RFC 9110 §15.1's
        /// heuristically cacheable set (the codes RFC 9111 §4.2.2 lets a cache store without
        /// explicit freshness information).
        ///
        /// Storing anything else was actively harmful here: an entry with no `max-age`/`Expires`
        /// was treated as valid indefinitely, so one transient `503` was replayed by
        /// `.returnCachedDataElseLoad` on every later request, without ever asking the network
        /// again. The errors left in the set (`404`, `405`, `410`, `414`, `501`) are stored only
        /// with a freshness of their own. `206 Partial Content` is excluded the same way: it would serve a
        /// byte range to a later request for the whole resource.
        private static func isCacheableByDefault(statusCode: UInt) -> Bool {
            [200, 203, 204, 300, 301, 308, 404, 405, 410, 414, 501].contains(statusCode)
        }

        /// Whether `head` was answered by another URL than `requestURL`, which is what a followed
        /// redirect looks like from here.
        ///
        /// Compared as the key is: the scheme and the host in lowercase, no fragment, and an empty
        /// path as `/`, so that the two spellings of one URL are not taken for a redirect (that
        /// would leave a response out of the cache for no reason). A trailing slash, the query and
        /// the port do count, since `301 /docs` to `/docs/` is a redirect. A head that does not say
        /// where it came from is not one.
        static func isRedirected(_ head: Internals.ResponseHead, from requestURL: String) -> Bool {
            guard !head.url.isEmpty, head.url != requestURL else {
                return false
            }

            func normalized(_ string: String) -> String? {
                guard var components = URLComponents(string: string) else {
                    return nil
                }

                components.fragment = nil
                components.scheme = components.scheme?.lowercased()
                components.host = components.host?.lowercased()

                if components.path.isEmpty {
                    components.path = "/"
                }

                return components.string
            }

            guard let answered = normalized(head.url), let requested = normalized(requestURL) else {
                return true
            }

            return answered != requested
        }

        private func cacheIfNeeded(
            dataCache: DataCache,
            requestConfiguration: RequestConfiguration
        ) async throws -> (@Sendable (Internals.ResponseHead) -> Internals.AsyncStream<Internals.Chunk>?)? {
            guard requestConfiguration.isCacheEnabled else {
                return nil
            }

            // The closure below runs when the head arrives, on whatever is delivering the response
            // (an event loop), which is not this request's task. The write is this request's work,
            // and has to run at its priority.
            let priority = _Concurrency.Task.currentPriority

            return { head -> Internals.AsyncStream<Internals.Chunk>? in
                let headHeaders = RequestDL.HTTPHeaders(head.headers.map { ($0.name, $0.value) })

                let vary = varyFields(of: headHeaders)

                guard
                    Self.isCacheableByDefault(statusCode: head.status.code),
                    // An error is only kept when it says for how long: see `isHeuristicallyFresh`.
                    head.status.code < 400 || declaresFreshnessLifetime(headHeaders),
                    allowsStoring(headHeaders),
                    !requestForbidsStoring,
                    // `Vary: *` is a response that no later request can be said to match.
                    !isAny(vary)
                else {
                    return nil
                }

                // The entry is keyed by the URL that was asked for. What a redirect led to is not
                // what that URL answers: `/latest` is `302 /v1` today and `302 /v2` tomorrow, and
                // storing `/v1`'s body under `/latest` would keep serving it, for as long as it
                // is fresh, without the redirect that decides which one it is ever being seen
                // again. The target is stored when it is asked for directly.
                guard !Self.isRedirected(head, from: requestConfiguration.url) else {
                    logger?.log(
                        level: .info,
                        "Response will not be cached - it answered a redirect, not the URL that was requested"
                    )
                    return nil
                }

                // A redirect hop the jar sent cookies the request did not: this response was
                // fetched with credentials that are not the ones recorded with it below.
                guard !(requestConfiguration.cookies?.hasSentCookiesTheRequestDidNot ?? false) else {
                    logger?.log(
                        level: .info,
                        "Response will not be cached - a redirect carried cookies the request did not"
                    )
                    return nil
                }

                // What nothing says is whole is only stored when the probe can be asked.
                let probe: CompletenessProbe?

                if lacksProofOfCompleteness(head) {
                    guard
                        let client = completenessProbeClient,
                        CompletenessProbe.isApplicable(to: head)
                    else {
                        logger?.log(
                            level: .info,
                            "Response will not be cached - nothing proves its body arrived whole",
                            additionalMetadata: [
                                "status": .stringConvertible(head.status.code)
                            ]
                        )
                        return nil
                    }

                    probe = CompletenessProbe(
                        client: client,
                        requestConfiguration: requestConfiguration,
                        logger: logger
                    )
                } else {
                    probe = nil
                }

                // What the response varies on, and, when the request carried credentials, which
                // ones: all three headers, `""` for those it did not send, so that the entry is
                // not given to a request with none. A request that declared an identity records
                // that instead, and none of the credentials: they change with the account's
                // session, and the identity is what the account is.
                var fields: [String] = []

                if case .fields(let varyFields) = vary {
                    fields = varyFields
                }

                let identityDigest = requestIdentityDigest

                if identityDigest != nil {
                    fields.removeAll { Self.credentialFields.contains($0) }
                } else if requestCarriesCredentials {
                    fields = Array(Set(fields).union(Self.credentialFields)).sorted()
                }

                let varyRequestHeaders: [String: String]? = {
                    let isEncoded = Self.isEncoded(head)

                    guard !fields.isEmpty || identityDigest != nil || isEncoded else {
                        return nil
                    }

                    var recorded = Dictionary(uniqueKeysWithValues: fields.map { ($0, requestValue(forVaryField: $0)) })

                    if isEncoded {
                        recorded[Self.bodyEncodingField] = announcedAcceptEncoding ?? ""
                    }

                    if let identityDigest {
                        recorded[Self.identityField] = identityDigest
                        return recorded
                    }

                    let cookiePairs = requestCookiePairDigests()

                    if !cookiePairs.isEmpty {
                        recorded[Self.cookiePairsField] = cookiePairs.sorted().joined(separator: ",")
                    }

                    return recorded
                }()

                // A capacity hint for the allocation below, not a correctness check, so `0` is a
                // fine stand-in when the header is absent.
                let contentLength = contentLength(headers: headHeaders["Content-Length"] ?? []) ?? 0

                // Read exactly once, by the task below. Buffering until that read begins
                // covers the hop it takes to get going, and from then on only the gap between
                // the download and the disk writer stays in memory.
                //
                // Metered, so that gap has a limit: past it the download gives up on the cache
                // (see `Internals.DownloadBuffer.cacheBacklogLimit`) instead of buffering the rest
                // of a body for a writer that is not keeping up.
                let asyncBuffers = Internals.DownloadBuffer.makeCacheStream()

                dataCache.trackWrite(priority: priority) {
                    // On every exit path. Without it, a task that gives up before reaching the
                    // loop leaves behind a stream nobody will ever drain, and the download goes
                    // on feeding it for the rest of the response. Closing makes every later
                    // append a no op, so the producer stops buffering without having to know
                    // that its reader is gone.
                    defer { asyncBuffers.close() }

                    await beforeWriting?()

                    guard
                        var cacheBuffer = await dataCache.allocateBuffer(
                            key: requestConfiguration.url,
                            cachedResponse: .init(
                                response: head,
                                policy: requestConfiguration.cachePolicy,
                                varyRequestHeaders: varyRequestHeaders,
                                entryID: UUID()
                            ),
                            contentLength: Int64(contentLength)
                        )
                    else {
                        logger?.log(
                            level: .warning,
                            "Could not allocate a cache buffer - response will not be cached"
                        )
                        return
                    }

                    do {
                        try await Self.write(asyncBuffers, to: &cacheBuffer)

                        // Not asked when no tier kept the body: there is nothing to complete, and the
                        // byte count it would be asked about (0, once both tiers were given up on)
                        // is not the length of anything stored. The probe would send a request for
                        // nothing and log a truncation that did not happen.
                        if let probe, !cacheBuffer.hasNowhereToWrite {
                            let verdict = await probe.run(response: head, receivedBytes: cacheBuffer.readableBytes)

                            guard verdict == .complete else {
                                logger?.log(
                                    level: .info,
                                    "Response will not be cached - the completeness probe said \(verdict)"
                                )
                                await dataCache.discardFailedWrite(cacheBuffer, forKey: requestConfiguration.url)
                                return
                            }
                        }

                        // Corrects the usage estimate `allocateBuffer` above set from
                        // `contentLength` (a pre-write hint, `0` for chunked/unknown-length
                        // responses) to the real byte count now that it's known. See
                        // `DataCache.finalizeWrite(_:contentLengthHint:)`.
                        await dataCache.finalizeWrite(cacheBuffer, contentLengthHint: Int64(contentLength))

                        logger?.log(
                            level: .debug,
                            "Cached response saved",
                            additionalMetadata: [
                                "size_bytes": .stringConvertible(cacheBuffer.readableBytes)
                            ]
                        )
                    } catch let error as Internals.CacheBacklogExceededError {
                        logger?.log(level: .warning, "Response will not be cached - \(error)")
                        await dataCache.discardFailedWrite(cacheBuffer, forKey: requestConfiguration.url)
                    } catch let error as Internals.CacheStreamAfterEndError {
                        logger?.log(level: .debug, "Response will not be cached - \(error)")
                        await dataCache.discardFailedWrite(cacheBuffer, forKey: requestConfiguration.url)
                    } catch {
                        logger?.log(level: .error, "Failed to cache response: \(String(describing: error))")
                        await dataCache.discardFailedWrite(cacheBuffer, forKey: requestConfiguration.url)
                    }
                }

                return asyncBuffers
            }
        }

        /// Writes the chunks of a response to `cacheBuffer` until the stream ends, or until the
        /// buffer has no tier left to write to.
        ///
        /// The stream keeps what has not been read yet, and the download feeds it as fast as the
        /// network gives chunks, which is faster than this loop takes them out (one task hop and
        /// a copy per chunk, a kilobyte each by default). Once every tier has been given up on
        /// the loop would only read the rest of the body to throw it away, while it piled up in
        /// the stream: a body of a gigabyte held more than half a gigabyte of the process on
        /// the NIO executors. Stopping here, and closing the stream, makes every later append a
        /// no op.
        static func write(
            _ asyncBuffers: Internals.AsyncStream<Internals.Chunk>,
            to cacheBuffer: inout DataCache.Buffer
        ) async throws {
            guard !cacheBuffer.hasNowhereToWrite else {
                asyncBuffers.close()
                return
            }

            for try await chunk in asyncBuffers {
                // The chunk is the very value the reader of the download holds too. Writing it
                // reads nothing and copies nothing but into the tiers themselves.
                await cacheBuffer.writeData(chunk.data)

                if cacheBuffer.hasNowhereToWrite {
                    asyncBuffers.close()
                    return
                }
            }
        }

        /// Whether this response was delivered by an executor that cannot say its body is whole,
        /// and has nothing else that does.
        ///
        /// A body with a `Content-Length` is checked against it, on every executor. The NIO
        /// executors end a chunked body with its terminating chunk and fail the request when the
        /// connection closes before it. CFNetwork, under `.urlSession`, reports a chunked body that
        /// was cut between two chunks as a complete one. It shows the chunked framing as
        /// `Transfer-Encoding: Identity` (and nothing else about it), which, with no
        /// `Content-Length`, is what is left to go by. An HTTP/2 response has neither header, and a
        /// stream that ends early fails there.
        private func lacksProofOfCompleteness(_ head: Internals.ResponseHead) -> Bool {
            guard isURLSessionExecutor else {
                return false
            }

            guard head.headerValues(named: "Content-Length").isEmpty else {
                return false
            }

            return !head.headerValues(named: "Transfer-Encoding").isEmpty
        }

        /// Whether the stored body is the one the response says it has.
        private func isBodyConsistent(_ cachedData: CachedData) -> Bool {
            let headers = cachedData.response.headers

            // The cached byte count is only checked against `Content-Length` when that check can
            // mean something. `Content-Length` is absent entirely for chunked transfer and most
            // HTTP/2 responses, leaving nothing valid to compare against. `Content-Encoding`
            // present means the cached bytes are already decompressed, while `Content-Length`
            // still reflects the compressed size on the wire (see `Internals.Client.swift`: the
            // header survives decompression under both `.nio` and `.urlSession`).
            //
            // Skipping the check in these cases trades away its only defense against a body
            // truncated by something other than a stream error (already handled by the write
            // path's own error handling). That's an acceptable trade: the alternative was every
            // chunked or compressed response permanently missing the cache.
            //
            // One truncation does not raise a stream error: `.urlSession` reports a chunked body
            // cut between two chunks as complete. Those never get here, because
            // `lacksProofOfCompleteness(_:)` keeps them out of the cache when they are written.
            if let contentLength = contentLength(headers: headers["Content-Length"] ?? []),
                (headers["Content-Encoding"] ?? []).isEmpty,
                cachedData.buffer.readableBytes != contentLength
            {
                return false
            }

            return true
        }

        /// Whether the entry is within its freshness lifetime (RFC 9111 §4.2).
        ///
        /// The lifetime is what the response declares, `max-age` or else `Expires`. A response that
        /// declares none has the one a cache may estimate (§4.2.2), see
        /// ``isHeuristicallyFresh(_:)``. An entry that carries `no-cache` is never fresh: it is
        /// there for its validators, and can only be used after the origin confirmed it.
        private func isFresh(_ cachedData: CachedData) -> Bool {
            let headers = cachedData.response.headers

            if containsNoCache(headers: headers["Cache-Control"] ?? []) {
                return false
            }

            // A freshness value that is there and cannot be read is a stale response, not a
            // missing value (RFC 9111 §4.2.1, §5.3): ignoring it kept the entry fresh for as long
            // as the other directive said, or for ever when there was none, and `Expires: 0` is
            // what servers send to say "already expired".
            //
            // `Expires` only counts when there is no `max-age` at all (RFC 9111 §5.3), however the
            // `max-age` reads: a response that carries both, `max-age=3600` with the `Expires: 0`
            // a legacy stack adds next to it, is fresh for an hour. A `max-age` that is there and
            // cannot be read is stale on its own account, below.
            let maxAge = maxAgeSeconds(headers: headers["Cache-Control"] ?? [])

            if case .absent = maxAge, (headers["Expires"] ?? []).isEmpty {
                return isHeuristicallyFresh(cachedData)
            }

            if case .absent = maxAge {
                let expires = headers["Expires"] ?? []

                if !expires.isEmpty {
                    guard let expiresDate = expiresDate(headers: expires), expiresDate >= Date() else {
                        return false
                    }
                }
            }

            switch maxAge {
            case .absent:
                break

            case .invalid:
                return false

            case .seconds(let maxAge):
                // `>= .zero` is implied by `.seconds`: `max-age=0` is a valid, common directive
                // ("cacheable, but revalidate before every reuse") and has to make the entry
                // immediately stale, not skip this check entirely.
                //
                // The age the response had when it was received counts too (RFC 9111 §4.2.3): a
                // CDN that sends `Age: 3500` with `max-age=3600` has 100 seconds left, not 3600.
                //
                // `Double`, not `TimeInterval`. Same type, one fewer Foundation import.
                let age = Double(ageSeconds(headers: headers["Age"] ?? []))

                if cachedData.cachedResponse.date.advanced(by: Double(maxAge) - age) < Date() {
                    return false
                }
            }

            return true
        }

        /// The longest a response with no freshness of its own is kept fresh: a day, as browsers
        /// cap it, however long ago the resource last changed.
        private static let heuristicFreshnessCeiling: Double = 86_400

        /// Whether an entry that declares no freshness lifetime is still within the one estimated
        /// for it: a tenth of the time between `Last-Modified` and the response's `Date`, at most
        /// a day (RFC 9111 §4.2.2).
        ///
        /// A resource that changed an hour before it was fetched is likely to change again soon,
        /// and one that did not change in a year is not. Without a `Last-Modified` there is nothing
        /// to estimate from, and the entry is not fresh: it is kept for its validators, for a
        /// request that revalidates, and for `useCachedDataOnly`.
        ///
        /// A response that is an error (4xx, 5xx) is never estimated. It is reused only when it says
        /// for how long, so that a `404` for something not created yet does not outlive its
        /// creation, which nothing in the response would tell the cache about.
        private func isHeuristicallyFresh(_ cachedData: CachedData) -> Bool {
            guard cachedData.response.status.code < 400 else {
                return false
            }

            let headers = cachedData.response.headers

            guard
                let modified = (headers["Last-Modified"] ?? []).first
                    .flatMap({ Date(httpDate: $0.trimming(where: \.isWhitespace)) })
            else {
                return false
            }

            // `Date` is when the origin says the response was generated; the time it was stored
            // stands in when it does not say.
            let generated =
                (headers["Date"] ?? []).first
                .flatMap { Date(httpDate: $0.trimming(where: \.isWhitespace)) }
                ?? cachedData.cachedResponse.date

            let lifetime = min(generated.timeIntervalSince(modified) / 10, Self.heuristicFreshnessCeiling)

            guard lifetime > .zero else {
                return false
            }

            let age = Double(ageSeconds(headers: headers["Age"] ?? []))

            return cachedData.cachedResponse.date.advanced(by: lifetime - age) >= Date()
        }

        /// Whether a response that is stale may not be used before the origin has confirmed it:
        /// `must-revalidate` (RFC 9111 §5.2.2.2), or `no-cache`, which is that on every use.
        private func requiresValidationWhenStale(_ cachedData: CachedData) -> Bool {
            directives(cachedData.response.headers["Cache-Control"] ?? []).contains {
                let directive = $0.lowercased()
                return directive == "must-revalidate" || directive == "no-cache" || directive.hasPrefix("no-cache=")
            }
        }

        /// Whether a response says for how long it may be reused, with a `max-age` or an `Expires`
        /// that has not passed.
        private func declaresFreshnessLifetime(_ headers: RequestDL.HTTPHeaders) -> Bool {
            switch maxAgeSeconds(headers: headers["Cache-Control"] ?? []) {
            case .seconds(let seconds):
                return seconds > 0

            case .invalid:
                return false

            case .absent:
                guard let expires = expiresDate(headers: headers["Expires"] ?? []) else {
                    return false
                }

                return expires > Date()
            }
        }

        // MARK: - Private methods, header parsing

        /// Whether `Cache-Control` and the validators let the response be written down.
        ///
        /// Only `no-store` forbids it (RFC 9111 §3, §5.2.2.5). `no-cache` allows storing and
        /// asks for the origin's confirmation before every use (§5.2.2.4): a response that says
        /// `no-cache` and has an `ETag` or a `Last-Modified` is what a request that confirms it can
        /// use (``CacheStrategy/reloadAndValidateCachedData``, or the conditional request of
        /// ``CacheStrategy/returnCachedDataElseLoad``), and URLSession and OkHttp keep it. It is
        /// not given by ``CacheStrategy/useCachedDataOnly``, which cannot confirm it. One with
        /// nothing to confirm it with can never be used, so it is not stored.
        private func allowsStoring(_ headers: RequestDL.HTTPHeaders) -> Bool {
            var hasNoCache = false

            for directive in directives(headers["Cache-Control"] ?? []) {
                let directive = directive.lowercased()

                if directive == "no-store" {
                    return false
                }

                if directive == "no-cache" || directive.hasPrefix("no-cache=") {
                    hasNoCache = true
                }
            }

            guard hasNoCache else {
                return true
            }

            return hasValidator(headers)
        }

        /// Whether the response asks not to be served without the origin's confirmation, or not to
        /// be written down: `no-cache` and `no-store`. What may be stored is ``allowsStoring(_:)``.
        ///
        /// - Note: `no-store` is honoured as of 4.0. It was ignored, and it is the stronger of
        /// the two: `no-cache` allows storing as long as the entry is revalidated before reuse,
        /// while `no-store` forbids writing it down at all. A response carrying it was being
        /// persisted to disk regardless, which for anything with an `Authorization` header or a
        /// session cookie in the body is the exact case the directive exists to prevent.
        ///
        /// Compared lowercased, since cache directives are case insensitive.
        private func containsNoCache(headers: [String]) -> Bool {
            for directive in directives(headers) {
                // Prefix, not equality: `no-cache` may carry a field list, as in
                // `no-cache="Set-Cookie"`, and that form is still a no-cache.
                let directive = directive.lowercased()

                if directive == "no-store" || directive == "no-cache" || directive.hasPrefix("no-cache=") {
                    return true
                }
            }

            return false
        }

        /// `nil` when no `Content-Length` directive is present at all (chunked transfer, most
        /// HTTP/2 responses), distinct from a genuine `Content-Length: 0`.
        private func contentLength(headers: [String]) -> Int? {
            directives(headers)
                .compactMap(Int.init)
                .max()
        }

        /// The earliest `Expires` date across the given values, `nil` when any of them is not a
        /// date.
        ///
        /// The caller reads `nil` as already expired: an `Expires` that cannot be read (`0`, `-1`,
        /// an empty value) is how servers say so, and RFC 9111 §5.3 says to take it that way.
        /// Duplicates give the earliest, the one that makes the entry stale soonest.
        ///
        /// - Important: Must not run through ``directives(_:)``. An HTTP date contains a comma
        /// of its own, right after the day name, so splitting the value on commas tears
        /// `Sun, 06 Nov 1994 08:49:37 GMT` in half: stitching the pieces back together by
        /// remembering the last fragment that failed to parse and prepending it to the next one
        /// is not a fix, since `Expires` is a single date, not a list, and splitting is never
        /// appropriate here.
        private func expiresDate(headers: [String]) -> Date? {
            var earliest: Date?

            for header in headers {
                guard let date = Date(httpDate: header.trimming(where: \.isWhitespace)) else {
                    return nil
                }

                earliest = min(earliest ?? date, date)
            }

            return earliest
        }

        /// What a response says of its `max-age`.
        private enum MaxAge {
            case absent
            /// A `max-age` directive whose value is not a number of seconds.
            case invalid
            case seconds(Int)
        }

        /// The `max-age` across the given directives: the smallest when there are several, and
        /// invalid when any of them is.
        ///
        /// - Note: Matches the directive name exactly. It used `range(of:options:)`, which is a
        /// Foundation member this file has no import for, and which searches anywhere in the
        /// string, so `s-maxage` and any vendor directive ending in `max-age` were read as one.
        private func maxAgeSeconds(headers: [String]) -> MaxAge {
            var result = MaxAge.absent

            for directive in directives(headers) {
                let parts = directive.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)

                guard parts[0].trimming(where: \.isWhitespace).lowercased() == "max-age" else {
                    continue
                }

                guard parts.count == 2, let seconds = Self.deltaSeconds(String(parts[1])) else {
                    return .invalid
                }

                if case .seconds(let current) = result {
                    result = .seconds(min(current, seconds))
                } else {
                    result = .seconds(seconds)
                }
            }

            return result
        }

        /// The greatest `Age` across the given values, `0` for those that are not a number of
        /// seconds: an `Age` that cannot be read is no better a reason to hold an entry fresh than
        /// to drop it, and the freshness directives decide that.
        private func ageSeconds(headers: [String]) -> Int {
            headers
                .compactMap { Self.deltaSeconds($0) }
                .max() ?? 0
        }

        /// What RFC 9111 §1.2.2 calls `delta-seconds`: digits only, optionally in quotes, which a
        /// recipient ought to accept. A value beyond `largestDeltaSeconds` reads as that ceiling
        /// (the RFC says 2^31, this is one second less), which is already more than a cache keeps
        /// anything for.
        private static func deltaSeconds(_ value: String) -> Int? {
            var digits = value.trimming(where: \.isWhitespace)

            if digits.count >= 2, digits.hasPrefix("\""), digits.hasSuffix("\"") {
                digits = String(digits.dropFirst().dropLast())
            }

            guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                return nil
            }

            return min(Int(digits) ?? Self.largestDeltaSeconds, Self.largestDeltaSeconds)
        }

        /// 2^31 - 1, not the RFC's 2^31: a literal of 2^31 does not fit an `Int` where that is 32
        /// bits wide (watchOS on arm64_32), and the package would not build for a watch. One
        /// second short of the RFC's ceiling is still centuries beyond any entry's useful life.
        private static let largestDeltaSeconds = Int(Int32.max)

        /// Flattens header values into individual directives.
        ///
        /// - Note: Trimming goes through the package's own `trimming(where:)`, not
        /// `trimmingCharacters(in: .whitespaces)`: that needs `Foundation.CharacterSet`, which
        /// this file has no import for.
        private func directives(_ headers: [String]) -> some Sequence<String> {
            headers
                .lazy
                .flatMap { $0.split(separator: ";") }
                .flatMap { $0.split(separator: ",") }
                .map { $0.trimming(where: \.isWhitespace) }
        }
    }
}
