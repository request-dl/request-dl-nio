//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDL

struct FlexibleURLTests {

    @Test func completeURL() async throws {
        // Given
        let endpointString = "https://api.example.com/v1/users"

        // When
        let resolved = try await resolve(FlexibleURL(endpointString))

        // Then
        #expect(resolved.requestConfiguration.url == endpointString)
    }

    @Test func completeURLWithQuery() async throws {
        // Given
        let endpointString = "https://api.example.com/v1/users?status=active&page=1"

        // When
        let resolved = try await resolve(FlexibleURL(endpointString))

        // Then
        #expect(resolved.requestConfiguration.url == endpointString)
    }

    /// `RequestConfiguration.url` joins query items as-is, expecting them already percent
    /// encoded. Reading them back decoded (`URLComponents.queryItems`) turned an escaped
    /// delimiter into a live one: `%26` split one parameter into two, `%3D` added a second `=`,
    /// and `%2B` became a `+` a server reads as a space.
    @Test(
        arguments: [
            "https://api.example.com/search?q=a%26b",
            "https://api.example.com/search?q=1%2B1&lang=en",
            "https://api.example.com/search?q=a%3Db",
        ]
    )
    func completeURLKeepsPercentEscapedDelimitersEscaped(_ endpointString: String) async throws {
        // When
        let resolved = try await resolve(FlexibleURL(endpointString))

        // Then
        #expect(resolved.requestConfiguration.url == endpointString)
    }

    /// A bare `name` is a different query from `name=`: a server can read the flag by its
    /// presence alone, and a presigned URL signs the exact bytes (S3 sub-resources such as
    /// `?uploads`). `URLComponents` hands a bare name back with a `nil` value, and reading that as
    /// an empty string rendered `?uploads` as `?uploads=`.
    @Test(
        arguments: [
            "https://api.example.com/bucket/key?uploads",
            "https://api.example.com/bucket/key?uploads=",
            "https://api.example.com/search?a=1&flag&b=",
            "https://api.example.com/search?thumbnail&sig=abc",
        ]
    )
    func completeURLKeepsValuelessAndEmptyValuedQueriesAsWritten(_ endpointString: String) async throws {
        // When
        let resolved = try await resolve(FlexibleURL(endpointString))

        // Then
        #expect(resolved.requestConfiguration.url == endpointString)
    }

    @Test func relativeURLKeepsAValuelessQueryAsWritten() async throws {
        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.example.com")
                FlexibleURL("/bucket/key?uploads")
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == "https://api.example.com/bucket/key?uploads")
    }

    @Test func relativeURLKeepsPercentEscapedDelimitersEscaped() async throws {
        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.example.com")
                FlexibleURL("/search?q=a%26b")
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == "https://api.example.com/search?q=a%26b")
    }

    @Test func completeURLWithPort() async throws {
        // Given
        let endpointString = "http://localhost:8080/api/debug"

        // When
        let resolved = try await resolve(FlexibleURL(endpointString))

        // Then
        #expect(resolved.requestConfiguration.url == endpointString)
    }

    @Test func relativePath() async throws {
        // Given
        let endpointPath = "/v2/data"
        let expectedUrl = "https://api.service.com/v2/data"  // BaseURL defaults to https

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func relativePathWithoutLeadingSlash() async throws {
        // Given
        let endpointPath = "v2/data"
        let expectedUrl = "https://api.service.com/v2/data"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func queryParametersOnly() async throws {
        // Given
        let queryParamString = "?q=foo&limit=10"
        let expectedUrl = "https://api.service.com/search?q=foo&limit=10"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                Path("search")
                FlexibleURL(queryParamString)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func relativePathWithTrailingSlash() async throws {
        // Given
        let endpointPath = "/folders/"
        let expectedUrl = "https://api.service.com/folders/"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func relativePathWithTrailingSlashFollowedByAnotherPath() async throws {
        // Given
        let endpointPath = "/folders/"
        let expectedUrl = "https://api.service.com/folders/item_id"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(endpointPath)
                Path("item_id")
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    /// Classification must not search the *entire* normalized string for `"://"`, including
    /// the query: an ordinary relative path whose query value happens to contain it (a redirect
    /// URL, say) would be misread as a complete URL. Once parsed, that string has no `host`, so
    /// `baseURL` stays untouched, but the path/query would append with `fromStart: true` (the
    /// complete-URL branch's behavior) instead of `fromStart: false`, prepending "search" ahead
    /// of the existing "v1" path instead of after it.
    @Test func relativePathWithQueryValueContainingSchemeSeparator_appendsAfterExistingPath() async throws {
        // Given
        let endpointPath = "/search?redirect=http://evil.example.com"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                Path("v1")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.baseURL == "https://api.service.com")
        #expect(resolved.requestConfiguration.pathComponents.joinedAsPath() == "v1/search")
    }

    @Test func relativePathAppendedToExistingPath() async throws {
        // Given
        let endpointPath = "resource"
        let expectedUrl = "https://api.service.com/api/v1/resource"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                Path("api/v1")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func completeURLWithRelativePathOverridesBaseURL() async throws {
        // Given
        let completeFlexibleURL = "https://different-api.com/v3/status"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("should-be-overridden.com")
                FlexibleURL(completeFlexibleURL)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == completeFlexibleURL)
    }

    @Test func completeURLWithPathPrependsToExistingPath() async throws {
        // Given
        let completeFlexibleURLWithPrependPath = "https://api.service.com/new/endpoint"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                Path("old")
                FlexibleURL(completeFlexibleURLWithPrependPath)
            }
        )

        // Then
        // The path from the complete URL ("new/endpoint") should prepend to the existing path ("old").
        // Result should be the base URL from the complete URL plus the prepended path.
        #expect(resolved.requestConfiguration.url == "https://api.service.com/new/endpoint/old")
    }

    @Test func endpointWithSpacesTrimmed() async throws {
        // Given
        // The spaces around the whole string are trimmed. One inside is part of the path.
        let endpointPath = " / spaced/path/ "
        let expectedUrl = "https://api.service.com/%20spaced/path/"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(endpointPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func invalidURLStringThrowsError() async throws {
        // Given
        let invalidFlexibleURLString = "not a valid url at all!"
        let expectedUrl = "/not%20a%20valid%20url%20at%20all!"

        // When
        let resolved = try await resolve(FlexibleURL(invalidFlexibleURLString))

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func endpointWithQueryAppendsToExistingQuery() async throws {
        // Given
        let endpointQueryString = "?added=by_endpoint&flag=true"
        let expectedUrl = "https://api.service.com?initial=param&added=by_endpoint&flag=true"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                Query(name: "initial", value: "param")
                FlexibleURL(endpointQueryString)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    @Test func completeURLWithQueryOverridesBaseURLAndAppendsQueries() async throws {
        // Given
        let completeFlexibleURLWithQuery = "https://new-api.com/v2/items?new_param=42"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("should-be-overridden.com")
                Query(name: "old_query", value: "value")
                FlexibleURL(completeFlexibleURLWithQuery)
            }
        )

        // Then
        // BaseURL is overridden. Existing query is appended *after* the query from the complete URL.
        // Result: New base URL + complete endpoint path + complete endpoint query + existing query.
        #expect(resolved.requestConfiguration.url == "https://new-api.com/v2/items?new_param=42&old_query=value")
    }

    @Test func neverBody() async throws {
        // Given
        let property = FlexibleURL("/some/path")

        // Then
        try await assertNever(property.body)
    }

    @Test func completeURLWithUnparseableHostThrowsInvalidURL() async throws {
        // Given
        let unparseableURL = "http://a b.com/x"
        var thrownError: FlexibleURLError?

        // When
        do {
            _ = try await resolve(FlexibleURL(unparseableURL))
        } catch let error as FlexibleURLError {
            thrownError = error
        }

        // Then
        if case .invalidURL = thrownError?.context {
            // Expected.
        } else {
            Issue.record("Expected .invalidURL, got \(String(describing: thrownError?.context))")
        }
        #expect(thrownError?.url == unparseableURL)
    }

    /// See `BaseURLTests`: the number that does not fit in 16 bits ended the process on `.nio`.
    @Test(arguments: ["http://127.0.0.1:99999/path", "https://example.com:65536"])
    func completeURLWithAPortAbove65535ThrowsInvalidURL(_ url: String) async throws {
        do {
            _ = try await resolve(FlexibleURL(url))

            Issue.record("Not expecting success for \(url)")
        } catch let error as FlexibleURLError {
            if case .invalidURL = error.context {
                // Expected.
            } else {
                Issue.record("Expected .invalidURL, got \(error.context)")
            }
            #expect(error.url == url)
        }
    }

    @Test func completeURLWithEmptyHostThrowsInvalidHost() async throws {
        // Given
        let emptyHostURL = "https:///path"
        var thrownError: FlexibleURLError?

        // When
        do {
            _ = try await resolve(FlexibleURL(emptyHostURL))
        } catch let error as FlexibleURLError {
            thrownError = error
        }

        // Then
        if case .invalidHost = thrownError?.context {
            // Expected.
        } else {
            Issue.record("Expected .invalidHost, got \(String(describing: thrownError?.context))")
        }
        #expect(thrownError?.url == emptyHostURL)
    }

    @Test func rootPathResolvesWithoutTrailingSlash() async throws {
        // Given
        let rootPath = "/"
        // A path made only of slashes is trimmed away entirely by `joinedAsPath()`, so the
        // final URL carries no path suffix even though `FlexibleURLNode` internally records a
        // single "/" path component for it.
        let expectedUrl = "https://api.service.com"

        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("api.service.com")
                FlexibleURL(rootPath)
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == expectedUrl)
    }

    // MARK: - User info

    /// The request would not send a user name or a password in the URL (only the scheme, the host
    /// and the port are kept), and a URL ends up in logs: they are an error, and the error does
    /// not repeat them.
    @Test(arguments: [
        "https://user:password@example.com",
        "https://user@example.com/path?q=1",
        "https://:password@example.com:8443",
        "  https://user:password@example.com  ",
    ])
    func completeURLWithUserInfoThrowsUserInfoNotAllowed(_ url: String) async {
        // When
        let error = await #expect(throws: FlexibleURLError.self) {
            try await resolve(FlexibleURL(url))
        }

        // Then
        #expect(error?.context == .userInfoNotAllowed)
        #expect(error?.url.contains("password") == false)
        #expect(error?.url.contains("user") == false)
        #expect(error?.url.contains("example.com") == true)
    }

    /// Whatever the error, a URL in it is redacted, the unparseable one included.
    @Test func unparseableCompleteURLWithUserInfo_isRedactedInTheError() async {
        // When
        let error = await #expect(throws: FlexibleURLError.self) {
            try await resolve(FlexibleURL("http://user:secret@a b.com/x"))
        }

        // Then
        #expect(error?.context == .userInfoNotAllowed)
        #expect(error?.url == "http://REDACTED@a b.com/x")
    }

    @Test(arguments: [
        ("https://example.com/users/a@b.c", "https://example.com/users/a@b.c"),
        ("https://example.com?email=a@b.c", "https://example.com?email=a@b.c"),
        ("https://example.com:8443/a", "https://example.com:8443/a"),
    ])
    func completeURLWithAnAtSignOutsideTheAuthority_isAccepted(
        _ url: String,
        _ expected: String
    ) async throws {
        // When
        let resolved = try await resolve(FlexibleURL(url))

        // Then
        #expect(resolved.requestConfiguration.url == expected)
    }

    @Test func relativePathWithAnAtSign_hasNoAuthorityToCheck() async throws {
        // When
        let resolved = try await resolve(
            TestProperty {
                BaseURL("example.com")
                FlexibleURL("/users/a@b.c")
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == "https://example.com/users/a@b.c")
    }

    // MARK: - Percent encoded path

    /// `%2F` is a slash that belongs to its segment, and `%25` is a literal percent sign. Reading
    /// the decoded path turned the first into another resource and dropped the second.
    @Test func fullURLKeepsThePercentEscapesOfItsPath() async throws {
        // Given
        let resolved = try await resolve(FlexibleURL("https://example.com/a%2Fb/100%25/x%20y"))

        // Then
        #expect(resolved.requestConfiguration.pathComponents == ["a%2Fb", "100%25", "x%20y"])
        #expect(resolved.requestConfiguration.url == "https://example.com/a%2Fb/100%25/x%20y")
    }

    @Test func relativePathKeepsThePercentEscapesOfItsPath() async throws {
        // Given
        let resolved = try await resolve(
            TestProperty {
                BaseURL("example.com")
                FlexibleURL("/files/a%2Fb/%C3%A9?x=1")
            }
        )

        // Then
        #expect(resolved.requestConfiguration.url == "https://example.com/files/a%2Fb/%C3%A9?x=1")
    }

    @Test func dotSegmentsAreKeptAsGiven() async throws {
        // Given
        let resolved = try await resolve(FlexibleURL("https://example.com/files/%2e%2e/secret"))

        // Then
        #expect(resolved.requestConfiguration.url == "https://example.com/files/%2E%2E/secret")
    }

    @Test func aSpaceInThePathIsEncoded() async throws {
        // Given
        let resolved = try await resolve(FlexibleURL("https://example.com/a b/c"))

        // Then
        #expect(resolved.requestConfiguration.url == "https://example.com/a%20b/c")
    }

    // MARK: - Percent-encoded delimiters in the host

    /// `URLComponents.host` is already percent-decoded, so an `%23`, `%2F`, `%3F` or `%40` in the
    /// host became a real `#`, `/`, `?` or `@` in the base URL: the request then went to a
    /// different host than the one a caller validated on `URL(string:)?.host`.
    @Test(arguments: [
        "https://attacker.com%23.good.com/v1/users",
        "https://attacker.com%2F.good.com/v1/users",
        "https://attacker.com%3F.good.com/v1/users",
        "https://attacker.com%5C.good.com/v1/users",
        "https://attacker.com%0D%0A.good.com/v1/users",
        "https://attacker.com%20.good.com/v1/users",
        "https://attacker.com%2523.good.com/v1/users",
        "https://127.0.0.1%3A6379/x",
        "https://attacker.com%3A80.good.com/x",
        "https://[::1%2523]/x",
    ])
    func completeURLWithAnEncodedDelimiterInTheHost_throwsInvalidHost(_ url: String) async {
        // When
        let error = await #expect(throws: FlexibleURLError.self) {
            try await resolve(FlexibleURL(url))
        }

        // Then
        #expect(error?.context == .invalidHost)
        #expect(error?.url == url)
    }

    @Test func completeURLWithAnEncodedAtSignInTheHost_throwsUserInfoNotAllowed() async {
        // When
        let error = await #expect(throws: FlexibleURLError.self) {
            try await resolve(FlexibleURL("https://attacker.com%40good.com/v1/users"))
        }

        // Then
        #expect(error?.context == .userInfoNotAllowed)
    }

    @Test(arguments: [
        ("https://example.com:8443/a", "https://example.com:8443/a"),
        ("https://[::1]:8443/a", "https://[::1]:8443/a"),
        ("https://[2001:db8::1]/a", "https://[2001:db8::1]/a"),
        ("http://192.168.0.1:8080/a?b=1", "http://192.168.0.1:8080/a?b=1"),
        ("https://[fe80::1%25en0]:8443/a", "https://[fe80::1%en0]:8443/a"),
    ])
    func completeURLWithALegitimateHost_isAccepted(_ url: String, _ expected: String) async throws {
        // When
        let resolved = try await resolve(FlexibleURL(url))

        // Then
        #expect(resolved.requestConfiguration.url == expected)
    }

    /// Foundation hands back an IDN host the way it prefers (Unicode on Darwin), so only that it
    /// resolves, and under which host, is the point here.
    @Test(arguments: ["https://xn--mnchen-3ya.de/a", "https://münchen.de/a"])
    func completeURLWithAnInternationalizedHost_isAccepted(_ url: String) async throws {
        // When
        let resolved = try await resolve(FlexibleURL(url))

        // Then
        #expect(resolved.requestConfiguration.url.hasPrefix("https://"))
        #expect(resolved.requestConfiguration.url.hasSuffix(".de/a"))
    }

    /// The escapes that are not delimiters stay what they were before the check.
    @Test func completeURLWithAnEncodedDelimiterOutsideTheHost_isStillAccepted() async throws {
        // When
        let resolved = try await resolve(FlexibleURL("https://example.com/a%23b%3Fc%40d?q=%23"))

        // Then
        #expect(resolved.requestConfiguration.url == "https://example.com/a%23b%3Fc%40d?q=%23")
    }
}
