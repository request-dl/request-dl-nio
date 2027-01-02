//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)
import NIOHTTPCompression
#endif

extension Internals {

    /// A response body that could not be decoded, or that expanded past the limit of the session,
    /// the same whichever executor read it.
    ///
    /// `.nio` and `.nioTransportServices` raise the fork's own errors for these conditions and
    /// `.urlSession` raises `NSURLError`s, or this itself (see
    /// `Internals.URLSessionClient.pumpResponseBody`). The first are turned into this at the places
    /// `Internals.RedirectError.translating(_:)` is applied, and `AsyncResponse` and `AsyncBytes`
    /// turn this into the public `DecompressionError`.
    package struct DecompressionError: Swift.Error, Sendable, Hashable, CustomStringConvertible {

        // MARK: - Inner types

        package enum Reason: Sendable, Hashable {

            /// The body expanded past the limit of the session.
            case limit

            /// The compressed data is damaged.
            case malformed

            /// The body ended before the compressed data did.
            case truncated

            /// The compressed data ended, and more bytes followed it.
            case trailingData
        }

        // MARK: - Internal properties

        package let reason: Reason

        package var description: String {
            switch reason {
            case .limit:
                return "A response body expanded past the limit set for decompression."

            case .malformed:
                return "A response body could not be decompressed: its compressed data is damaged."

            case .truncated:
                return "A response body could not be decompressed: it ended before its compressed data did."

            case .trailingData:
                return "A response body could not be decompressed: bytes follow the end of its compressed data."
            }
        }

        // MARK: - Inits

        package init(_ reason: Reason) {
            self.reason = reason
        }
    }
}

#if canImport(NIOCore)

extension Internals.DecompressionError {

    /// `error` as this type when it is the fork's own for one of these conditions, and `error`
    /// itself otherwise.
    ///
    /// A decoder that could not be set up (`initializationError`) is not about the body, and is
    /// left as it is.
    package static func translating(_ error: any Error) -> any Error {
        if let error = error as? NIOHTTPDecompression.DecompressionError {
            switch error {
            case .limit:
                return Internals.DecompressionError(.limit)

            case .inflationError:
                return Internals.DecompressionError(.malformed)

            case .initializationError:
                return error
            }
        }

        if let error = error as? NIOHTTPDecompression.ExtraDecompressionError {
            switch error {
            case .truncatedData:
                return Internals.DecompressionError(.truncated)

            case .invalidTrailingData:
                return Internals.DecompressionError(.trailingData)

            default:
                return error
            }
        }

        return error
    }
}

#endif
