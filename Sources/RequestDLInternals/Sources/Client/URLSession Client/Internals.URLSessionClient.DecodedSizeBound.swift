//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension Internals.URLSessionClient {

    /// What holds a response the system decoded to the `.size` limit of the session, on the one
    /// executor that cannot enforce it where the decoding happens.
    ///
    /// `URLSession` decodes gzip, deflate and brotli before `AsyncBytes` hands anything over, so
    /// the pump (`pumpResponseBody(_:readingMode:into:flowControl:deliveredBytes:decodedSizeLimit:)`)
    /// counts the decoded bytes as it hands them on, cancels the task at the limit and fails with
    /// `Internals.DecompressionError(.limit)`. At most `limit` bytes are delivered. That bounds
    /// what the caller receives, not the memory the system spends decoding, which is spent by the
    /// time the first byte is pulled (a 1 MB gzip body that decodes to 1 GiB had been decoded
    /// almost whole by then). And it cannot stand for a ratio, since the size on the wire is not
    /// reported.
    ///
    /// This is only for a body the system decoded: a plain body is not what `.size` is about. See
    /// `limit(size:head:isDecodedHere:)`.
    enum DecodedSizeBound {

        /// The first `Content-Encoding` the response names that the system decodes, or `nil`.
        ///
        /// The system decodes only the first one, and leaves no mark of it but the header (see
        /// `Internals.ManualDecompressionDispatch`).
        static func nativeEncoding(of head: Internals.ResponseHead) -> String? {
            let first = head.headerValues(named: "Content-Encoding")
                .lazy
                .flatMap { $0.split(separator: ",") }
                .map { $0.trimming(where: \.isWhitespace).lowercased() }
                .first { !$0.isEmpty }

            guard let first, Internals.Decompression.urlSessionNativeEncodings.union(["x-gzip"]).contains(first) else {
                return nil
            }

            return first
        }

        /// The bound a response is subject to, or `nil` when it is not one.
        ///
        /// It is subject to it when the session sets a `.size` limit and the system decoded the
        /// body, which is when the first encoding it names is a native one and this package does
        /// not decode what is left of it itself (`isDecodedHere`).
        static func limit(size: Int?, head: Internals.ResponseHead, isDecodedHere: Bool) -> Int64? {
            guard let size, !isDecodedHere, nativeEncoding(of: head) != nil else {
                return nil
            }

            return Int64(size)
        }
    }
}

extension Internals.DecompressionError {

    /// `error` as this type when the system gave up decoding a body it was meant to decode:
    /// `NSURLErrorCannotDecodeRawData` (-1015) and `NSURLErrorCannotDecodeContentData` (-1016).
    /// `error` itself otherwise.
    ///
    /// The system raises them before it hands over a head when the first bytes are not what the
    /// `Content-Encoding` says (`head` is `nil` then, and there is nothing else they can be
    /// about), and after it when a later part is not. A response with a head that names no
    /// encoding the system decodes is not about decoding, and is left alone.
    ///
    /// The system does not say why, so it is `.malformed`: it does not tell a body cut short
    /// from one that is damaged (see `Session.decompressionAlgorithms(_:limit:)` for what it
    /// does not check).
    static func translating(_ error: any Error, of head: Internals.ResponseHead?) -> any Error {
        guard
            let error = error as? URLError,
            error.code == .cannotDecodeContentData || error.code == .cannotDecodeRawData
        else {
            return error
        }

        if let head, Internals.URLSessionClient.DecodedSizeBound.nativeEncoding(of: head) == nil {
            return error
        }

        return Internals.DecompressionError(.malformed)
    }
}

#endif
