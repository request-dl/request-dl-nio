//
// See LICENSE for this package's licensing information.
//

#if canImport(UIKit) || canImport(AppKit)

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.URL
#endif

/// The request ``RDLImageLoader/load(url:)`` makes: a ``DataTask`` that takes only a successful
/// response, and no more bytes than it is allowed.
///
/// A ``DataTask`` collects the body whatever its size, so a server that never stops sending (or
/// one that announces a huge body) fills the memory of the process before the loader sees a byte.
/// This reads the body as it arrives and ends the transfer once it passes `maximumByteCount`.
struct RDLImageDownloadTask<Content: Property>: RequestTask {

    // MARK: - Private properties

    private let task: RawTask<Content>
    private let requested: URL
    private let maximumByteCount: Int

    // MARK: - Inits

    init(requested: URL, maximumByteCount: Int, @PropertyBuilder content: () -> Content) {
        // The same reading mode as `DataTask`: the body is joined into one `Data`, so cutting it
        // into chunks first would only cost a copy.
        self.task = RawTask(content: content(), defaultReadingMode: .passthrough)
        self.requested = requested
        self.maximumByteCount = maximumByteCount
    }

    // MARK: - Internal methods

    func _result(environment: RequestEnvironmentValues) async throws -> TaskResult<Data> {
        let response = try await task.collectBytes()._result(environment: environment)

        // A `404` or a `500` with a picture for a body (a CDN's "not found" image, an error page
        // that happens to be one) is not the image that was asked for. The body is not read.
        guard (200..<300).contains(response.head.status.code) else {
            response.payload.cancelTransfer()
            throw InvalidStatusCodeError(data: response.withPayload(Data()))
        }

        guard !RDLImageLoader.isDowngrade(from: requested, to: response.head.url) else {
            response.payload.cancelTransfer()
            throw RDLImageDecodingError()
        }

        // `totalSize` is what the server announced, not what it will send, so it only saves
        // reading a body that is known to be too large. The count below is what holds.
        guard response.payload.totalSize <= maximumByteCount else {
            response.payload.cancelTransfer()
            throw RDLImageDecodingError()
        }

        var data = Data()
        data.reserveCapacity(max(0, response.payload.totalSize))

        for try await slice in response.payload {
            guard slice.count <= maximumByteCount - data.count else {
                response.payload.cancelTransfer()
                throw RDLImageDecodingError()
            }

            data.append(slice)
        }

        // The stream ends without an error when this task was the one cancelled, which would hand
        // back a body that is cut short as if it were the whole of it.
        try Task.checkCancellation()

        return response.withPayload(data)
    }
}

#endif
