//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

extension Session {

    /// How far a response body may expand, from its compressed form to the bytes the caller reads.
    ///
    /// A body that passes it fails with ``DecompressionError`` (``DecompressionError/Reason/limit``).
    ///
    /// `.nio` and `.nioTransportServices` apply either kind to their native gzip/deflate decoding,
    /// as it happens, so the memory is bounded too. `.urlSession` applies only
    /// ``size(_:)``, and only to what it delivers: the system decodes before this package reads
    /// anything, so the memory it spent is spent, and a ``ratio(_:)`` cannot be told, since the
    /// size on the wire is not reported. See ``Session/decompressionAlgorithms(_:limit:)``.
    ///
    public enum DecompressionLimit: Sendable, Hashable {

        /// No limit. This is the default.
        case none

        /// Refuses a response that expands past this many times its compressed size.
        ///
        /// Not enforced on `.urlSession`.
        case ratio(Int)

        /// Refuses a response that expands past this many bytes.
        ///
        /// On `.urlSession` it stops the delivery of a body the system decoded at this size; it
        /// does not bound the memory the system used to decode it.
        case size(Int)

        // MARK: - Internal methods

        func build() -> Internals.Decompression.Limit {
            switch self {
            case .none:
                return .none
            case .ratio(let value):
                return .ratio(value)
            case .size(let value):
                return .size(value)
            }
        }
    }
}
