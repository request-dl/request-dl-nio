//
// See LICENSE for this package's licensing information.
//

/// Something in a curl command line couldn't be parsed.
///
/// `CURLTask` only supports a documented subset of curl's flags (see ``CURLTask``), so anything
/// outside that subset surfaces here rather than being silently dropped.
public struct CURLParsingError: Error, Sendable, Hashable {

    /// What went wrong.
    public enum Context: Sendable, Hashable {

        /// A flag outside the documented subset (`-X`/`-H`/`-d`/`-F`/`-u`/`--url`/`-G`, plus
        /// their long forms), or one that ``CURLTask/Capabilities`` the task was given do not
        /// cover (`-F name=@path`, `-k`, `-x`, `--resolve`, `--cacert`, `--cert`, `--key`).
        ///
        /// It also covers what the subset cannot do with a flag it does support: a proxy with a
        /// scheme that is not supported (``token`` is `-x https://`), a URL whose scheme is not
        /// `http` or `https`, and a second URL in the same command (``token`` is `second URL`).
        case unsupportedFlag

        /// A flag that takes a value was the last token, or its value didn't parse (a `-F`
        /// field with no `=`, a `-u` credential with no `:`, ...).
        case malformedArgument

        /// No `--url`, bare trailing URL, or `-G` target was present.
        case missingURL

        /// A quoted argument was never closed.
        case unterminatedQuote

        /// A trailing `\` had nothing after it to escape.
        case danglingEscape
    }

    /// What went wrong.
    public let context: Context

    /// What the failure is tied to, when it is tied to anything: the flag that was wrong (`-H`,
    /// `--max-redirs`), and for a flag written with its value attached (`-uadmin:secret`,
    /// `--user=admin:secret`) only the flag part of it, followed by `with a value attached` (`-u
    /// with a value attached`): write the value as a separate argument.
    ///
    /// It is never the value that was typed after the flag, which can be a header, a credential or
    /// a URL with a password in it, because callers log errors. Other values: a refused proxy
    /// scheme (`-x https://`), a URL scheme (`ftp://`), `second URL` for a command with two URLs,
    /// and `URL scheme` for a URL that has none to name.
    ///
    /// Absent for ``Context/missingURL``, ``Context/unterminatedQuote`` (the text of the open
    /// quote is not kept) and ``Context/danglingEscape``.
    public let token: String?

    init(_ context: Context, token: String? = nil) {
        self.context = context
        self.token = token
    }
}

// MARK: - CustomStringConvertible

extension CURLParsingError: CustomStringConvertible {

    public var description: String {
        switch context {
        case .unsupportedFlag:
            // What is not a flag (a second URL, a URL scheme) is not called one.
            guard let token, !token.hasPrefix("-") else {
                return "Unsupported curl flag: \(token ?? "")"
            }

            return "Unsupported curl argument: \(token)"
        case .malformedArgument:
            return "Malformed curl argument: \(token ?? "")"
        case .missingURL:
            return "No URL found in the curl command"
        case .unterminatedQuote:
            return "Unterminated quote in the curl command"
        case .danglingEscape:
            return "Trailing backslash with nothing to escape"
        }
    }
}
