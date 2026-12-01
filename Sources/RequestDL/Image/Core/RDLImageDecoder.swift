//
// See LICENSE for this package's licensing information.
//

#if canImport(UIKit) || canImport(AppKit)

import ImageIO

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// What ``RDLImageLoader`` refuses to take in, whoever the server is.
///
/// The defaults are fixed and not part of the public API. They are not meant to be reached by a
/// real image: they exist so that a response that is hostile, or only broken, cannot take the
/// process down or hold a connection for as long as it likes.
struct RDLImageLimits: Sendable, Equatable {

    /// The most pixels (width times height) an image may have. 2^26, so 8192 by 8192.
    ///
    /// A decoded image costs four bytes a pixel, so this is at most 256 MiB, and the decode
    /// happens when the image is first drawn, not when it is loaded. It leaves room for a 48 or 50
    /// megapixel phone photo and a 61 megapixel full-frame one. A PNG of 16000 by 16000 pixels is
    /// under 1 MB on the wire and takes 1 GB when drawn, which is what this is for.
    var maximumPixelCount: Int

    /// The most bytes a response body may have. 64 MiB.
    ///
    /// The body is held in memory in one piece before it is decoded, and a server may keep sending
    /// for as long as it likes, so this is what stops a body with no end. A photo of the size the
    /// pixel budget allows is far under it as a JPEG, and still under it as a PNG.
    var maximumByteCount: Int

    /// The time the whole load may take, from the request to the last byte, in seconds. The
    /// timeout for a transfer that never goes quiet, which the idle timeout of 60 seconds does not
    /// catch: a server that sends one byte a second is never idle.
    var resourceTimeout: Int64

    static let `default` = RDLImageLimits(
        maximumPixelCount: 1 << 26,
        maximumByteCount: 64 << 20,
        resourceTimeout: 120
    )
}

/// Turns the bytes of a response into a ``PlatformImage``, or says why it will not.
enum RDLImageDecoder {

    /// Checks `data` with ImageIO, which reads the header and not the pixels, and only then hands
    /// it to `PlatformImage(data:)`.
    ///
    /// `PlatformImage(data:)` only reads the header as well, and the bitmap is decoded at the
    /// first draw, on the thread that draws, at the size the header declares. So the size is read
    /// first, here, off the main thread, and an image over `limits` is refused before anything is
    /// allocated for it.
    ///
    /// - Throws: ``RDLImageDecodingError`` when the bytes are not a bitmap image (a PDF, an SVG and
    ///   a text file are not), when the header is cut short or has no size, or when the image has
    ///   more pixels than the budget.
    static func decode(_ data: Data, limits: RDLImageLimits) throws -> PlatformImage {
        guard
            let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ),
            CGImageSourceGetCount(source) > 0,
            isBitmapImage(source),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            width > 0,
            height > 0
        else {
            throw RDLImageDecodingError()
        }

        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)

        guard !overflow, pixels <= limits.maximumPixelCount else {
            throw RDLImageDecodingError()
        }

        guard let image = PlatformImage(data: data) else {
            throw RDLImageDecodingError()
        }

        #if canImport(AppKit) && !canImport(UIKit)
        // `NSImage(data:)` gives an image with no representation for bytes it could not read,
        // where `UIImage(data:)` gives `nil`.
        guard image.isValid, !image.representations.isEmpty else {
            throw RDLImageDecodingError()
        }
        #endif

        return image
    }

    /// Whether the source is a raster format. ImageIO also reads PDF, which `NSImage` renders as
    /// a vector image whose size in pixels says nothing about what it costs to draw.
    private static func isBitmapImage(_ source: CGImageSource) -> Bool {
        guard
            let identifier = CGImageSourceGetType(source) as String?,
            let type = UTType(identifier)
        else {
            return false
        }

        return type.conforms(to: .image) && !type.conforms(to: .svg) && !type.conforms(to: .pdf)
    }
}

#endif
