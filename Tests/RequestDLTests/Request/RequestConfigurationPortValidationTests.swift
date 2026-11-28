//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL
@testable import RequestDLInternals

#if canImport(NIOCore)
import NIOCore
import NIOPosix
#endif

/// A URL whose port does not fit in 16 bits is refused before it is built, whichever executor
/// would run it. On `.nio` and `.nioTransportServices` it is not an error to AsyncHTTPClient:
/// NIOCore's `in_port_t(port)` traps when the connection target is made, and the process ends.
/// `URLSession` answers it with a connection error.
struct RequestConfigurationPortValidationTests {

    static let invalidURLs = [
        "http://127.0.0.1:99999/",
        "http://127.0.0.1:65536/path?x=1",
        "http://[::1]:70000/",
    ]

    private func configuration(url: String) -> RequestConfiguration {
        var configuration = RequestConfiguration()
        configuration.exactURL = url
        return configuration
    }

    #if canImport(NIOCore)
    /// The way a URL a server named reaches the request: the `Location` of a resumable upload.
    @Test(arguments: invalidURLs)
    func nio_whenThePortDoesNotFit_throwsBeforeTheRequestIsBuilt(_ url: String) {
        let configuration = configuration(url: url)

        #expect(throws: Internals.InvalidURLPortError.self) {
            try configuration.build(eventLoop: MultiThreadedEventLoopGroup.singleton.any())
        }
    }

    @Test
    func nio_whenThePortFits_buildsTheRequest() throws {
        let configuration = configuration(url: "http://127.0.0.1:65535/path")

        let request = try configuration.build(eventLoop: MultiThreadedEventLoopGroup.singleton.any())

        #expect(request.port == 65535)
    }
    #endif

    #if canImport(Darwin)
    @Test(arguments: invalidURLs)
    func urlSession_whenThePortDoesNotFit_throws(_ url: String) {
        let configuration = configuration(url: url)

        #expect(throws: Internals.InvalidURLPortError.self) {
            try configuration.buildURLRequestWithoutBody()
        }
    }
    #endif
}
