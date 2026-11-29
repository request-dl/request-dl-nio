//
// See LICENSE for this package's licensing information.
//

/// An error thrown when the body of a request is more than this platform can count.
///
/// A multipart body (a `Form`, or the `-F` fields of a cURL command) is made of parts, and each
/// file in it is checked alone (see ``FilePayloadError``), but what goes on the wire is all of
/// them, with their boundaries and headers. On a 32-bit platform,
/// such as watchOS' `arm64_32`, two files of 1.5 GiB are each within what an `Int` holds and add up
/// to more than it does. Counted anyway, the body would have crashed the application.
public struct RequestBodyTooLargeError: Error, Sendable, Hashable, CustomStringConvertible {

    /// The most bytes a body can have on this platform: `Int.max`.
    public var maximumSize: Int {
        .max
    }

    // MARK: - Inits

    init() {}

    // MARK: - CustomStringConvertible

    public var description: String {
        """
        RequestDL couldn't build this request body: the parts of the multipart body add up to more than this \
        platform can count (\(Int.max) bytes). Send them in separate requests, or from a platform \
        that can address them.
        """
    }
}
