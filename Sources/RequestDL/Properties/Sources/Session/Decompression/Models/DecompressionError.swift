//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// A response body that could not be decoded, or that expanded past the limit of the session.
///
/// The same on every executor: AsyncHTTPClient and `URLSession` each have their own errors for
/// these conditions, and neither is what a caller should have to catch to handle them.
///
/// ```swift
/// do {
///     try await DataTask { ... }
///         .session(Session().decompressionAlgorithms([.gzip], limit: .ratio(100)))
///         .result()
/// } catch let error as DecompressionError where error.reason == .limit {
///     // The server sent a body that expands past the limit.
/// }
/// ```
///
/// What reaches this error depends on the executor, because the decoding is the executor's:
///
/// - `.nio` and `.nioTransportServices` report all four reasons, for the algorithms they decode
///   themselves (`gzip` and `deflate`).
/// - `.urlSession` reports ``Reason/limit`` for a ``Session/DecompressionLimit/size(_:)``, and
///   ``Reason/malformed`` when the system fails to decode a body. The system accepts some damaged
///   gzip bodies without complaint (see ``Session/decompressionAlgorithms(_:limit:)``), so the
///   other reasons are not reported there.
///
/// What a ``Decompressor`` of your own throws is not turned into this error.
///
/// > Note: Until this error existed, `.nio` let the errors of `NIOHTTPDecompression` through. A
/// caller that matched `NIOHTTPDecompression.DecompressionError` or
/// `NIOHTTPDecompression.ExtraDecompressionError` should catch this instead.
public struct DecompressionError: Error, Sendable, Hashable, CustomStringConvertible {

    /// Why the body could not be decoded.
    public enum Reason: Sendable, Hashable {

        /// The body expanded past the limit given to ``Session/decompressionAlgorithms(_:limit:)``.
        ///
        /// On `.urlSession` this is raised for a ``Session/DecompressionLimit/size(_:)`` only, and
        /// it bounds what is delivered, not the memory the system spends decoding.
        case limit

        /// The compressed data is damaged: it cannot be decoded.
        case malformed

        /// The body ended before the compressed data did.
        case truncated

        /// The compressed data ended, and more bytes followed it.
        case trailingData
    }

    /// Why the body could not be decoded.
    public let reason: Reason

    public var description: String {
        switch reason {
        case .limit:
            return "A response body expanded past the limit set with .decompressionAlgorithms(_:limit:)."

        case .malformed:
            return "A response body could not be decompressed: its compressed data is damaged."

        case .truncated:
            return "A response body could not be decompressed: it ended before its compressed data did."

        case .trailingData:
            return "A response body could not be decompressed: bytes follow the end of its compressed data."
        }
    }

    init(_ reason: Reason) {
        self.reason = reason
    }

    init(_ error: Internals.DecompressionError) {
        switch error.reason {
        case .limit:
            self.init(.limit)

        case .malformed:
            self.init(.malformed)

        case .truncated:
            self.init(.truncated)

        case .trailingData:
            self.init(.trailingData)
        }
    }
}
