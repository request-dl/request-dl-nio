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

    /// A URL a caller did not write as a URL: a credential in the userinfo, a capability in the
    /// query. The full-width `@` is not one for the parser, so it is a URL the parser refuses too.
    static let secretURLs = [
        "http://user:SECRET@127.0.0.1:99999/x?token=SECRET#SECRET",
        "http://u:SECRET\u{FF20}127.0.0.1:12ab/x?token=SECRET",
        "http://u:pa/SECRET@127.0.0.1:12ab/x",
        "http://u:SECRET%40127.0.0.1:12ab/x",
        "http://u:SE?SECRET@127.0.0.1:12ab/x",
        "http://u:SE#SECRET@127.0.0.1:12ab/x",
        // A password of digits that could be a port, then a `/`: the parser reads `u:99999` as a
        // host and a port, and `SECRET@h.example/x` as the path.
        "http://u:99999/SECRET@h.example/x",
        "http://u:123456/SECRET@127.0.0.1:12ab/x",
    ]

    /// A URL with no userinfo: what is wrong with it is what the error is about, so it is shown,
    /// with no query and no fragment. A user and a password that the parser finds are left out
    /// and the rest is kept.
    static let shownURLs: [(url: String, shown: String)] = [
        ("http://127.0.0.1:12ab/x", "http://127.0.0.1:12ab/x"),
        ("http://h.example:-1/x", "http://h.example:-1/x"),
        ("http://::1", "http://::1"),
        ("http://127.0.0.1:12ab/x?token=T#F", "http://127.0.0.1:12ab/x"),
        ("http://user:SECRET@127.0.0.1:99999/x?token=SECRET", "http://127.0.0.1:99999/x"),
    ]

    private func expectNoSecret(in error: any Error) {
        guard let error = error as? FlexibleURLError else {
            Issue.record("Expected FlexibleURLError, got \(error)")
            return
        }

        #expect(error.context == .invalidURL)
        #expect(!error.url.contains("SECRET"))
        #expect(!"\(error)".contains("SECRET"))
        #expect(!error.url.contains("SE?"))
        #expect(!error.url.contains("SE#"))
        #expect(!error.url.contains("u:"))
        #expect(error.url.hasPrefix("http://"))
    }

    private func configuration(url: String) -> RequestConfiguration {
        var configuration = RequestConfiguration()
        configuration.exactURL = url
        return configuration
    }

    private func expectShown(_ error: any Error, as shown: String) {
        guard let error = error as? FlexibleURLError else {
            Issue.record("Expected FlexibleURLError, got \(error)")
            return
        }

        #expect(error.context == .invalidURL)
        #expect(error.url == shown)
    }

    #if canImport(NIOCore)
    /// The way a URL a server named reaches the request: the `Location` of a resumable upload.
    @Test(arguments: invalidURLs)
    func nio_whenThePortDoesNotFit_throwsBeforeTheRequestIsBuilt(_ url: String) {
        let configuration = configuration(url: url)

        #expect(throws: FlexibleURLError.self) {
            try configuration.build(eventLoop: MultiThreadedEventLoopGroup.singleton.any())
        }
    }

    @Test(arguments: secretURLs)
    func nio_whenTheURLIsRefused_theErrorHasNoUserPasswordQueryOrFragment(_ url: String) {
        let configuration = configuration(url: url)

        do {
            _ = try configuration.build(eventLoop: MultiThreadedEventLoopGroup.singleton.any())
            Issue.record("Not expecting success")
        } catch {
            expectNoSecret(in: error)
        }
    }

    @Test(arguments: shownURLs)
    func nio_whenTheURLHasNoUserInfo_theErrorShowsTheURLWithoutQueryAndFragment(
        _ url: String,
        shown: String
    ) {
        let configuration = configuration(url: url)

        do {
            _ = try configuration.build(eventLoop: MultiThreadedEventLoopGroup.singleton.any())
            Issue.record("Not expecting success")
        } catch {
            expectShown(error, as: shown)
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

        #expect(throws: FlexibleURLError.self) {
            try configuration.buildURLRequestWithoutBody()
        }
    }

    @Test(arguments: secretURLs)
    func urlSession_whenTheURLIsRefused_theErrorHasNoUserPasswordQueryOrFragment(_ url: String) {
        let configuration = configuration(url: url)

        do {
            _ = try configuration.buildURLRequestWithoutBody()
            Issue.record("Not expecting success")
        } catch {
            expectNoSecret(in: error)
        }
    }

    @Test(arguments: shownURLs)
    func urlSession_whenTheURLHasNoUserInfo_theErrorShowsTheURLWithoutQueryAndFragment(
        _ url: String,
        shown: String
    ) {
        let configuration = configuration(url: url)

        do {
            _ = try configuration.buildURLRequestWithoutBody()
            Issue.record("Not expecting success")
        } catch {
            expectShown(error, as: shown)
        }
    }

    /// A URL the parser refuses and whose port is fine: the error is the internal one, with the
    /// same redaction.
    @Test
    func urlSession_whenTheURLDoesNotParse_theErrorHasNoUserPasswordOrQuery() {
        let configuration = configuration(url: "http://user:SECRET@exa mple.com/x?token=SECRET")

        do {
            _ = try configuration.buildURLRequestWithoutBody()
            Issue.record("Not expecting success")
        } catch let error as InvalidRequestURLError {
            #expect(!error.url.contains("SECRET"))
        } catch {
            Issue.record("Expected InvalidRequestURLError, got \(error)")
        }
    }
    #endif
}
