//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import SwiftAsyncStream

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Date
import struct Foundation.UUID
#endif

struct CachedResponse: Sendable, Codable, Hashable {

    // MARK: - Internal properties

    let response: Internals.ResponseHead

    let policy: DataCache.Policy.Set

    let date: Date

    /// What the request that produced `response` sent for each header the response says it
    /// varies on (`Vary`), by lowercased name, `""` for a header it did not send.
    ///
    /// The cache is keyed by URL alone, so this is what tells a later request whether the stored
    /// response is one it may be given (RFC 9111 §4.1). `nil` for an entry stored without it,
    /// which therefore matches no request when the response varies.
    let varyRequestHeaders: [String: String]?

    /// What a response stored for a request is, from the write that made it through every
    /// revalidation of it, which leaves it as it is. A `200` for the same key is another one.
    ///
    /// It is what tells an entry that was revalidated from one that was replaced, which the
    /// headers cannot: a `304` may carry a new `ETag` or `Last-Modified` (RFC 9111 §3.2), and a
    /// new response for the key has one of its own. `nil` for an entry stored without it, which
    /// is told apart by its validators instead.
    let entryID: UUID?

    /// ``response``'s headers as the public type, parsed the first time they are asked for.
    ///
    /// Reading an entry means asking about its headers many times (does it vary, is it fresh, is
    /// its body the length it says, may it be served stale), and each time they were parsed again,
    /// every name and value validated and trimmed. A copy of this value shares the one result, so
    /// an entry in the memory tier is parsed once however many requests it answers.
    var headers: HTTPHeaders {
        parsedHeaders.headers(of: response)
    }

    private let parsedHeaders = ParsedHeaders()

    /// How many times ``headers`` was parsed, for the tests: one however often it is read.
    var headersParseCount: Int {
        parsedHeaders.parseCount
    }

    private enum CodingKeys: String, CodingKey {
        case response, policy, date, varyRequestHeaders, entryID
    }

    // MARK: - Inits

    init(
        response: Internals.ResponseHead,
        policy: DataCache.Policy.Set,
        varyRequestHeaders: [String: String]? = nil,
        date: Date = Date(),
        entryID: UUID? = nil
    ) {
        self.response = response
        self.policy = policy
        self.date = date
        self.varyRequestHeaders = varyRequestHeaders
        self.entryID = entryID
    }

    // MARK: - Internal methods

    /// Whether `self` is `other` as a revalidation leaves an entry: the same response, with a
    /// fresh date and the headers the server sent along with its 304 (RFC 9111 §3.2).
    ///
    /// What identifies an entry is what a `304` does not change: the status, the credential
    /// digests it was stored for, and the headers that describe the body (see
    /// ``headersNotUpdatedByRevalidation``). Two entries of the same write are the same entry
    /// whatever the validators say, since a `304` may replace them; without a write to tell them
    /// apart (`entryID`), a different `ETag` or `Last-Modified` is another response.
    /// Revalidations that run side by side each stamp their own date on it, so the date cannot be
    /// part of that.
    func isSameEntry(as other: CachedResponse) -> Bool {
        guard
            policy == other.policy,
            varyRequestHeaders == other.varyRequestHeaders,
            response.url == other.response.url,
            response.status == other.response.status,
            response.version == other.response.version,
            response.isKeepAlive == other.response.isKeepAlive,
            Self.headers(of: response, named: Self.headersNotUpdatedByRevalidation)
                == Self.headers(of: other.response, named: Self.headersNotUpdatedByRevalidation)
        else {
            return false
        }

        if let entryID, let otherID = other.entryID {
            return entryID == otherID
        }

        return Self.headers(of: response, named: Self.validators)
            == Self.headers(of: other.response, named: Self.validators)
    }

    /// The headers a `304` does not update (RFC 9111 §3.2): the ones that describe the body that
    /// is stored, which the `304` does not carry, those that are about the connection that
    /// answered, not about the response, and the ones that belong to one exchange (cookies and
    /// authentication challenges). `Vary` is kept as well, since what was recorded for the
    /// request is recorded under the fields the stored response named.
    static let headersNotUpdatedByRevalidation: Set<String> = [
        "content-length", "content-encoding", "content-range", "content-type", "transfer-encoding",
        "vary",
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection",
        "te", "trailer", "upgrade",
        // About the exchange that carried the `304`, and about whoever sent it: a stored response is
        // often one for everybody, and these are not for them. The fields a `Connection` header
        // names are left out as well, where the `304` is read.
        "set-cookie", "set-cookie2", "www-authenticate", "authentication-info", "proxy-authentication-info",
    ]

    // MARK: - Private static methods

    private static let validators: Set<String> = ["etag", "last-modified"]

    /// The headers of `response` that are one of `names`, without regard to their order, which
    /// rewriting the others changes.
    private static func headers(of response: Internals.ResponseHead, named names: Set<String>) -> [String] {
        response.headers
            .filter { names.contains($0.name.lowercased()) }
            .map { $0.name.lowercased() + "\u{0}" + $0.value }
            .sorted()
    }
}

// MARK: - ParsedHeaders

extension CachedResponse {

    /// The parsed headers of one stored response, made once.
    ///
    /// Not part of what a `CachedResponse` is: every one equals every other, hashes to nothing and
    /// is not encoded, so what was stored and what was compared before is unchanged.
    fileprivate final class ParsedHeaders: @unchecked Sendable, Hashable {

        // MARK: - Private properties

        private let lock = Lock()
        private var parsed: HTTPHeaders?
        private var parses = 0

        var parseCount: Int {
            lock.withLock { parses }
        }

        // MARK: - Inits

        init() {}

        // MARK: - Internal static methods

        static func == (_ lhs: ParsedHeaders, _ rhs: ParsedHeaders) -> Bool {
            true
        }

        // MARK: - Internal methods

        func headers(of response: Internals.ResponseHead) -> HTTPHeaders {
            lock.withLock {
                if let parsed {
                    return parsed
                }

                let headers = HTTPHeaders(response.headers.map { ($0.name, $0.value) })
                parsed = headers
                parses += 1
                return headers
            }
        }

        func hash(into hasher: inout Hasher) {}
    }
}
