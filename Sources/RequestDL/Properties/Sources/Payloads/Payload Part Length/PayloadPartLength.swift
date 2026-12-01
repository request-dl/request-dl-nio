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
    /// A value of zero or less leaves the size to the package.
    ///
    /// - Parameter chunkSize: The desired size of each upload chunk.
    /// - Returns: A new instance of Property with the chunk size set.
    public func payloadChunkSize(_ chunkSize: Int) -> some Property {
        environment(\.payloadChunkSize, chunkSize)
    }
}
