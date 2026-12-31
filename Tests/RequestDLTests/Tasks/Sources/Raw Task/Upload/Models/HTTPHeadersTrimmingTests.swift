//
// See LICENSE for this package's licensing information.
//

import RequestDLTestSupport
import Testing

@testable import RequestDL

/// The value a header keeps after `set` and `add`, against the code before 4.6.2: CR and LF
/// scalars removed everywhere, then whitespace trimmed at both ends.
struct HTTPHeadersTrimmingTests {

    private func legacyValue(_ value: String) -> String {
        var stripped = String.UnicodeScalarView()

        for scalar in value.unicodeScalars where scalar != "\r" && scalar != "\n" {
            stripped.append(scalar)
        }

        return LegacyTrimming.trimming(String(stripped), where: \.isWhitespace)
    }

    private func scalars(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    private var values: [String] {
        var values: [String] = []

        for core in LegacyTrimming.cores {
            for front in LegacyTrimming.edgePieces {
                for back in LegacyTrimming.edgePieces {
                    values.append(front + core + back)
                }
            }
        }

        values += [
            "RequestDL/4.6.2 (macOS 15.0)", "  gzip, deflate  ", "Bearer abc.def.ghi\r\nX-Injected: 1",
            "\r\n", " \r\n ", "a\r\n b", "a\u{00A0}", String(repeating: " ", count: 40) + "x",
        ]

        return values
    }

    @Test
    func set_keepsWhatTheOldImplementationKept() {
        for value in values {
            var headers = HTTPHeaders()
            headers.set(name: "X-Test", value: value)

            #expect(
                scalars(headers.first(name: "X-Test") ?? "<none>") == scalars(legacyValue(value)),
                "input scalars \(scalars(value))"
            )
        }
    }

    @Test
    func add_keepsWhatTheOldImplementationKept() {
        for value in values {
            var headers = HTTPHeaders()
            headers.add(name: "X-Test", value: value)

            #expect(
                scalars(headers.last(name: "X-Test") ?? "<none>") == scalars(legacyValue(value)),
                "input scalars \(scalars(value))"
            )
        }
    }

    @Test
    func set_ofAnAllWhitespaceValue_isEmpty() {
        var headers = HTTPHeaders()
        headers.set(name: "X-Test", value: " \t\r\n ")
        #expect(headers.first(name: "X-Test") == "")
    }
}
