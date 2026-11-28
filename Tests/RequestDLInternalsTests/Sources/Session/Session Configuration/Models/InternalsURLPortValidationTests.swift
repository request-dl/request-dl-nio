//
// See LICENSE for this package's licensing information.
//

import Testing

@testable import RequestDLInternals

struct InternalsURLPortValidationTests {

    @Test(arguments: [
        "http://127.0.0.1/",
        "http://127.0.0.1:0/",
        "http://127.0.0.1:80/x",
        "http://127.0.0.1:65535/",
        "http://127.0.0.1:065535/",
        "http://127.0.0.1:00000000000080/",
        "http://127.0.0.1:/",
        "http://[::1]/",
        "http://[::1]:8080/x?y=http://h:99999/",
        "http://user:secret@host:8080/",
        "http://user:99999@host/",
        "https://host#frag:99999",
        "https://host?q=:99999",
        "/relative/path:99999",
        "host:99999",
    ])
    func isValid_whenThePortFitsOrThereIsNone_accepts(url: String) {
        #expect(Internals.URLPortValidation.isValid(url: url))
        #expect(throws: Never.self) {
            try Internals.URLPortValidation.validate(url: url)
        }
    }

    /// `99999` and `65536` are what traps NIOCore's `in_port_t(port)`, for an IP host.
    @Test(arguments: [
        "http://127.0.0.1:99999/",
        "http://127.0.0.1:65536/",
        "http://localhost:99999/",
        "http://[::1]:65536/",
        "http://user:secret@127.0.0.1:99999/",
        "http://127.0.0.1:123456789012345678901234567890/",
        "http://127.0.0.1:8a/",
        "http://127.0.0.1:-1/",
        "http://127.0.0.1:+80/",
        "http://127.0.0.1:٨٠/",
    ])
    func isValid_whenThePortDoesNotFit_rejects(url: String) {
        #expect(!Internals.URLPortValidation.isValid(url: url))

        #expect(throws: Internals.InvalidURLPortError.self) {
            try Internals.URLPortValidation.validate(url: url)
        }
    }

    @Test(arguments: [
        ("127.0.0.1", true),
        ("127.0.0.1:8080", true),
        ("127.0.0.1:65535", true),
        ("127.0.0.1:65536", false),
        ("127.0.0.1:99999", false),
        ("[::1]", true),
        ("[::1]:443", true),
        ("[::1]:99999", false),
        ("::1", true),
    ])
    func isValid_hostAndPort(hostAndPort: String, expected: Bool) {
        #expect(Internals.URLPortValidation.isValid(hostAndPort: hostAndPort) == expected)
    }

    @Test(arguments: [(0, true), (80, true), (65535, true), (65536, false), (99999, false), (-1, false)])
    func isValid_port(port: Int, expected: Bool) {
        #expect(Internals.URLPortValidation.isValid(port: port) == expected)
    }

    @Test
    func description_doesNotCarryTheURL() {
        #expect(!"\(Internals.InvalidURLPortError())".contains("http"))
    }
}
