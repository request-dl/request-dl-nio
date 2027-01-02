//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import NIOHTTPCompression
import Testing

@testable import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// What each executor's own errors for a body that cannot be decoded become.
struct InternalsDecompressionErrorTests {

    private func reason(of error: any Error) -> Internals.DecompressionError.Reason? {
        (Internals.DecompressionError.translating(error) as? Internals.DecompressionError)?.reason
    }

    // MARK: - Descriptions

    @Test(arguments: [
        (Internals.DecompressionError.Reason.limit, "expanded past the limit"),
        (.malformed, "compressed data is damaged"),
        (.truncated, "ended before its compressed data did"),
        (.trailingData, "bytes follow the end"),
    ])
    func theDescription_saysWhatHappened(
        _ reason: Internals.DecompressionError.Reason,
        _ expected: String
    ) {
        #expect(Internals.DecompressionError(reason).description.contains(expected))
    }

    // MARK: - The fork's errors

    @Test
    func theLimit_isTheLimitReason() {
        #expect(reason(of: NIOHTTPDecompression.DecompressionError.limit) == .limit)
    }

    @Test
    func anInflationError_isMalformed() {
        #expect(reason(of: NIOHTTPDecompression.DecompressionError.inflationError(-3)) == .malformed)
    }

    @Test
    func truncatedData_isTruncated() {
        #expect(reason(of: NIOHTTPDecompression.ExtraDecompressionError.truncatedData) == .truncated)
    }

    @Test
    func invalidTrailingData_isTrailingData() {
        #expect(reason(of: NIOHTTPDecompression.ExtraDecompressionError.invalidTrailingData) == .trailingData)
    }

    /// A decoder that could not be set up is not about the body.
    @Test
    func aDecoderThatCouldNotBeSetUp_isLeftAlone() {
        let error = NIOHTTPDecompression.DecompressionError.initializationError(-2)

        #expect(reason(of: error) == nil)
        #expect(Internals.DecompressionError.translating(error) as? NIOHTTPDecompression.DecompressionError == error)
    }

    @Test
    func anyOtherError_isLeftAlone() {
        #expect(reason(of: CancellationError()) == nil)
    }

    #if canImport(Darwin)

    // MARK: - The system's

    private func head(encoding: String?) -> Internals.ResponseHead {
        Internals.ResponseHead(
            url: "http://localhost/",
            status: .init(code: 200, reason: "OK"),
            version: .init(minor: 1, major: 1),
            headers: encoding.map { [.init(name: "Content-Encoding", value: $0)] } ?? [],
            isKeepAlive: false
        )
    }

    @Test(arguments: [URLError.Code.cannotDecodeContentData, .cannotDecodeRawData])
    func aBodyTheSystemCouldNotDecode_isMalformed(_ code: URLError.Code) {
        let error = Internals.DecompressionError.translating(URLError(code), of: head(encoding: "gzip"))

        #expect((error as? Internals.DecompressionError)?.reason == .malformed)
    }

    /// Without an encoding there is nothing the system decoded: the error is about something
    /// else, and stays what it is.
    @Test
    func aDecodingErrorOfAPlainBody_isLeftAlone() {
        let error = Internals.DecompressionError.translating(
            URLError(.cannotDecodeContentData),
            of: head(encoding: nil)
        )

        #expect((error as? URLError)?.code == .cannotDecodeContentData)
    }

    /// Before a head there is nothing else the system could have been decoding.
    @Test(arguments: [URLError.Code.cannotDecodeContentData, .cannotDecodeRawData])
    func aDecodingErrorBeforeAnyHead_isMalformed(_ code: URLError.Code) {
        let error = Internals.DecompressionError.translating(URLError(code), of: nil)

        #expect((error as? Internals.DecompressionError)?.reason == .malformed)
    }

    @Test
    func anotherURLError_isLeftAlone() {
        let error = Internals.DecompressionError.translating(URLError(.timedOut), of: head(encoding: "gzip"))

        #expect((error as? URLError)?.code == .timedOut)
    }

    @Test(arguments: [
        ("gzip", "gzip"), ("x-gzip", "x-gzip"), ("deflate", "deflate"), ("br", "br"), ("GZIP", "gzip"),
        ("gzip, custom", "gzip"),
    ])
    func theEncodingsTheSystemDecodes(_ value: String, _ expected: String) {
        #expect(
            Internals.URLSessionClient.DecodedSizeBound.nativeEncoding(of: head(encoding: value)) == expected
        )
    }

    @Test(arguments: [nil, "identity", "zstd", "custom", "custom, gzip", "identity, gzip"])
    func anythingElse_isNotDecodedByTheSystem(_ value: String?) {
        #expect(Internals.URLSessionClient.DecodedSizeBound.nativeEncoding(of: head(encoding: value)) == nil)
    }

    @Test
    func theSizeBound_appliesOnlyToWhatTheSystemDecoded() {
        typealias Bound = Internals.URLSessionClient.DecodedSizeBound

        let encoded = head(encoding: "gzip")
        let plain = head(encoding: nil)

        #expect(Bound.limit(size: 10, head: encoded, isDecodedHere: false) == 10)
        #expect(Bound.limit(size: 10, head: plain, isDecodedHere: false) == nil)
        #expect(Bound.limit(size: 10, head: encoded, isDecodedHere: true) == nil)
        #expect(Bound.limit(size: nil, head: encoded, isDecodedHere: false) == nil)
    }

    #endif
}

#endif
