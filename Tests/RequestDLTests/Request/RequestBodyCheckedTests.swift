//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// `RequestBody.checked(chunkSize:buffers:)`, which is how a `Form` and the `-F` fields of a cURL
/// command become a body. The sizes that overflow an `Int` are made with a writer index moved past
/// what a buffer holds, so they are reached on a 64-bit platform.
struct RequestBodyCheckedTests {

    @Test
    func checked_whenThePartsAddUpToMoreThanAnIntCounts_throws() async {
        // Given: two parts that each fit, and together do not.
        let first = await Self.buffer(readableBytes: Int.max / 2 + 1)
        let second = await Self.buffer(readableBytes: Int.max / 2 + 1)

        // Then
        #expect(throws: RequestBodyTooLargeError.self) {
            _ = try RequestBody.checked(buffers: [first, second])
        }
    }

    @Test
    func checked_whenThePartsFit_isTheBodyOfThem() async throws {
        // Given
        let first = await Internals.DataBuffer(Data("abc".utf8))
        let second = await Internals.DataBuffer(Data("defg".utf8))

        // When
        let body = try RequestBody.checked(buffers: [first, second])

        // Then
        #expect(body.totalSize == 7)
    }

    @Test
    func checked_whenThePartsAddUpToExactlyTheLargestInt_isAccepted() async throws {
        // Given
        let first = await Self.buffer(readableBytes: Int.max - 1)
        let second = await Self.buffer(readableBytes: 1)

        // When
        let body = try RequestBody.checked(buffers: [first, second])

        // Then
        #expect(body.totalSize == Int.max)
    }

    /// A body that skipped the check is not counted as a smaller one, and does not trap.
    @Test
    func aBodyThatSkippedTheCheck_saturatesInsteadOfTrapping() async {
        // Given
        let first = await Self.buffer(readableBytes: Int.max)
        let second = await Self.buffer(readableBytes: 1)

        // Then
        #expect(RequestBody(buffers: [first, second]).totalSize == Int.max)
    }

    @Test
    func theError_namesAMultipartBody_andCarriesTheLimit() {
        let error = RequestBodyTooLargeError()

        #expect(error.maximumSize == Int.max)
        #expect(error.description.contains("multipart"))
        #expect(error.description.contains(String(Int.max)))
    }

    // MARK: - Helpers

    private static func buffer(readableBytes: Int) async -> Internals.AnyBuffer {
        var buffer = await Internals.DataBuffer()
        buffer.moveWriterIndex(to: readableBytes)
        return buffer
    }
}
