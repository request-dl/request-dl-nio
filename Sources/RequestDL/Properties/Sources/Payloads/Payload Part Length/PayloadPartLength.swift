//
// See LICENSE for this package's licensing information.
//

private struct PayloadChunkSizeKey: RequestEnvironmentKey {
    static var defaultValue: Int? { nil }
}

extension RequestEnvironmentValues {

    var payloadChunkSize: Int? {
        get { self[PayloadChunkSizeKey.self] }
        set { self[PayloadChunkSizeKey.self] = newValue }
    }
}

extension Property {

    /// Specifies the size of each body chunk in the payload during the upload process.
    ///
    /// A chunk is never larger than the body, nor than 256 KiB: a larger value is used as 256 KiB.
    /// The bound keeps the upload progress, and the read timeout it feeds, moving on a slow link.
    /// A value of zero or less leaves the size to the package, which is also what happens without
    /// this property: the body is cut into about 64 chunks, of at least 16 KiB and at most 256 KiB.
    ///
    /// Each chunk is one write and one ``UploadStep``. On the `.nio` and `.nioTransportServices`
    /// executors a write has a fixed cost, so small chunks slow a large upload down: a 256 MiB
    /// body sent in chunks of 16 KiB moves at about a third of the speed it does in chunks of
    /// 256 KiB.
    ///
    /// - Parameter chunkSize: The desired size of each upload chunk.
    /// - Returns: A new instance of Property with the chunk size set.
    public func payloadChunkSize(_ chunkSize: Int) -> some Property {
        environment(\.payloadChunkSize, chunkSize)
    }
}
