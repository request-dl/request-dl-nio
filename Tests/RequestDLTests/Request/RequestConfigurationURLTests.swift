//
// See LICENSE for this package's licensing information.
//

import RequestDLTestSupport
import Testing

@testable import RequestDL
@testable import RequestDLInternals

/// `RequestConfiguration.url` after the trimming was rewritten (4.6.2) against the code that was
/// there before, which is rebuilt here from `LegacyTrimming`.
struct RequestConfigurationURLTests {

    /// The `url` getter as it was: the same steps, with the old trimming.
    private func legacyURL(
        baseURL: String,
        pathComponents: [String],
        queries: [QueryItem]
    ) -> String {
        let cleanBaseURL = LegacyTrimming.trimmingURLBoundaryCharacters(baseURL)

        let trimmed = pathComponents.map { component in
            LegacyTrimming.trimming(component) { $0.isWhitespace || $0 == "/" }
        }

        let encoded = trimmed.filter { !$0.isEmpty }.map { $0.addingPercentEncodingForURLPath() }
        var cleaned = encoded

        if let last = pathComponents.last, last.hasSuffix("/"), !cleaned.isEmpty {
            cleaned[cleaned.count - 1] += "/"
        }

        let path = cleaned.joined(separator: "/")
        let query = queries.joined()
        let queryPart = query.isEmpty ? "" : "?\(query)"

        return path.isEmpty ? cleanBaseURL + queryPart : "\(cleanBaseURL)/\(path)\(queryPart)"
    }

    private func scalars(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    private let baseURLs: [String] = [
        "", " ", "/", "https://example.com", "https://example.com/", " https://example.com// ",
        "\thttps://example.com/\n", "http://[::1]", "http://[::1]:8080/", " http://[2001:db8::1]/ ",
        "\u{00A0}https://example.com/\u{00A0}", "https://example.com/\u{2028}", "https://exämple.com/",
        "https://example.com/a b/", "https://user:pass@example.com:8443/base/",
        "http://localhost:3000", "HTTPS://EXAMPLE.COM/\r\n", "https://example.com/\u{0301}",
    ]

    private let pathCases: [[String]] = [
        [], [""], ["a"], ["/a/"], ["a/"], ["a", "b/"], ["a/", "/b/", "", "c"], ["a", ""],
        [" a "], ["a b"], ["%2F"], ["a%2fb", "%25"], ["é", "日本"], ["a\r\nb"], ["\u{00A0}a\u{00A0}"],
        ["/"], ["//"], [" / "], ["a", "/"], ["a", "b", "c/"], ["files/", "abc/"],
        ["a\u{0301}/"],
    ]

    private let queryCases: [[QueryItem]] = [
        [],
        [QueryItem(name: "a", value: "b")],
        [QueryItem(name: "a", value: "b"), QueryItem(name: "flag")],
    ]

    @Test
    func url_matchesTheOldImplementationOverTheTable() {
        for baseURL in baseURLs {
            for pathComponents in pathCases {
                for queries in queryCases {
                    var configuration = RequestConfiguration()
                    configuration.baseURL = baseURL
                    configuration.pathComponents = pathComponents
                    configuration.queries = queries

                    let expected = legacyURL(baseURL: baseURL, pathComponents: pathComponents, queries: queries)

                    #expect(
                        scalars(configuration.url) == scalars(expected),
                        "base \(baseURL.debugDescription), path \(pathComponents), query \(queries.count) items"
                    )
                }
            }
        }
    }

    @Test
    func url_ofAnIPv6LiteralBaseURL_keepsTheBracketsWithAndWithoutAPath() {
        var configuration = RequestConfiguration()
        configuration.baseURL = "http://[::1]"
        #expect(configuration.url == "http://[::1]")

        configuration.baseURL = " http://[::1]:8080/ "
        configuration.pathComponents = ["a", "b"]
        #expect(configuration.url == "http://[::1]:8080/a/b")
    }

    @Test
    func url_keepsATrailingSlashOnTheLastPathComponentOnly() {
        var configuration = RequestConfiguration()
        configuration.baseURL = "https://example.com/"
        configuration.pathComponents = ["a/", "b/"]
        #expect(configuration.url == "https://example.com/a/b/")

        configuration.pathComponents = ["a/", "b"]
        #expect(configuration.url == "https://example.com/a/b")
    }

    @Test
    func url_ofAnEmptyAndAnAllTrimmedBaseURL_isEmpty() {
        var configuration = RequestConfiguration()
        #expect(configuration.url == "")

        configuration.baseURL = " /\t/ "
        #expect(configuration.url == "")
    }

    @Test
    func trimmingURLBoundaryCharacters_matchesTheOldImplementationOverTheTable() {
        for text in baseURLs + LegacyTrimming.edgePieces {
            #expect(
                scalars(text.trimmingURLBoundaryCharacters())
                    == scalars(LegacyTrimming.trimmingURLBoundaryCharacters(text)),
                "input scalars \(scalars(text))"
            )
        }
    }
}
