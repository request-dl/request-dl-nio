//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals

/// Only the tests that never call `decompression.build()` (returns AsyncHTTPClient's `HTTPClient
/// .Decompression`, only exists under `canImport(NIOCore)`) stay here. The rest live in
/// `InternalsDecompressionTests+NIO.swift`.
struct InternalsDecompressionTests {

    /// `isNativelyDecodedByURLSession`/`isNativelyDecodedByNIO: true` here stand in for what
    /// `InternalsDecompressionAlgorithmAdapter` (in `RequestDL`) actually answers for the real
    /// `GzipAlgorithm`: a structural type check, not a `contentEncodingValue` comparison. See
    /// `MockCustomAlgorithmNamedGzip` below for why that distinction is the whole point.
    ///
    /// Not `private`: shared with the `.build()`-dependent tests split out into
    /// `InternalsDecompressionTests+NIO.swift`.
    struct MockGzipAlgorithm: Internals.DecompressionAlgorithm {
        var contentEncodingValue: String { "gzip" }
        var isNativelyDecodedByURLSession: Bool { true }
        var isNativelyDecodedByNIO: Bool { true }
        func callAsFunction() throws -> any Internals.DecompressorStream {
            fatalError("not exercised")
        }
    }

    struct MockDeflateAlgorithm: Internals.DecompressionAlgorithm {
        var contentEncodingValue: String { "deflate" }
        var isNativelyDecodedByURLSession: Bool { true }
        var isNativelyDecodedByNIO: Bool { true }
        func callAsFunction() throws -> any Internals.DecompressorStream {
            fatalError("not exercised")
        }
    }

    struct MockCustomAlgorithm: Internals.DecompressionAlgorithm {
        var contentEncodingValue: String { "zstd" }
        func callAsFunction() throws -> any Internals.DecompressorStream {
            fatalError("not exercised")
        }
    }

    /// A genuinely custom algorithm that happens to share `contentEncodingValue` with the
    /// built-in `GzipAlgorithm`: `isNativelyDecodedByURLSession`/`isNativelyDecodedByNIO` both
    /// default to `false` (neither is overridden here), matching what a real third-party
    /// `Decompressor` gets.
    ///
    /// This is exactly the case the type-based checks exist for: without them, this would be
    /// indistinguishable from `MockGzipAlgorithm` above and would get silently bypassed instead
    /// of actually running (by CFNetwork under `.urlSession`, by `NIOHTTPResponseDecompressor`
    /// under `.nio`/`.nioTransportServices`).
    struct MockCustomAlgorithmNamedGzip: Internals.DecompressionAlgorithm {
        var contentEncodingValue: String { "gzip" }
        func callAsFunction() throws -> any Internals.DecompressorStream {
            fatalError("not exercised")
        }
    }

    @Test
    func decompression_whenCustomAlgorithmSharesGzipContentEncoding_stillRequiresManualURLSessionHandling() {
        // Given: a genuinely custom algorithm whose `contentEncodingValue` happens to be
        // "gzip", same as the built-in placeholder. `isNativelyDecodedByURLSession` is a
        // structural check against the built-in types, not a `contentEncodingValue` comparison,
        // so this must NOT be treated the same as `MockGzipAlgorithm`; otherwise `.urlSession`
        // would let CFNetwork decode the response transparently and this algorithm would never
        // actually run.
        let decompression = Internals.Decompression.enabled(
            algorithms: [MockCustomAlgorithmNamedGzip()],
            limit: .none
        )

        // Then
        #expect(decompression.requiresManualURLSessionHandling)
    }

    /// What `.urlSession` announces and dispatches once it takes over `Accept-Encoding`: only the
    /// algorithms CFNetwork does not decode, in configured order, never a native one.
    @Test
    func urlSessionManualAlgorithms_keepsOnlyTheNonNativeOnesInOrder() {
        let decompression = Internals.Decompression.enabled(
            algorithms: [
                MockGzipAlgorithm(),
                MockCustomAlgorithm(),
                MockDeflateAlgorithm(),
                MockCustomAlgorithmNamedGzip(),
            ],
            limit: .none
        )

        #expect(decompression.urlSessionManualAlgorithms.map(\.contentEncodingValue) == ["zstd", "gzip"])
        #expect(decompression.urlSessionManualAlgorithms.allSatisfy { !$0.isNativelyDecodedByURLSession })
    }

    /// Of what is announced, the names CFNetwork decodes anyway: only a custom algorithm that
    /// declares one of them, never the built-in native ones (not announced) and never another name.
    @Test
    func urlSessionAnnouncedNativeEncodings_isTheAnnouncedNamesTheSystemDecodes() {
        let decompression = Internals.Decompression.enabled(
            algorithms: [
                MockGzipAlgorithm(),
                MockCustomAlgorithm(),
                MockCustomAlgorithmNamedGzip(),
            ],
            limit: .none
        )

        #expect(decompression.urlSessionAnnouncedNativeEncodings == ["gzip"])
        #expect(Internals.Decompression.disabled.urlSessionAnnouncedNativeEncodings.isEmpty)

        let onlyCustom = Internals.Decompression.enabled(algorithms: [MockCustomAlgorithm()], limit: .none)
        #expect(onlyCustom.urlSessionAnnouncedNativeEncodings.isEmpty)
    }

    struct MockBrotliURLSessionOnlyAlgorithm: Internals.DecompressionAlgorithm {
        var contentEncodingValue: String { "br" }
        var requiresURLSession: Bool { true }
        var isNativelyDecodedByURLSession: Bool { true }
        func callAsFunction() throws -> any Internals.DecompressorStream {
            fatalError("not exercised")
        }
    }

    /// The NIO clients cannot decode what needs `.urlSession`, so they must not ask for it.
    /// `acceptEncoding` still lists everything: background downloads run on URLSession and use it.
    @Test
    func nioAcceptEncoding_leavesOutWhatNeedsURLSession() {
        let decompression = Internals.Decompression.enabled(
            algorithms: [MockGzipAlgorithm(), MockBrotliURLSessionOnlyAlgorithm(), MockCustomAlgorithm()],
            limit: .none
        )

        #expect(decompression.nioAcceptEncoding == "gzip, zstd")
        #expect(decompression.acceptEncoding == "gzip, br, zstd")
    }

    @Test
    func nioAcceptEncoding_whenNothingIsLeftOrDisabled_isNil() {
        let onlyBrotli = Internals.Decompression.enabled(
            algorithms: [MockBrotliURLSessionOnlyAlgorithm()],
            limit: .none
        )

        #expect(onlyBrotli.nioAcceptEncoding == nil)
        #expect(Internals.Decompression.disabled.nioAcceptEncoding == nil)
    }

    @Test
    func urlSessionManualAlgorithms_whenDisabled_isEmpty() {
        #expect(Internals.Decompression.disabled.urlSessionManualAlgorithms.isEmpty)
    }

    @Test
    func decompression_whenEquals() {
        // Given
        let lhs = Internals.Decompression.disabled
        let rhs = Internals.Decompression.disabled

        // Then
        #expect(lhs == rhs)
    }

    @Test
    func decompression_whenEnabledWithSameContentEncodingValues_equals() {
        // Given: equality compares the set of `Content-Encoding` values and the limit, not
        // algorithm identity, so two configurations that behave identically are equal.
        let lhs = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .none)
        let rhs = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .none)

        // Then
        #expect(lhs == rhs)
    }

    /// `Internals.ClientManager` reuses a pooled client whenever the session configurations are
    /// `==`, and `build()` turns NIO's own decompressor on or off by `isNativelyDecodedByNIO`,
    /// not by `contentEncodingValue`. A custom algorithm that merely *shares* the built-in gzip's
    /// `Content-Encoding` value must therefore not compare equal to it: otherwise one of them runs
    /// on the other's pooled client, and a gzip response gets decoded twice (or not at all) while
    /// manual dispatch, decided per request, assumes the opposite.
    @Test
    func decompression_whenCustomAlgorithmSharesContentEncodingWithNativeOne_notEquals() {
        // Given
        let native = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .none)
        let custom = Internals.Decompression.enabled(
            algorithms: [MockCustomAlgorithmNamedGzip()],
            limit: .none
        )

        // Then
        #expect(native != custom)
        #expect(custom != native)
    }

    @Test
    func decompression_whenEnabledWithSameAlgorithmsInDifferentOrder_equals() {
        // Given
        let lhs = Internals.Decompression.enabled(
            algorithms: [MockGzipAlgorithm(), MockDeflateAlgorithm()],
            limit: .none
        )
        let rhs = Internals.Decompression.enabled(
            algorithms: [MockDeflateAlgorithm(), MockGzipAlgorithm()],
            limit: .none
        )

        // Then
        #expect(lhs == rhs)
    }

    @Test
    func decompression_whenEnabledWithDifferentLimit_notEquals() {
        // Given
        let lhs = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .none)
        let rhs = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .ratio(10))

        // Then
        #expect(lhs != rhs)
    }

    @Test
    func decompression_whenNotEquals() {
        // Given
        let lhs = Internals.Decompression.disabled
        let rhs = Internals.Decompression.enabled(algorithms: [MockGzipAlgorithm()], limit: .none)

        // Then
        #expect(lhs != rhs)
    }
}
