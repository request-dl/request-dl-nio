//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// The `BaseURL` is the entry point as it specifies the scheme and host to be queried during the request.
///
/// ## Overview
///
/// To start using it, it is important to pay attention to some rules:
///
/// - Scheme must be of type ``RequestDL/URLScheme``.
/// - Host is a string without scheme.
///
/// ```swift
/// // Always HTTPS
/// BaseURL("apple.com")
///
/// // Specifying the scheme
/// BaseURL(.http, host: "apple.com")
/// ```
///
/// > Note: Successively specifying the `BaseURL` within a declarative block will override the previously specified value.
///
/// > Important: The host must not carry a user name or a password (`user:password@host`): they
/// would not be sent, and a URL ends up in logs. It throws ``BaseURLError`` with the context
/// ``BaseURLError/Context-swift.enum/userInfoNotAllowed``. Use ``Authorization``.
///
/// > Warning: It is extremely important to specify the BaseURL in each request. Otherwise, RequestDL may throw an error.
///
/// ### Learn the fundamentals
///
/// @Links(visualStyle: list) {
///     - <doc:Creating-requests-from-scratch>
///     - <doc:Cache-support>
/// }
public struct BaseURL: Property {

    private struct Node: PropertyNode {

        let scheme: URLScheme
        let host: String

        func make(_ make: inout Make) async throws {
            if URLUserInfo.isPresent(in: host) || URLUserInfo.isPresent(inHost: host) {
                throw BaseURLError(
                    context: .userInfoNotAllowed,
                    baseURL: URLUserInfo.redacting(host: host)
                )
            }

            if host.contains("://") {
                throw BaseURLError(
                    context: .invalidHost,
                    baseURL: URLUserInfo.redacting(host: host)
                )
            }

            // A host containing a path (e.g. copy-pasting a full URL's path into `BaseURL` instead
            // of using `Path`) is rejected, rather than silently truncated to its leading component
            // (`"apple.com/api/v1"` → `"apple.com"`), which would send a different request than the
            // one written. An empty host is rejected the same way.
            //
            // The same goes for the characters that end the authority part of a URL, or that a
            // URL parser treats as one: `?` and `#` (`"attacker.com#.good.com"` would validate
            // as a `.good.com` host in the caller, then send the request to `attacker.com`, with
            // whatever `Path`/`Query` follows silently dropped or shifted into the fragment or
            // query), a backslash (read as `/` by some parsers), and whitespace or control
            // characters. `FlexibleURL` and `URLOverride` share this check, see `URLHost`.
            guard URLHost.isWellFormed(host) else {
                throw BaseURLError(
                    context: .unexpectedHost,
                    baseURL: URLUserInfo.redacting(host: host)
                )
            }

            // A port that does not fit in 16 bits ends the process on `.nio` and
            // `.nioTransportServices` (see `Internals.URLPortValidation`), and is not one a
            // request can be sent to on any other.
            guard Internals.URLPortValidation.isValid(hostAndPort: host) else {
                throw BaseURLError(
                    context: .unexpectedHost,
                    baseURL: URLUserInfo.redacting(host: host)
                )
            }

            make.requestConfiguration.baseURL = "\(scheme.rawValue)://\(host)"
        }
    }

    // MARK: - Public properties

    /// Returns an exception since `Never` is a type that can never be constructed.
    public var body: Never {
        bodyException()
    }

    // MARK: - Internal properties

    let scheme: URLScheme
    let host: String

    // MARK: - Init

    ///
    /// Creates a BaseURL by combining the url scheme and the string host.
    ///
    /// ```swift
    /// import RequestDL
    ///
    /// struct AppleDeveloperBaseURL: Property {
    ///
    ///     var body: some Property {
    ///         BaseURL(.https, host: "developer.apple.com")
    ///     }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///    - scheme: The url scheme chosen.
    ///    - host: The string host only, with a port if it has one (`"127.0.0.1:8080"`). A port
    ///    that is not a number from 0 to 65535 is refused with a ``BaseURLError``
    ///    (``BaseURLError/Context/unexpectedHost``): the request would never be sent, and on
    ///    `.nio` and `.nioTransportServices` it would end the process.
    ///
    public init(_ scheme: URLScheme, host: String) {
        self.scheme = scheme
        self.host = host
    }

    ///
    /// Defines the base URL from the host with the default HTTPS scheme.
    ///
    /// ```swift
    /// import RequestDL
    ///
    /// struct AppleDeveloperBaseURL: Property {
    ///
    ///     var body: some Property {
    ///         BaseURL("developer.apple.com")
    ///     }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///    - host: The string host only.
    ///
    public init(_ host: String) {
        self.init(.https, host: host)
    }

    // MARK: - Public static methods

    /// This method is used internally and should not be called directly.
    public static func _makeProperty(
        property: _GraphValue<BaseURL>,
        inputs: _PropertyInputs
    ) async throws -> _PropertyOutputs {
        property.assertPathway()
        return .leaf(
            Node(
                scheme: property.scheme,
                host: property.host
            )
        )
    }
}
