//
// See LICENSE for this package's licensing information.
//

#if canImport(UIKit) || canImport(AppKit)

/// An error thrown when a response's data could not be decoded into a ``PlatformImage``, or was
/// refused before it was: it is not a bitmap image (a PDF or an SVG is not), it is larger than
/// ``RDLImageLoader`` takes in (in bytes or in pixels), or it was loaded over `http` after an
/// `https` URL redirected to it.
public struct RDLImageDecodingError: TaskError {

    /// Creates the error.
    public init() {}
}

#endif
