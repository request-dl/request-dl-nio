//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

struct CURLCommandParserTests {

    // MARK: - URL

    @Test
    func bareTrailingURL() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse("curl https://example.com/users")

        // Then
        #expect(configuration.url == "https://example.com/users")
        #expect(configuration.method == nil)
    }

    @Test
    func urlFlag() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse("curl --url https://example.com/users?a=1")

        // Then
        #expect(configuration.url == "https://example.com/users?a=1")
    }

    @Test
    func missingURLThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -X POST")
        }

        do {
            _ = try await CURLCommandParser.parse("curl -X POST")
            Issue.record("Not expecting success")
        } catch let error as CURLParsingError {
            #expect(error.context == .missingURL)
        }
    }

    // MARK: - Method

    @Test
    func requestFlag() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse("curl -X DELETE https://example.com")

        // Then
        #expect(configuration.method == "DELETE")
    }

    @Test
    func longRequestFlag() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse("curl --request PATCH https://example.com")

        // Then
        #expect(configuration.method == "PATCH")
    }

    // MARK: - Headers

    @Test
    func headerFlag() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -H 'Accept: application/json' -H 'X-Trace: abc' https://example.com"
        )

        // Then
        #expect(configuration.headers["Accept"] == ["application/json"])
        #expect(configuration.headers["X-Trace"] == ["abc"])
    }

    @Test
    func headerFlagWithValueContainingColon() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -H 'Referer: http://example.com/from' https://example.com"
        )

        // Then
        #expect(configuration.headers["Referer"] == ["http://example.com/from"])
    }

    @Test
    func malformedHeaderThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -H 'NoColon' https://example.com")
        }
    }

    // MARK: - Data

    @Test
    func dataFlagDefaultsToPOSTAndFormURLEncodedContentType() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl -d 'name=John Doe' https://example.com"#
        )

        // Then
        #expect(configuration.method == "POST")
        #expect(configuration.headers["Content-Type"] == ["application/x-www-form-urlencoded"])
        #expect(try await bodyString(configuration) == "name=John Doe")
    }

    @Test
    func dataFlagDoesNotOverrideExplicitContentType() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl -H 'Content-Type: application/json' -d '{"a":1}' https://example.com"#
        )

        // Then
        #expect(configuration.headers["Content-Type"] == ["application/json"])
        #expect(try await bodyString(configuration) == #"{"a":1}"#)
    }

    @Test
    func repeatedDataFlagsAreJoinedWithAmpersand() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -d 'a=1' -d 'b=2' https://example.com"
        )

        // Then
        #expect(try await bodyString(configuration) == "a=1&b=2")
    }

    @Test
    func dataFlagDoesNotOverrideExplicitMethod() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -X PATCH -d 'a=1' https://example.com"
        )

        // Then
        #expect(configuration.method == "PATCH")
    }

    @Test
    func dataRawAndDataBinaryAreAccepted() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl --data-raw 'raw' https://example.com"#
        )

        // Then
        #expect(try await bodyString(configuration) == "raw")
    }

    /// `curlShellQuote` (what `.description(.cURL)` emits) writes every byte of a non-ASCII value
    /// as its own `\xHH` escape inside `$'...'`. Those escapes are UTF-8 bytes, so a run of them
    /// must be decoded as one UTF-8 sequence, not as one Latin-1 scalar per byte (which turned
    /// `é`, `\xc3\xa9`, into the two characters `Ã©` and double-encoded the body on the wire).
    @Test
    func ansiCHexEscapesAreDecodedAsUTF8() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl --data-raw $'caf\xc3\xa9 \xe2\x9c\x93' https://example.com"#
        )

        // Then
        let body = try #require(configuration.body)
        #expect(try await drain(body) == Data("café ✓".utf8))
    }

    @Test
    func descriptionOfANonASCIIPayloadRoundTripsThroughTheParser() async throws {
        // Given
        let command = try await DataTask {
            BaseURL("example.com")
            RequestMethod(.post)
            Payload(verbatim: "José, 東京", contentType: .text)
        }
        .description(.cURL)

        // When
        let configuration = try await CURLCommandParser.parse(command)

        // Then
        #expect(try await bodyString(configuration) == "José, 東京")
    }

    // MARK: - -G / --get

    @Test
    func getFlagMovesDataToQueryString() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -G -d 'a=1' -d 'b=2' https://example.com/search"
        )

        // Then
        #expect(configuration.url == "https://example.com/search?a=1&b=2")
        #expect(configuration.method == nil)
        #expect(configuration.body == nil)
    }

    @Test
    func getFlagAppendsToExistingQueryString() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -G -d 'b=2' https://example.com/search?a=1"
        )

        // Then
        #expect(configuration.url == "https://example.com/search?a=1&b=2")
    }

    // MARK: - -u / --user

    @Test
    func userFlagSetsBasicAuthorizationHeader() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -u john:secret https://example.com"
        )

        // Then
        let expectedToken = Data("john:secret".utf8).base64EncodedString()
        #expect(configuration.headers["Authorization"] == ["Basic \(expectedToken)"])
    }

    @Test
    func malformedUserFlagThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -u johnsecret https://example.com")
        }
    }

    // MARK: - -F / --form

    @Test
    func formFlagSendsMultipartFieldsAndDefaultsToPOST() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -F 'name=John Doe' -F 'age=30' https://example.com/upload"
        )

        // Then
        #expect(configuration.method == "POST")
        #expect(configuration.headers["Content-Type"]?.first?.hasPrefix("multipart/form-data; boundary=") == true)

        let body = try #require(configuration.body)
        let bodyText = String(decoding: try await drain(body), as: UTF8.self)

        #expect(bodyText.contains(#"name="name""#))
        #expect(bodyText.contains("John Doe"))
        #expect(bodyText.contains(#"name="age""#))
        #expect(bodyText.contains("30"))
    }

    // MARK: - --form-string

    /// `--form-string` is `-F` with no `@file`, no `<file` and no `;type=`: the value is the text
    /// it says, so it is what a description writes for a field that has to stay text.
    @Test
    func formStringKeepsAFileLookingValueAsText() async throws {
        // Given / When: no capability, since nothing is read from the machine.
        let configuration = try await CURLCommandParser.parseCommand(
            "curl --form-string 'a=@/etc/hosts' --form-string 'b=<secret.txt' --form-string 'c=x;type=text/html' "
                + "https://example.com/upload",
            allowing: []
        ).requestConfiguration

        // Then
        let bodyText = try await bodyString(configuration)

        #expect(configuration.method == "POST")
        #expect(bodyText.contains("@/etc/hosts"))
        #expect(bodyText.contains("<secret.txt"))
        #expect(bodyText.contains("x;type=text/html"))
        #expect(!bodyText.contains("filename="))
    }

    @Test
    func formStringWithoutAnEqualsSignThrows() async throws {
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --form-string noequals https://example.com")
        }
    }

    // MARK: - URL scheme

    /// A pasted command must not reach what `http(s)` cannot: AsyncHTTPClient also takes `unix://`,
    /// `http+unix://` and `https+unix://`, a local socket such as `docker.sock`.
    @Test(arguments: [
        "unix:///var/run/docker.sock/v1.41/containers/json",
        "http+unix://%2Fvar%2Frun%2Fdocker.sock/containers/json",
        "https+unix://%2Fvar%2Frun%2Fdocker.sock/containers/json",
        "UNIX:///var/run/docker.sock/",
        "ftp://example.com/file",
        "file:///etc/passwd",
        "ws://example.com",
        "localhost:8080/x",
        " http+unix://%2Fvar%2Frun%2Fdocker.sock/containers/json",
        "/unix:///var/run/docker.sock/",
        "\t unix:///var/run/docker.sock/",
        " / https+unix://%2Fvar%2Frun%2Fdocker.sock/x",
    ])
    func urlWithASchemeOtherThanHTTPThrows(_ url: String) async {
        for command in ["curl '\(url)'", "curl --url '\(url)'"] {
            let error = await #expect(throws: CURLParsingError.self) {
                try await CURLCommandParser.parseCommand(command, allowing: [])
            }

            #expect(error?.context == .unsupportedFlag)
            #expect(error?.token?.contains("/var/run") != true)
        }
    }

    /// What comes before a `:` is a scheme only when it is shaped like one, and a bare host is left
    /// to the executor.
    @Test(arguments: ["[::1]:8080/x", "1abc:80/x", "a_b:80/x", "example.com", "é:80/x"])
    func urlWithNoSchemeShapedPrefixIsNotRefusedAsAScheme(_ url: String) async throws {
        let configuration = try await CURLCommandParser.parseCommand("curl '\(url)'", allowing: []).requestConfiguration

        #expect(configuration.baseURL == url)
    }

    /// In `alice:secret@host` the text before the colon is a user name, and an error is logged.
    @Test func schemeErrorDoesNotEchoAUserName() async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand("curl 'alice:s3cret@example.com/x'", allowing: [])
        }

        #expect(error?.context == .unsupportedFlag)
        #expect(error?.token?.contains("alice") != true)
        #expect(error?.token?.contains("s3cret") != true)
    }

    /// A command is pasted from somewhere that holds secrets, and an error is what callers log: it
    /// names the flag that was wrong and never the value that was typed after it.
    @Test(arguments: [
        ("curl -H 'Authorization Bearer s3cr3t' https://example.com", "-H", CURLParsingError.Context.malformedArgument),
        ("curl --header 'Authorization Bearer s3cr3t' https://example.com", "--header", .malformedArgument),
        ("curl -u s3cr3t https://example.com", "-u", .malformedArgument),
        ("curl -F s3cr3t https://example.com", "-F", .malformedArgument),
        ("curl --form-string s3cr3t https://example.com", "--form-string", .malformedArgument),
        ("curl --max-redirs s3cr3t https://example.com", "--max-redirs", .malformedArgument),
        ("curl --url https://a.example --url https://user:s3cr3t@b.example", "second URL", .unsupportedFlag),
        ("curl https://a.example https://user:s3cr3t@b.example", "second URL", .unsupportedFlag),
    ])
    func errorsNameTheFlagAndNeverTheValue(
        _ command: String,
        _ token: String,
        _ context: CURLParsingError.Context
    ) async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand(command)
        }

        #expect(error?.context == context)
        #expect(error?.token == token)
        #expect(error?.description.contains("s3cr3t") == false)
    }

    /// curl lets a value be written attached to its flag, and the tokenizer does not split it: the
    /// whole token would be reported as the flag, credential included.
    @Test(arguments: [
        ("curl -uadmin:s3cr3t https://example.com", "-u with a value attached"),
        ("curl -uadmins3cr3t https://example.com", "-u with a value attached"),
        ("curl -HAuthorization:Bearer_s3cr3t https://example.com", "-H with a value attached"),
        ("curl -xhttp://u:s3cr3t@proxy.example.com:3128 https://example.com", "-x with a value attached"),
        ("curl -xhttp://u:s3cr3t＠proxy.example.com:3128 https://example.com", "-x with a value attached"),
        ("curl --user=admin:s3cr3t https://example.com", "--user with a value attached"),
        ("curl --user:admin:s3cr3t https://example.com", "--user with a value attached"),
        ("curl --header=Authorization:Bearer_s3cr3t https://example.com", "--header with a value attached"),
        ("curl -sSuadmin:s3cr3t https://example.com", "-u with a value attached"),
        ("curl -vLHAuthorization:s3cr3t https://example.com", "-H with a value attached"),
        ("curl --not-a-flag https://example.com", "--not-a-flag"),
        ("curl -sSL https://example.com", "-sSL"),
        ("curl -Z https://example.com", "-Z"),
    ])
    func aValueAttachedToItsFlag_isNeverReported(_ command: String, _ token: String) async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand(command)
        }

        #expect(error?.context == .unsupportedFlag)
        #expect(error?.token == token)
        #expect(error?.description.contains("s3cr3t") == false)
    }

    @Test
    func theDescriptionCallsAFlagAFlagAndAnythingElseAnArgument() async {
        let flag = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand("curl -x https://proxy.example.com https://example.com")
        }

        let second = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand("curl https://a.example https://b.example")
        }

        #expect(flag?.description == "Unsupported curl flag: -x https://")
        #expect(second?.description == "Unsupported curl argument: second URL")
    }

    @Test
    func resolveErrorNamesTheFlagAndNeverTheValue() async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand("curl --resolve s3cr3t https://example.com")
        }

        #expect(error?.token == "--resolve")
    }

    @Test(arguments: [
        "curl -H 'Authorization: Bearer s3cr3t https://example.com",
        "curl -H \"Authorization: Bearer s3cr3t https://example.com",
        "curl -H $'Authorization: Bearer s3cr3t https://example.com",
    ])
    func unterminatedQuoteDoesNotKeepTheTextAfterIt(_ command: String) async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand(command)
        }

        #expect(error?.context == .unterminatedQuote)
        #expect(error?.token == nil)
        #expect(error?.description.contains("s3cr3t") == false)
    }

    @Test(arguments: [
        "http://example.com/a",
        "https://example.com:8443/a?b=1",
        "HTTPS://Example.com/a",
        "Http://example.com",
        "http://[::1]:8080/a",
    ])
    func urlWithAnHTTPSchemeIsAccepted(_ url: String) async throws {
        let configuration = try await CURLCommandParser.parseCommand("curl '\(url)'", allowing: []).requestConfiguration

        #expect(configuration.url == url)
    }

    // MARK: - Unsupported flags

    @Test
    func unsupportedFlagThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -b /path/to/cookies.txt https://example.com")
        }

        do {
            _ = try await CURLCommandParser.parse("curl -b /path/to/cookies.txt https://example.com")
            Issue.record("Not expecting success")
        } catch let error as CURLParsingError {
            #expect(error.context == .unsupportedFlag)
            #expect(error.token == "-b")
        }
    }

    /// curl reads `@file` after `-d` and `--data-binary` (and `<file` after `-F name=`). Sending the
    /// literal text instead would be a request the pasted command never makes, so these throw;
    /// `--data-raw` is the one data flag that keeps `@` as text.
    @Test(arguments: [
        "curl -d @payload.json https://example.com",
        "curl --data @payload.json https://example.com",
        "curl --data-binary @payload.json https://example.com",
        "curl -d @- https://example.com",
        "curl -F 'a=<payload.txt' https://example.com",
    ])
    func flagsThatReadAFileWhoseContentWouldBeLostThrow(_ command: String) async throws {
        do {
            _ = try await CURLCommandParser.parse(command)
            Issue.record("Not expecting success")
        } catch let error as CURLParsingError {
            #expect(error.context == .unsupportedFlag)
        }
    }

    @Test
    func dataRawKeepsAnAtSignAsText() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl --data-raw @payload.json https://example.com"
        )

        // Then
        #expect(try await bodyString(configuration) == "@payload.json")
    }

    @Test
    func dataWithAnAtSignInTheMiddleIsText() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -d 'user=a@b.com' https://example.com"
        )

        // Then
        #expect(try await bodyString(configuration) == "user=a@b.com")
    }

    @Test
    func headerWithoutAValueRemovesTheHeader() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -H 'X-Foo: 1' -H 'X-Foo:' -H 'X-Bar: 2' https://example.com"
        )

        // Then
        #expect(configuration.headers["X-Foo"] == nil)
        #expect(configuration.headers["X-Bar"] == ["2"])
    }

    @Test
    func contentTypeWithoutAValueIsNotReplacedByTheFormURLEncodedDefault() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -H 'Content-Type:' -d 'a=1' https://example.com"
        )

        // Then
        #expect(configuration.headers["Content-Type"] == nil)
    }

    // MARK: - Session-level flags (-L, -k, -x, --resolve, --compressed, --cacert, --cert/-E, --key)

    @Test
    func noSessionLevelFlagsMeansNoSessionConfigurationEdit() async throws {
        // Given / When
        let command = try await CURLCommandParser.parseCommand("curl https://example.com")

        // Then: a command using only the request-level subset must not touch
        // `Make.sessionConfiguration` in any way, same as before these flags existed.
        #expect(command.sessionConfigurationEdit == nil)
    }

    @Test
    func withoutLocationFlagRedirectsAreExplicitlyDisallowed() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl -k https://example.com")

        // When: any session-level flag (here just `-k`) makes the edit apply curl's own
        // default for redirects too, not just leave this package's own (opposite) default in
        // place.
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.redirectConfiguration == .disallow)
    }

    @Test
    func locationFlagFollowsRedirectsUpToFiftyByDefault() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl -L https://example.com")

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.redirectConfiguration == .follow(max: 50, allowCycles: false))
    }

    @Test
    func locationFlagWithMaxRedirsUsesThatCount() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl -L --max-redirs 3 https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.redirectConfiguration == .follow(max: 3, allowCycles: false))
    }

    @Test
    func maxRedirsOfMinusOneFollowsWithoutLimit() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl -L --max-redirs -1 https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.redirectConfiguration == .follow(max: .max, allowCycles: false))
    }

    @Test
    func maxRedirsBelowMinusOneThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -L --max-redirs -2 https://example.com")
        }
    }

    @Test
    func insecureFlagDisablesCertificateVerification() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl -k https://example.com")

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then: `.some(.none)`, not plain `.none`. The field is `CertificateVerification?`,
        // and `CertificateVerification` itself has a `.none` case, so unqualified `.none` here
        // would be inferred as `Optional.none` (nil) and pass vacuously whether or not the
        // production code actually set anything, exactly the bug this test exists to catch.
        #expect(sessionConfiguration.secureConnection?.certificateVerification == .some(.none))
    }

    @Test
    func cacertFlagSetsTrustRoots() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl --cacert /path/to/ca.pem https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.secureConnection?.trustRoots == .file("/path/to/ca.pem"))
    }

    @Test
    func certAndKeyFlagsSetClientIdentity() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl --cert /path/to/client.pem --key /path/to/client.key https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.secureConnection?.certificateChain == .file("/path/to/client.pem"))
        #expect(
            sessionConfiguration.secureConnection?.privateKey
                == .privateKey(Internals.PrivateKey("/path/to/client.key", format: .pem))
        )
    }

    @Test
    func shortFormCertFlagIsAcceptedAsAnAliasForCert() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl -E /path/to/client.pem https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.secureConnection?.certificateChain == .file("/path/to/client.pem"))
    }

    @Test
    func proxyFlagWithSchemeCredentialsAndPort() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl -x http://john:secret@proxy.example.com:8080 https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        let proxy = try #require(sessionConfiguration.proxy)
        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.port == 8080)
        #expect(proxy.connectionProtocol == .http)
        #expect(proxy.authorization == .basic(username: "john", password: "secret"))
    }

    @Test
    func proxyFlagWithSocksSchemeAndNoPortDefaultsTo1080() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl -x socks5://proxy.example.com https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        let proxy = try #require(sessionConfiguration.proxy)
        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.port == 1080)
        #expect(proxy.connectionProtocol == .socks)
        #expect(proxy.authorization == nil)
    }

    // MARK: - SOCKS5 credentials

    private func proxy(_ command: String) async throws -> Internals.Proxy {
        let parsed = try await CURLCommandParser.parseCommand(command)

        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(parsed.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        return try #require(sessionConfiguration.proxy)
    }

    // MARK: - The proxy URL

    @Test(arguments: [
        ("http://proxy.example.com:8080/", "proxy.example.com", 8_080),
        ("http://proxy.example.com:8080/path?x=1#y", "proxy.example.com", 8_080),
        ("http://proxy.example.com/", "proxy.example.com", 1_080),
        ("proxy.example.com:8080/", "proxy.example.com", 8_080),
        ("http://proxy.example.com:", "proxy.example.com", 1_080),
        ("http://[::1]:8080", "::1", 8_080),
        ("http://[::1]", "::1", 1_080),
        ("http://[2001:db8::1]:3128/", "2001:db8::1", 3_128),
        ("socks5://[::1]:1081", "::1", 1_081),
        ("[::1]:8080", "::1", 8_080),
        ("http://[fe80::1%25en0]:3128", "fe80::1%en0", 3_128),
    ])
    func proxyURL_dropsThePathAndTheBracketsOfAnIPv6Host(_ value: String, _ host: String, _ port: Int) async throws {
        let proxy = try await proxy("curl -x '\(value)' https://example.com")

        #expect(proxy.host == host)
        #expect(proxy.port == port)
    }

    @Test(arguments: [
        "http://",
        "http://:8080",
        "http://[::1",
        "http://[::1]x",
        "http://::1",
        "http://proxy.example.com:99999",
        "http://proxy.example.com:80a",
        "http://proxy.example.com:-1",
        "http://proxy.example.com:+80",
        "://proxy.example.com",
        "https:/proxy.example.com",
        "user@s3cr3t://proxy.example.com:3128",
        "1http://proxy.example.com",
        "",
    ])
    func proxyURL_thatIsNotAHostAndAPort_isMalformed(_ value: String) async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand("curl -x '\(value)' https://example.com")
        }

        #expect(error?.context == .malformedArgument)
        #expect(error?.token == "-x")
    }

    /// curl opens TLS to an `https://` proxy. Here the proxy is spoken to in plaintext, so
    /// `CONNECT` and the credentials would go to a port that expects a handshake.
    @Test(arguments: [
        ("curl -x https://proxy.example.com:443 https://example.com", "-x https://"),
        ("curl --proxy HTTPS://john:s3cr3t@proxy.example.com https://example.com", "--proxy https://"),
        ("curl -x ftp://proxy.example.com:21 https://example.com", "-x ftp://"),
        ("curl -x quic://u:s3cr3t@proxy.example.com https://example.com", "-x quic://"),
        ("curl -x https:// https://example.com", "-x https://"),
        ("curl -x https://proxy.example.com:99999 https://example.com", "-x https://"),
    ])
    func proxyURL_withAnUnsupportedScheme_isRefusedWithoutTheCredentials(_ command: String, _ token: String) async {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parseCommand(command)
        }

        #expect(error?.context == .unsupportedFlag)
        #expect(error?.token == token)
        #expect(error?.description.contains("s3cr3t") == false)
    }

    /// The same text is read the same way as by the environment resolver, which shares the reader.
    @Test(arguments: [
        ("http://user:a:b%41@proxy.example.com:3128", "user", "a:bA"),
        ("http://us%40er:p%40ss:w@proxy.example.com:3128", "us@er", "p@ss:w"),
        ("http://user:p@ss@proxy.example.com:3128", "user", "p@ss"),
        ("http://user:50%25 off@proxy.example.com:3128", "user", "50% off"),
    ])
    func proxyURL_decodesThePasswordOnceWhateverItContains(
        _ value: String,
        _ user: String,
        _ password: String
    ) async throws {
        let proxy = try await proxy("curl -x '\(value)' https://example.com")

        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.authorization == .basic(username: user, password: password))
    }

    @Test
    func socksProxyURLCredentialsAreSOCKSCredentials() async throws {
        let proxy = try await proxy("curl -x socks5://john:secret@proxy.example.com:1081 https://example.com")

        #expect(proxy.connectionProtocol == .socks)
        #expect(proxy.port == 1081)
        #expect(proxy.authorization == .socks(username: "john", password: "secret"))
    }

    @Test
    func socksProxyURLCredentialsArePercentDecoded() async throws {
        let proxy = try await proxy("curl -x socks5h://us%40er:p%3Ass%C3%A9%25@proxy.example.com https://example.com")

        #expect(proxy.authorization == .socks(username: "us@er", password: "p:ssé%"))
    }

    @Test
    func socksProxyURLWithEmptyPasswordHasAnEmptyPassword() async throws {
        let colon = try await proxy("curl -x socks5://john:@proxy.example.com https://example.com")
        let bare = try await proxy("curl -x socks5://john@proxy.example.com https://example.com")

        #expect(colon.authorization == .socks(username: "john", password: ""))
        #expect(bare.authorization == .socks(username: "john", password: ""))
    }

    @Test
    func httpProxyURLCredentialsArePercentDecoded() async throws {
        let proxy = try await proxy("curl -x http://us%40er:p%3Ass%C3%A9%25@proxy.example.com https://example.com")

        #expect(proxy.authorization == .basic(username: "us@er", password: "p:ssé%"))
    }

    @Test
    func httpProxyURLWithoutAPasswordHasAnEmptyPassword() async throws {
        let colon = try await proxy("curl -x http://us%40er:@proxy.example.com https://example.com")
        let bare = try await proxy("curl -x http://us%40er@proxy.example.com https://example.com")
        let schemeless = try await proxy("curl -x user@proxy.example.com https://example.com")

        #expect(colon.authorization == .basic(username: "us@er", password: ""))
        #expect(bare.authorization == .basic(username: "us@er", password: ""))
        #expect(schemeless.authorization == .basic(username: "user", password: ""))
    }

    @Test(arguments: [
        "curl -x http://john:%zzsecret@proxy.example.com https://example.com",
        "curl -x http://john:%FFsecret@proxy.example.com https://example.com",
        "curl -x http://%FFjohn:secret@proxy.example.com https://example.com",
    ])
    func invalidHTTPProxyURLCredentialsThrowWithoutTheSecret(_ command: String) async throws {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse(command)
        }

        #expect(error?.context == .malformedArgument)
        #expect(error?.token == "-x")
    }

    @Test
    func socks5FlagNamesASOCKSProxy() async throws {
        let proxy = try await proxy("curl --socks5 proxy.example.com:1090 https://example.com")

        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.port == 1090)
        #expect(proxy.connectionProtocol == .socks)
        #expect(proxy.authorization == nil)
    }

    @Test
    func socks5HostnameFlagWithoutPortDefaultsTo1080() async throws {
        let proxy = try await proxy("curl --socks5-hostname proxy.example.com https://example.com")

        #expect(proxy.port == 1080)
        #expect(proxy.connectionProtocol == .socks)
    }

    @Test
    func proxyUserFlagGivesTheSOCKSCredentialsAsWritten() async throws {
        let proxy = try await proxy("curl --socks5 proxy.example.com -U 'us%40er:p:ss' https://example.com")

        // Not percent-decoded (curl decodes only what is inside a URL), and the password is
        // everything after the first colon.
        #expect(proxy.authorization == .socks(username: "us%40er", password: "p:ss"))
    }

    @Test
    func proxyUserFlagBeforeTheProxyAndWithAnEmptyPassword() async throws {
        let proxy = try await proxy("curl --proxy-user john: -x socks5://proxy.example.com https://example.com")

        #expect(proxy.authorization == .socks(username: "john", password: ""))
    }

    @Test
    func proxyUserFlagOnAnHTTPProxyIsBasicAuthorization() async throws {
        let proxy = try await proxy("curl -x http://proxy.example.com:8080 -U john:secret https://example.com")

        #expect(proxy.connectionProtocol == .http)
        #expect(proxy.authorization == .basic(username: "john", password: "secret"))
    }

    @Test
    func credentialsInTheProxyURLWinOverProxyUser() async throws {
        let proxy = try await proxy("curl -x socks5://url:one@proxy.example.com -U flag:two https://example.com")

        #expect(proxy.authorization == .socks(username: "url", password: "one"))
    }

    @Test
    func proxyUserFlagWithoutAProxyThrows() async throws {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -U john:secret https://example.com")
        }

        #expect(error?.context == .unsupportedFlag)
        #expect(error?.token == "-U")
    }

    @Test(arguments: [
        "curl --socks5 proxy.example.com -U john https://example.com",
        "curl --socks5 proxy.example.com -U :secret https://example.com",
        "curl -x socks5://:secret@proxy.example.com https://example.com",
        "curl -x socks5://john:%zz@proxy.example.com https://example.com",
    ])
    func invalidSOCKSCredentialsThrowWithoutTheSecret(_ command: String) async throws {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse(command)
        }

        #expect(error?.context == .malformedArgument)
        #expect(error?.token?.contains("secret") == false)
        #expect(error?.token?.contains("%zz") == false)
    }

    @Test
    func socksCredentialsOver255BytesThrow() async throws {
        let password = String(repeating: "p", count: 256)

        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --socks5 proxy.example.com -U john:\(password) https://example.com")
        }

        #expect(error?.context == .malformedArgument)
        #expect(error?.token == "-U")
    }

    @Test(arguments: [
        ("curl -x socks5://user:secret@proxy.example.com:99999 https://example.com", "-x"),
        ("curl --proxy socks5://user:secret@proxy.example.com:99999 https://example.com", "--proxy"),
        ("curl -x socks5://user:secret@ https://example.com", "-x"),
        ("curl --socks5 user:secret@host:70000 https://example.com", "--socks5"),
        ("curl --socks5-hostname user:secret@host:70000 https://example.com", "--socks5-hostname"),
        ("curl -x http://user:secret@proxy.example.com:99999 https://example.com", "-x"),
        ("curl -x http://user:secret@ https://example.com", "-x"),
        ("curl --socks5 socks5h://user:secret@host https://example.com", "--socks5"),
        ("curl -x socks5://user:%FFsecret@host https://example.com", "-x"),
        ("curl --proxy socks5://user:%00secret@host https://example.com", "--proxy"),
        ("curl --socks5 host -U user https://example.com", "-U"),
        ("curl --socks5 host --proxy-user :secret https://example.com", "--proxy-user"),
        ("curl --socks5 host -U user:\(String(repeating: "secret", count: 50)) https://example.com", "-U"),
    ])
    func aMalformedProxyThrowsNamingTheFlagAndNeverTheCredentials(_ command: String, _ flag: String) async throws {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse(command)
        }

        #expect(error?.context == .malformedArgument)
        #expect(error?.token == flag)
        #expect(error?.description.contains("secret") == false)
    }

    @Test
    func socksProxyURLCredentialsWithANULAreRejected() async throws {
        for command in [
            "curl -x socks5://user:%00@proxy.example.com https://example.com",
            "curl -x socks5://%00:pass@proxy.example.com https://example.com",
        ] {
            let error = await #expect(throws: CURLParsingError.self) {
                try await CURLCommandParser.parse(command)
            }

            #expect(error?.context == .malformedArgument)
            #expect(error?.token == "-x")
        }
    }

    @Test
    func proxyUserFlagWithANULIsRejected() async throws {
        let error = await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --socks5 host -U 'user:pa\u{0}ss' https://example.com")
        }

        #expect(error?.token == "-U")
    }

    @Test
    func socks5FlagTakesCredentialsInFrontOfTheHost() async throws {
        let proxy = try await proxy("curl --socks5 user:pass@proxy.example.com:1090 https://example.com")

        #expect(proxy.host == "proxy.example.com")
        #expect(proxy.port == 1090)
        #expect(proxy.authorization == .socks(username: "user", password: "pass"))
    }

    /// The brackets of an IPv6 literal write the address and are not part of the host that is
    /// resolved and connected to.
    @Test
    func socksProxyURLWithAnIPv6HostDropsTheBrackets() async throws {
        let proxy = try await proxy("curl -x socks5://u:p@[::1]:1080 https://example.com")

        #expect(proxy.host == "::1")
        #expect(proxy.port == 1080)
        #expect(proxy.authorization == .socks(username: "u", password: "p"))
    }

    @Test
    func resolveFlagOverridesDNSForTheGivenHost() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand(
            "curl --resolve example.com:443:127.0.0.1 https://example.com"
        )

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then: the port is validated but not carried into `dnsOverride`, which has no port
        // dimension.
        #expect(sessionConfiguration.dnsOverride == ["example.com": "127.0.0.1"])
    }

    /// curl writes the address of `--resolve` for IPv6 in brackets, and a host name any way it likes.
    @Test(arguments: [
        ("example.com:443:[::1]", "example.com", "::1"),
        ("example.com:443:::1", "example.com", "::1"),
        ("Example.COM:443:127.0.0.1", "example.com", "127.0.0.1"),
        ("example.com.:443:127.0.0.1", "example.com", "127.0.0.1"),
    ])
    func resolveFlagIsTakenInTheSpellingTheOverrideTableUses(
        _ value: String,
        _ host: String,
        _ address: String
    )
        async throws
    {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl --resolve \(value) https://example.com")

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.dnsOverride == [host: address])
    }

    /// A port is not part of an address: it would be taken as a host name that does not exist.
    @Test(arguments: [
        "example.com:443:127.0.0.1:8080",
        "example.com:443:[::1]:8080",
        "example.com:443:backend.test:8080",
    ])
    func resolveFlagWithAPortInTheAddressThrows(_ value: String) async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --resolve \(value) https://example.com")
        }
    }

    @Test(arguments: [
        "curl -x http://proxy.example.com:99999 https://example.com",
        "curl -x http://proxy.example.com:-1 https://example.com",
        "curl --resolve example.com:99999:127.0.0.1 https://example.com",
        "curl --resolve example.com:-1:127.0.0.1 https://example.com",
    ])
    func aPortOutsideTheValidRangeThrows(_ command: String) async throws {
        do {
            _ = try await CURLCommandParser.parseCommand(command)
            Issue.record("Not expecting success")
        } catch let error as CURLParsingError {
            #expect(error.context == .malformedArgument)
        }
    }

    @Test
    func malformedResolveFlagThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --resolve example.com https://example.com")
        }
    }

    @Test
    func withoutCompressedFlagDecompressionIsExplicitlyDisabled() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl -k https://example.com")

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(sessionConfiguration.decompression == .disabled)
    }

    @Test
    func compressedFlagEnablesUnboundedDecompression() async throws {
        // Given
        let command = try await CURLCommandParser.parseCommand("curl --compressed https://example.com")

        // When
        var sessionConfiguration = Internals.Session.Configuration()
        let edit = try #require(command.sessionConfigurationEdit)
        edit(&sessionConfiguration)

        // Then
        #expect(
            sessionConfiguration.decompression
                == .enabled(
                    algorithms: [
                        InternalsDecompressionAlgorithmAdapter(algorithm: GzipAlgorithm()),
                        InternalsDecompressionAlgorithmAdapter(algorithm: DeflateAlgorithm()),
                    ],
                    limit: .none
                )
        )
    }

    // MARK: - No-op CLI-output-only flags

    @Test
    func silentAndVerboseFlagsAreIgnored() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -s -S -v -i -# https://example.com"
        )

        // Then
        #expect(configuration.url == "https://example.com")
    }

    @Test
    func longFormNoOpFlagsAreIgnored() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl --silent --show-error --verbose --include --progress-bar https://example.com"
        )

        // Then
        #expect(configuration.url == "https://example.com")
    }

    @Test
    func outputAndWriteOutFlagsConsumeTheirArgumentWithoutAffectingTheRequest() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            "curl -o response.json -w '%{http_code}' https://example.com"
        )

        // Then: their arguments must not be mistaken for the URL or throw as unsupported.
        #expect(configuration.url == "https://example.com")
    }

    @Test
    func secondBareURLIsRejected() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl https://example.com https://example.org")
        }
    }

    @Test
    func repeatedURLFlagIsRejected() async throws {
        // Given / When / Then: a repeated `--url` is rejected, consistent with a second bare URL,
        // instead of silently overwriting the previous `url`/`--url`.
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl --url https://example.com --url https://example.org")
        }

        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl https://example.com --url https://example.org")
        }
    }

    // MARK: - Quoting

    @Test
    func singleQuotesArePreservedLiterally() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl -d 'a "quoted" value' https://example.com"#
        )

        // Then
        #expect(try await bodyString(configuration) == #"a "quoted" value"#)
    }

    @Test
    func doubleQuotesInterpretEscapes() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl -d "a \"quoted\" value" https://example.com"#
        )

        // Then
        #expect(try await bodyString(configuration) == #"a "quoted" value"#)
    }

    @Test
    func ansiCQuotingInterpretsEscapeSequences() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            #"curl -d $'line1\nline2' https://example.com"#
        )

        // Then
        #expect(try await bodyString(configuration) == "line1\nline2")
    }

    @Test
    func lineContinuationsAreJoined() async throws {
        // Given / When
        let configuration = try await CURLCommandParser.parse(
            """
            curl -X POST https://example.com \\
                -H 'Accept: application/json' \\
                -d 'a=1'
            """
        )

        // Then
        #expect(configuration.method == "POST")
        #expect(configuration.headers["Accept"] == ["application/json"])
        #expect(try await bodyString(configuration) == "a=1")
    }

    @Test
    func unterminatedQuoteThrows() async throws {
        // Given / When / Then
        await #expect(throws: CURLParsingError.self) {
            try await CURLCommandParser.parse("curl -d 'unterminated https://example.com")
        }
    }
}

// MARK: - Helpers

extension CURLCommandParserTests {

    private func drain(_ body: RequestBody) async throws -> Data {
        var data = Data()

        for try await chunk in body {
            data.append(chunk)
        }

        return data
    }

    private func bodyString(_ configuration: RequestConfiguration) async throws -> String {
        let body = try #require(configuration.body)
        return String(decoding: try await drain(body), as: UTF8.self)
    }
}
