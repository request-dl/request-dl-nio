//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

#if canImport(FoundationEssentials)
import struct FoundationEssentials.Date
#else
import struct Foundation.Date
#endif

/// A response that means "not now", rather than "never": the same as a lost connection to whatever
/// is retrying.
struct ResumableUploadTransientResponse: Error {

    // MARK: - Internal properties

    let status: UInt

    /// How long the server asked to be left alone, in nanoseconds, when the response said so.
    let retryAfter: UInt64?

    // MARK: - Inits

    init(status: UInt, retryAfter: UInt64? = nil) {
        self.status = status
        self.retryAfter = retryAfter
    }

    init(status: UInt, headers: HTTPHeaders, now: Date = Date()) {
        self.init(status: status, retryAfter: Self.retryAfter(in: headers, now: now))
    }

    // MARK: - Internal static methods

    /// Whether a server that answers with `status` is saying "not now": a `408`, `425`, `429` or
    /// a `5xx`. Any other `4xx` is a "no".
    static func isTransient(status: UInt) -> Bool {
        switch status {
        case 408, 425, 429, 500..<600:
            return true
        default:
            return false
        }
    }

    /// The nanoseconds that `Retry-After` asks for (RFC 9110, section 10.2.3), as a number of
    /// seconds or as an HTTP date; `nil` when it is absent or is anything else. A date that has
    /// passed is no wait at all. Values are clamped to a day, so that the conversion cannot
    /// overflow: whoever uses this caps it much lower.
    static func retryAfter(in headers: HTTPHeaders, now: Date = Date()) -> UInt64? {
        guard
            let value = headers.first(name: "Retry-After")?.trimming(where: { $0 == " " || $0 == "\t" }),
            !value.isEmpty
        else {
            return nil
        }

        let day = 86_400.0
        let seconds: Double

        if value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) {
            seconds = min(Double(value) ?? day, day)
        } else if let date = Date(httpDate: value, relativeTo: now) {
            seconds = min(max(date.timeIntervalSince(now), 0), day)
        } else {
            return nil
        }

        return UInt64(seconds * 1_000_000_000)
    }
}
