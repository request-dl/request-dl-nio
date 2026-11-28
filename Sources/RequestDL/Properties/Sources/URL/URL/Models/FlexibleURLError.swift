//
// See LICENSE for this package's licensing information.
//

/// An error type thrown by the `FlexibleURL` property when URL processing fails.
///
/// This error provides context about the specific reason the url string could not be processed.
public struct FlexibleURLError: Error {

    ///
    /// Defines the specific context or reason why the `FlexibleURL` processing failed.
    ///
    /// - `invalidURL`: Indicates that the provided url string could not be parsed as a valid URL structure.
    /// - `invalidHost`: Indicates that a required host component was missing or invalid when constructing a base URL.
    /// - `userInfoNotAllowed`: Indicates that the authority of a complete URL carries a user name or a password
    ///   (`https://user:password@host`).
    ///
    public enum Context: Sendable {
        /// The provided string could not be interpreted as a valid URL, or its port is not a
        /// number from 0 to 65535. A URL that does not come from a property but reaches the request
        /// anyway (a ``CURLTask`` command, the `Location` an upload is answered with) is refused
        /// for its port with this error too, when the request is built, and ``url`` then leaves out
        /// its user, password, query and fragment.
        case invalidURL
        /// A host component was expected but was missing or invalid.
        case invalidHost
        /// The authority of a complete URL carries a user name or a password
        /// (`https://user:password@host`). They would not be sent, and a URL ends up in logs, so
        /// credentials go in ``Authorization``.
        case userInfoNotAllowed
    }

    /// The contextual reason for the error.
    public let context: Context

    /// The url string that caused the error, with the user name and the password of its authority,
    /// if it had any, replaced by `REDACTED`: an error ends up in logs.
    public let url: String

    ///
    /// Creates a new `FlexibleURLError`.
    ///
    /// - Parameters:
    ///   - context: The reason for the error (e.g., invalid URL or host).
    ///   - url: The url string that led to the error.
    ///
    public init(
        context: Context,
        url: String
    ) {
        self.context = context
        self.url = url
    }
}
