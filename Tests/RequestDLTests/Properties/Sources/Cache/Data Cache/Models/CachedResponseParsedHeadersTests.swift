//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import struct Foundation.Data
import struct Foundation.Date
import struct Foundation.UUID
#endif

/// A stored response's headers are parsed once and shared, where every question about an entry
/// parsed them again. What the parsed value is, and what a `CachedResponse` is, did not change.
struct CachedResponseParsedHeadersTests {

    /// The names of the keys of a JSON object, whatever they hold.
    private struct Keys: Decodable {

        struct Name: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        let names: Set<String>

        init(from decoder: Decoder) throws {
            names = Set(try decoder.container(keyedBy: Name.self).allKeys.map(\.stringValue))
        }
    }

    private static let tables: [[(String, String)]] = [
        [],
        [("Cache-Control", "max-age=60")],
        [("Cache-Control", "public"), ("cache-control", " max-age=60 "), ("CACHE-CONTROL", "no-cache")],
        [("ETag", "\"abc\""), ("Last-Modified", "Sun, 06 Nov 1994 08:49:37 GMT"), ("Vary", "Accept, Accept-Encoding")],
        [("Set-Cookie", "a=b"), ("Set-Cookie", "c=d"), ("X-Empty", "")],
        [("  Padded-Name  ", "\t value \t"), ("Content-Length", "12")],
        [("", "no name"), ("Age", "10"), ("Age", "20")],
    ]

    private func head(_ headers: [(String, String)]) -> Internals.ResponseHead {
        .init(
            url: "https://localhost/a",
            status: .init(code: 200, reason: "Ok"),
            version: .init(minor: 1, major: 1),
            headers: headers.map { .init(name: $0.0, value: $0.1) },
            isKeepAlive: true
        )
    }

    /// What the cache did before: a new `HTTPHeaders` for each question.
    private func oracle(_ head: Internals.ResponseHead) -> RequestDL.HTTPHeaders {
        RequestDL.HTTPHeaders(head.headers.map { ($0.name, $0.value) })
    }

    @Test(arguments: 0..<7)
    func headers_equalWhatEachQuestionParsedBefore(_ index: Int) {
        // Given
        let head = head(Self.tables[index])
        let cachedResponse = CachedResponse(response: head, policy: .all)

        // Then
        #expect(cachedResponse.headers == oracle(head))
        #expect(Array(cachedResponse.headers).map(\.name) == Array(oracle(head)).map(\.name))
        #expect(Array(cachedResponse.headers).map(\.value) == Array(oracle(head)).map(\.value))
    }

    @Test(arguments: 0..<7)
    func headers_whenAskedManyTimes_areParsedOnce(_ index: Int) {
        // Given
        let cachedResponse = CachedResponse(response: head(Self.tables[index]), policy: .all)
        let copy = cachedResponse

        // When
        for _ in 0..<5 {
            _ = cachedResponse.headers
            _ = copy.headers
        }

        // Then
        #expect(cachedResponse.headersParseCount == 1)
        #expect(copy.headersParseCount == 1)
    }

    @Test
    func headers_notAskedFor_areNeverParsed() {
        let cachedResponse = CachedResponse(response: head(Self.tables[1]), policy: .all)

        #expect(cachedResponse.headersParseCount == 0)
    }

    @Test(arguments: 0..<7)
    func cachedData_response_equalsTheHeadParsedFromScratch(_ index: Int) async {
        // Given
        let head = head(Self.tables[index])
        let cachedData = await CachedData(
            cachedResponse: .init(response: head, policy: .all),
            buffer: Internals.DataBuffer(Data())
        )

        // Then
        #expect(cachedData.response == ResponseHead(head))
        #expect(cachedData.response == cachedData.response)
        #expect(cachedData.cachedResponse.headersParseCount == 1)
    }

    @Test
    func equalityAndHash_doNotDependOnWhetherHeadersWereParsed() {
        // Given
        let date = Date()
        let id = UUID()
        let parsed = CachedResponse(response: head(Self.tables[3]), policy: .all, date: date, entryID: id)
        let untouched = CachedResponse(response: head(Self.tables[3]), policy: .all, date: date, entryID: id)

        // When
        _ = parsed.headers

        // Then
        #expect(parsed == untouched)
        #expect(parsed.hashValue == untouched.hashValue)
        #expect(parsed.isSameEntry(as: untouched))
    }

    @Test
    func encoding_hasTheFieldsItAlwaysHad() throws {
        // Given
        let cachedResponse = CachedResponse(
            response: head(Self.tables[2]),
            policy: .all,
            varyRequestHeaders: ["accept": "*/*"],
            entryID: UUID()
        )
        _ = cachedResponse.headers

        // When
        let data = try JSONEncoder().encode(cachedResponse)
        let keys = try JSONDecoder().decode(Keys.self, from: data).names
        let decoded = try JSONDecoder().decode(CachedResponse.self, from: data)

        // Then
        #expect(keys == ["response", "policy", "date", "varyRequestHeaders", "entryID"])
        #expect(decoded == cachedResponse)
        #expect(decoded.headers == cachedResponse.headers)
        #expect(decoded.headersParseCount == 1)
    }

    /// The memory tier hands out copies of one stored value, so every hit shares its parse.
    @Test
    func memoryTier_parsesTheHeadersOnceForAnyNumberOfHits() async throws {
        // Given
        let cache = DataCache(suiteName: "parsed-headers-\(UUID().uuidString)")
        cache.memoryCapacity = 4 * 1_024 * 1_024

        let data = await CachedData(
            response: ResponseHead(
                url: nil,
                status: .init(code: 200, reason: "Ok"),
                version: .init(minor: 1, major: 1),
                headers: HTTPHeaders([("Cache-Control", "max-age=60"), ("ETag", "\"x\"")]),
                isKeepAlive: true
            ),
            policy: .memory,
            data: Data("body".utf8)
        )

        await cache.setCachedData(data, forKey: "key")

        // When
        var counts: [Int] = []

        for _ in 0..<4 {
            let hit = try #require(await cache.getCachedData(forKey: "key", policy: .memory))
            _ = hit.cachedResponse.headers
            _ = hit.response
            counts.append(hit.cachedResponse.headersParseCount)
        }

        // Then
        #expect(counts == [1, 1, 1, 1])

        await cache.removeAll()
    }
}
