//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// A header of the request is not one that can be sent.
///
/// The same on every executor, and checked before the request is sent, and again for each redirect
/// that a ``RedirectStrategy`` asks to follow: a header name has to be a
/// token (RFC 9110 §5.6.2), and a value cannot hold a control character other than a horizontal
/// tab. A `URLSession` request that carried one would have gone out with a header the caller never
/// wrote, which is how a name of `X-A: injected` becomes a header of its own.
///
/// ```swift
/// do {
///     try await DataTask { ... }.result()
/// } catch let error as InvalidHeaderError where error.kind == .value {
///     // A value with a control character in it: a token read from a file with a stray newline.
/// }
/// ```
///
/// The error says what was wrong and never a value, since a value is as likely to be a credential as
/// anything else and an error's description tends to end up in logs. For a value it names the headers
/// that carried one, which are valid tokens; a name that was rejected is only counted.
public struct InvalidHeaderError: Error, Sendable, Hashable, CustomStringConvertible {

    /// What was wrong with the headers.
    public enum Kind: Sendable, Hashable {

        /// A name is not a token: it is empty, or holds a character that a name cannot.
        case name

        /// A value holds a control character other than a horizontal tab.
        case value
    }

    /// What was wrong with the headers. The names are checked first: a request that has both
    /// reports the names.
    public let kind: Kind

    /// How many headers had it.
    public let count: Int

    /// The names of the headers whose value was rejected. Empty for ``Kind/name``.
    public let headerNames: [String]

    public var description: String {
        switch kind {
        case .name:
            return "\(count) header field name(s) are not valid tokens."
        case .value:
            let names = headerNames.isEmpty ? "" : " (\(headerNames.joined(separator: ", ")))"
            return "\(count) header field value(s) contain a control character\(names)."
        }
    }

    init(_ error: Internals.InvalidHeaderError) {
        switch error.kind {
        case .name:
            kind = .name
        case .value:
            kind = .value
        }

        count = error.count
        headerNames = error.headerNames
    }
}
