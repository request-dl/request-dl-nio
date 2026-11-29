//
// See LICENSE for this package's licensing information.
//

import Testing

@_spi(Private) @testable import RequestDL

struct IETFResumableUploadDialectTests {

    private typealias Fixtures = ResumableUploadDialectFixtures

    private let dialect = IETFResumableUploadDialect()

    @Test
    func requiresKnownLength_isFalse() {
        #expect(!dialect.requiresKnownLength)
    }

    // MARK: - Creation

    @Test
    func creation_isTheRequestThatWasWrittenWithoutItsBody() async {
        // Given
        let request = await Fixtures.request(method: "PUT")

        // When
        let creation = dialect.creation(for: request, length: nil)

        // Then: same method, same URL, and the headers that describe what is being created.
        #expect(creation.method == "PUT")
        #expect(creation.url == "https://example.com/files/report.bin?folder=a")
        #expect(creation.headers.first(name: "Content-Type") == "application/json")
        #expect(creation.headers.first(name: "Content-Encoding") == "gzip")
        #expect(creation.headers.first(name: "Upload-Complete") == "?0")
        #expect(creation.headers.first(name: "Upload-Length") == nil)
    }

    @Test
    func creation_whenLengthIsKnown_declaresIt() async {
        // When
        let creation = dialect.creation(for: await Fixtures.request(), length: 4_096)

        // Then
        #expect(creation.headers.first(name: "Upload-Length") == "4096")
    }

    // MARK: - Sending

    @Test
    func append_completesTheUploadWithThePartialUploadType() async {
        // When
        let append = dialect.append(to: Fixtures.resource, from: 10, like: await Fixtures.request())

        // Then
        #expect(append.headers.first(name: "Content-Type") == "application/partial-upload")
        #expect(append.headers.first(name: "Upload-Complete") == "?1")
        #expect(append.headers.first(name: "Upload-Offset") == "10")
    }

    /// What a client of the draft MUST send (appendix B): 9 is the one of revision 12.
    @Test
    func everyRequest_carriesTheInteropVersionOfTheRevision() async {
        // Given
        let request = await Fixtures.request(method: "PUT")

        // When
        let requests = [
            dialect.creation(for: request, length: nil),
            dialect.offsetQuery(for: Fixtures.resource, like: request),
            dialect.append(to: Fixtures.resource, from: 0, like: request),
            dialect.cancellation(of: Fixtures.resource, like: request),
        ].compactMap { $0 }

        // Then
        #expect(requests.count == 4)

        for configuration in requests {
            #expect(configuration.headers["Upload-Draft-Interop-Version"] == ["9"])
        }
    }

    @Test
    func aCallersOwnInteropVersion_isReplaced() async {
        // Given
        var request = await Fixtures.request(method: "PUT")
        request.headers.set(name: "Upload-Draft-Interop-Version", value: "6")

        // Then: the requests speak revision 12, whatever the request that was written says.
        #expect(dialect.creation(for: request, length: nil).headers["Upload-Draft-Interop-Version"] == ["9"])
        #expect(
            dialect.append(to: Fixtures.resource, from: 0, like: request).headers["Upload-Draft-Interop-Version"]
                == ["9"]
        )
    }

    // MARK: - What the server says

    @Test(arguments: [("?1", true), ("?0", false), ("1", false), ("", false)])
    func report_readsWhetherTheUploadIsComplete(_ value: String, _ expected: Bool) throws {
        // Given
        let head = Fixtures.head(204, [("Upload-Offset", "10"), ("Upload-Complete", value)])

        // Then
        #expect(try dialect.report(from: head).isComplete == expected)
    }

    /// Holding every byte is not being complete: the `PATCH` that says it is the last still has to be
    /// received, and a server that lost it, or failed before noting it, has to be sent it again.
    @Test(arguments: [("?1", true), ("?0", false), ("", false)])
    func isComplete_isWhatTheServerSays_whateverItHolds(_ value: String, _ expected: Bool) throws {
        // Given: the server holds all 10 bytes of a 10 byte body.
        let head = Fixtures.head(204, [("Upload-Offset", "10"), ("Upload-Length", "10"), ("Upload-Complete", value)])
        let report = try dialect.report(from: head)

        // Then
        #expect(dialect.isComplete(report, bodyLength: 10) == expected)
    }

    @Test
    func outcome_whenTheServerAnswersTheUploadRequest_isFinished() {
        for status: UInt in [200, 201, 204] {
            #expect(dialect.outcome(of: Fixtures.head(status), offset: 0, length: nil) == .finished)
        }
    }

    /// The server says the upload is complete: a failure that comes with it is what the application
    /// answered the request that completed it, and the draft says not to resume after it.
    @Test(arguments: [408, 425, 429, 500, 503] as [UInt])
    func outcome_whenAFailureSaysTheUploadIsComplete_isTheResponseOfTheUpload(_ status: UInt) {
        let complete = Fixtures.head(status, [("Upload-Complete", "?1")])
        let incomplete = Fixtures.head(status, [("Upload-Complete", "?0")])

        #expect(dialect.outcome(of: complete, offset: 0, length: 10) == .other)
        #expect(dialect.outcome(of: incomplete, offset: 0, length: 10) == .transient)
        #expect(dialect.outcome(of: Fixtures.head(status), offset: 0, length: 10) == .transient)
    }

    /// The draft requires `?0` on a `409` for an offset that disagrees, so a `409`, `404` or `410` that
    /// says `?1` is the answer of the application and not about the upload.
    @Test(arguments: [409, 404, 410] as [UInt])
    func outcome_whenAnAnswerAboutTheUploadSaysItIsComplete_isTheResponseOfTheUpload(_ status: UInt) {
        let complete = Fixtures.head(status, [("Upload-Complete", "?1"), ("Upload-Offset", "5")])
        let incomplete = Fixtures.head(status, [("Upload-Complete", "?0"), ("Upload-Offset", "5")])

        #expect(dialect.outcome(of: complete, offset: 0, length: 10) == .other)
        #expect(dialect.outcome(of: incomplete, offset: 0, length: 10) != .other)
    }

    /// A structured field: parameters of the item are not its value, and a field repeated in lines
    /// is not an item (RFC 8941, section 4.2), so it is ignored.
    @Test(
        arguments: [
            (["?1"], true),
            (["?0"], false),
            (["?1;x"], true),
            (["?1; a=1; b"], true),
            (["?0;x=?1"], false),
            ([" ?1 "], true),
            (["1"], nil),
            (["true"], nil),
            (["?1, ?0"], nil),
            (["?1", "?0"], nil),
            (["?0", "?1"], nil),
            (["?1", "?1"], nil),
            ([], nil),
        ] as [([String], Bool?)]
    )
    func boolean_readsAnItemAndNothingElse(_ lines: [String], _ expected: Bool?) {
        // Given
        var headers = HTTPHeaders()

        for line in lines {
            headers.add(name: "Upload-Complete", value: line)
        }

        // Then
        #expect(headers.boolean(for: "Upload-Complete") == expected)
    }

    @Test
    func outcome_whenTheOffsetDisagrees_isTheServersOffset() {
        // Given
        let head = Fixtures.head(409, [("Upload-Offset", "512")])

        // Then
        #expect(dialect.outcome(of: head, offset: 1_024, length: 2_048) == .conflict(offset: 512))
        #expect(dialect.outcome(of: Fixtures.head(409), offset: 1_024, length: 2_048) == .conflict(offset: nil))
    }

    @Test
    func completionResponse_isNone() {
        // The response to the request that completed the upload is the application's.
        #expect(dialect.completionResponse(from: Fixtures.head(204, [("Upload-Offset", "10")])) == nil)
    }
}
