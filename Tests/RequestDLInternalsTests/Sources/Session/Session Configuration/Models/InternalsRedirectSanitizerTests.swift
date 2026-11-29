//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals

struct InternalsRedirectSanitizerTests {

    @Test
    func sanitize_whenOriginChanges_removesEverythingThatBelongsToTheOldOne() {
        // Given
        var headers: Internals.HTTPHeaders = [
            "Authorization": "Bearer secret",
            "cookie": "session=abc",
            "Origin": "https://example.com",
            "Proxy-Authorization": "Basic secret",
            "HOST": "api.internal",
            "X-Custom": "kept",
        ]

        // When
        Internals.RedirectSanitizer.sanitize(
            &headers,
            from: "https://example.com/a",
            to: "https://other.example.com/b"
        )

        // Then
        #expect(headers.pairs.map(\.name) == ["X-Custom"])
    }

    @Test(
        arguments: [
            ("https://example.com/a", "https://example.com/b"),
            ("https://example.com:8443/a", "https://example.com:8443/b?q=1"),
            ("http://example.com/a", "http://example.com/a#fragment"),
        ]
    )
    func sanitize_whenOriginIsTheSame_keepsEverything(previous: String, next: String) {
        // Given
        var headers: Internals.HTTPHeaders = ["Authorization": "Bearer secret", "Host": "api.internal"]

        // When
        Internals.RedirectSanitizer.sanitize(&headers, from: previous, to: next)

        // Then
        #expect(headers.pairs.count == 2)
    }

    /// Scheme and host are not case sensitive, and a port that is left out is the scheme's default
    /// (RFC 6454, RFC 3986): these are one origin, however the `Location` happens to spell it.
    @Test(
        arguments: [
            ("http://localhost:8080/a", "http://LOCALHOST:8080/b"),
            ("https://example.com/a", "HTTPS://Example.COM/b"),
            ("https://example.com/a", "https://example.com:443/b"),
            ("http://example.com:80/a", "http://example.com/b"),
            ("ws://example.com/a", "WS://example.com:80/b"),
            ("https://[::1]/a", "https://[::1]:443/b"),
        ]
    )
    func isSameOrigin_whenOnlyTheSpellingDiffers_isTrue(previous: String, next: String) {
        #expect(Internals.RedirectSanitizer.isSameOrigin(previous, next))
        #expect(Internals.RedirectSanitizer.isSameOrigin(next, previous))

        var headers: Internals.HTTPHeaders = ["Authorization": "Bearer secret", "Host": "api.internal"]
        Internals.RedirectSanitizer.sanitize(&headers, from: previous, to: next)
        #expect(headers.pairs.count == 2)
    }

    /// The default port of one scheme is not the default of another, and a port that is not the
    /// default still tells two origins apart.
    @Test(
        arguments: [
            ("http://example.com/a", "http://example.com:443/a"),
            ("https://example.com/a", "https://example.com:80/a"),
            ("http://example.com/a", "https://example.com:80/a"),
            ("http://localhost:8080/a", "http://LOCALHOST:8081/a"),
            ("http://example.com/a", "http://www.example.com/a"),
        ]
    )
    func isSameOrigin_whenNormalizedOriginsDiffer_isFalse(previous: String, next: String) {
        #expect(!Internals.RedirectSanitizer.isSameOrigin(previous, next))
    }

    /// AsyncHTTPClient compares the URLs as written and took the credentials off a redirect
    /// between two spellings of one origin. They are put back, and only then.
    @Test
    func restoreCredentials_whenTheOriginsAreTheSame_givesBackWhatWasTakenOff() {
        // Given
        let previous: Internals.HTTPHeaders = [
            "Authorization": "Bearer secret",
            "Proxy-Authorization": "Basic secret",
            "Cookie": "session=abc",
            "Origin": "http://localhost:8080",
            "X-Custom": "not a credential",
        ]
        var candidate: Internals.HTTPHeaders = ["Accept": "*/*", "Authorization": "Bearer newer"]

        // When
        Internals.RedirectSanitizer.restoreCredentials(
            in: &candidate,
            from: previous,
            previousURL: "http://localhost:8080/a",
            newURL: "http://LOCALHOST:8080/b"
        )

        // Then
        #expect(candidate.first(name: "Authorization") == "Bearer newer")
        #expect(candidate.first(name: "Proxy-Authorization") == "Basic secret")
        #expect(candidate.first(name: "Cookie") == "session=abc")
        #expect(candidate.first(name: "Origin") == "http://localhost:8080")
        #expect(!candidate.contains(name: "X-Custom"))
    }

    @Test
    func restoreCredentials_whenTheOriginChanges_givesBackNothing() {
        let previous: Internals.HTTPHeaders = ["Authorization": "Bearer secret", "Cookie": "session=abc"]
        var candidate: Internals.HTTPHeaders = ["Accept": "*/*"]

        Internals.RedirectSanitizer.restoreCredentials(
            in: &candidate,
            from: previous,
            previousURL: "http://localhost:8080/a",
            newURL: "http://other.example.com:8080/b"
        )

        #expect(candidate.pairs.map(\.name) == ["Accept"])
    }

    /// Scheme, host and port are each part of the origin (RFC 6454).
    @Test(
        arguments: [
            ("https://example.com/a", "http://example.com/a"),
            ("https://example.com/a", "https://example.org/a"),
            ("https://example.com/a", "https://example.com:8443/a"),
            ("https://example.com:8443/a", "https://example.com:9443/a"),
        ]
    )
    func isSameOrigin_whenSchemeHostOrPortDiffers_isFalse(previous: String, next: String) {
        #expect(!Internals.RedirectSanitizer.isSameOrigin(previous, next))
    }

    /// Nothing to compare means nothing to trust: it is treated as another origin.
    @Test
    func isSameOrigin_whenAURLDoesNotParse_isFalse() {
        #expect(!Internals.RedirectSanitizer.isSameOrigin("https://example.com/a", ""))
    }

    // MARK: - Hidden headers

    @Test
    func sanitize_whenOriginChangesAndHeadersAreHidden_removesBothScopesAndKeepsTheRest() {
        // Given
        var headers: Internals.HTTPHeaders = ["X-Api-Key": "a", "X-Token": "b", "X-Custom": "kept"]

        var hidden = Internals.RedirectHiddenHeaders()
        hidden.insert(name: "x-api-key", onAnyRedirect: false)
        hidden.insert(name: "X-TOKEN", onAnyRedirect: true)

        // When
        Internals.RedirectSanitizer.sanitize(
            &headers,
            from: "https://example.com/a",
            to: "https://other.example.com/b",
            hidden: hidden
        )

        // Then
        #expect(headers.pairs.map(\.name) == ["X-Custom"])
    }

    @Test
    func sanitize_whenOriginIsTheSameAndHeadersAreHidden_removesOnlyWhatIsHiddenOnAnyRedirect() {
        // Given
        var headers: Internals.HTTPHeaders = [
            "X-Api-Key": "a",
            "X-Token": "b",
            "Authorization": "Bearer secret",
        ]

        var hidden = Internals.RedirectHiddenHeaders()
        hidden.insert(name: "X-Api-Key", onAnyRedirect: false)
        hidden.insert(name: "x-token", onAnyRedirect: true)

        // When
        Internals.RedirectSanitizer.sanitize(
            &headers,
            from: "https://example.com/a",
            to: "https://example.com/b",
            hidden: hidden
        )

        // Then
        #expect(Set(headers.pairs.map(\.name)) == ["X-Api-Key", "Authorization"])
    }

    @Test
    func insert_whenANameIsMarkedForBothScopes_keepsItInEach() {
        // Given
        var hidden = Internals.RedirectHiddenHeaders()

        // When
        hidden.insert(name: "X-Api-Key", onAnyRedirect: false)
        hidden.insert(name: "x-api-KEY", onAnyRedirect: true)
        hidden.insert(name: "", onAnyRedirect: true)

        // Then
        #expect(hidden.otherOrigins == ["x-api-key"])
        #expect(hidden.anyRedirect == ["x-api-key"])
        #expect(!hidden.isEmpty)
        #expect(Internals.RedirectHiddenHeaders().isEmpty)
    }

    @Test
    func configuration_whenHiddenHeadersDiffer_isNotEqual() {
        // Given
        var lhs = Internals.Session.Configuration()
        let rhs = Internals.Session.Configuration()

        // When
        lhs.redirectHiddenHeaders.insert(name: "X-Api-Key", onAnyRedirect: false)

        // Then
        #expect(lhs != rhs)
    }

    // MARK: - Reported URL

    @Test(
        arguments: [
            ("http://user:pw@example.com/next", "http://example.com/next"),
            ("https://user@example.com:8443/a?q=a@b#frag", "https://example.com:8443/a?q=a@b#frag"),
            ("http://:pw@example.com/", "http://example.com/"),
            ("http://example.com/a?mail=a@b", "http://example.com/a?mail=a@b"),
            ("http://example.com/", "http://example.com/"),
            ("http://[bad", "http://[bad"),
            ("", ""),
        ]
    )
    func removingUserInfo_takesTheUserAndPasswordOutOfTheReportedURL(url: String, expected: String) {
        #expect(Internals.RedirectSanitizer.removingUserInfo(from: url) == expected)
    }

    @Test(
        arguments: [
            (UInt(304), true), (305, true), (301, false), (302, false), (303, false), (307, false), (200, false),
        ]
    )
    func isNotARedirect_isTrueForNotModifiedAndUseProxyOnly(statusCode: UInt, expected: Bool) {
        #expect(Internals.RedirectSanitizer.isNotARedirect(statusCode: statusCode) == expected)
    }
}
