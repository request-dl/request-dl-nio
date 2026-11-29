//
// See LICENSE for this package's licensing information.
//

/// Why an upload that was made resumable (see ``RequestTask/resumingUploads(_:maximumAttemptsWithoutProgress:delay:onCancellation:forwardsCredentialsToOtherOrigins:)``)
/// couldn't be carried through.
///
/// A failure of the connection that ends the last attempt is thrown as it is: these are the ones
/// that are about the upload itself.
public struct UploadResumptionError: Error, Sendable, Hashable, CustomStringConvertible {

    /// What went wrong with the upload.
    public enum Reason: Sendable, Hashable {

        /// The server answered the request that creates the upload without saying where it is, so
        /// it doesn't speak the protocol the upload was asked to use.
        case notSupported

        /// The server no longer has the upload (it expired, or was removed), so there is nothing
        /// to continue. The status is the one it answered with.
        case uploadLost(status: UInt)

        /// The server refused to say how much of the upload it holds. The status is the one it
        /// answered with.
        case offsetRejected(status: UInt)

        /// The server says it holds more of the upload than the body has.
        case offsetBeyondLength(offset: Int64, length: Int64)

        /// The server says the upload is `declared` bytes long, and the body is `length`: it holds
        /// another upload than the one that was created, or it is not honoring what it was told.
        /// Carried on, it could report an upload complete that has most of its bytes missing.
        case lengthMismatch(declared: Int64, length: Int64)

        /// The server holds the whole body, but the response to the request that completed it never
        /// arrived (the connection was lost, or the answer was too long to keep), and the protocol has
        /// no way to get it again. The IETF draft's response is the
        /// application's, so nothing else the server says takes its place; tus's carries nothing
        /// but the offset, so there it doesn't come to this.
        case completedWithoutResponse

        /// The server keeps disagreeing about where to continue from.
        case conflictingOffsets

        /// The server kept answering "not now" (a `5xx`, `408`, `425` or `429`), to the request that
        /// sends the body or to the one that asks how much of the upload it holds, until the
        /// attempts ran out. The status is the last one it answered with.
        case serverUnavailable(status: UInt)

        /// The body is sent with a `Content-Encoding` (it was compressed, or the request says so),
        /// and the protocol has nowhere to say that to the server. Sent anyway, the server would
        /// hold the encoded bytes with nothing to say they are encoded, so the upload is refused
        /// before anything is sent. tus is the one that does this.
        case contentEncodingNotSupported
    }

    /// What went wrong.
    public let reason: Reason

    public var description: String {
        "The upload couldn't be continued: \(reason)"
    }

    init(_ reason: Reason) {
        self.reason = reason
    }
}
