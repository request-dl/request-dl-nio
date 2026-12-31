//
// See LICENSE for this package's licensing information.
//

import RequestDLTestSupport
import Testing

@testable import RequestDLInternals

/// The faster `trimming(where:)` and the ASCII path next to it return exactly what the code
/// before 4.6.2 returned (`LegacyTrimming`, kept as the oracle), scalar for scalar.
struct StringTrimmingTests {

    /// What an `==` between two strings would hide: canonically equal text with other scalars.
    private func scalars(_ text: String) -> [UInt32] {
        text.unicodeScalars.map(\.value)
    }

    /// Every string the comparisons run over: a core with each pair of edge pieces around it.
    private static let table: [String] = {
        var strings: [String] = []

        for core in LegacyTrimming.cores {
            for front in LegacyTrimming.edgePieces {
                for back in LegacyTrimming.edgePieces {
                    strings.append(front + core + back)
                }
            }
        }

        // Two edge pieces on each side, which is where a clustering mistake would show.
        for front in LegacyTrimming.edgePieces {
            for back in LegacyTrimming.edgePieces {
                strings.append(front + front + "x" + back + back)
            }
        }

        strings += (0..<128).map { String(UnicodeScalar(UInt8($0))) }
        strings += (0..<128).map { " " + String(UnicodeScalar(UInt8($0))) + " " }
        strings += [String(repeating: " ", count: 100), String(repeating: "/ ", count: 100)]
        strings += [String(repeating: "x", count: 100), "/" + String(repeating: "x", count: 100) + "/"]
        return strings
    }()

    private let predicates: [(name: String, test: (Character) -> Bool)] = [
        ("whitespace", \.isWhitespace),
        ("whitespace or slash", { $0 == "/" || $0.isWhitespace }),
        ("a letter a", { $0 == "a" }),
        ("everything", { _ in true }),
        ("nothing", { _ in false }),
    ]

    @Test
    func trimming_matchesTheOldImplementationOverTheTable() {
        for predicate in predicates {
            for text in Self.table {
                let expected = LegacyTrimming.trimming(text, where: predicate.test)
                let actual = text.trimming(where: predicate.test)

                #expect(
                    scalars(actual) == scalars(expected),
                    "\(predicate.name), input scalars \(scalars(text))"
                )
            }
        }
    }

    @Test
    func trimming_ofASubstring_matchesTheOldImplementation() {
        for text in Self.table {
            // A slice that starts and ends inside the string, as a split on `;` or `,` gives.
            let padded = "<<" + text + ">>"
            let slice = padded.dropFirst(2).dropLast(2)

            let expected = LegacyTrimming.trimming(slice, where: \.isWhitespace)
            let actual = slice.trimming(where: \.isWhitespace)

            #expect(scalars(actual) == scalars(expected), "input scalars \(scalars(text))")
        }
    }

    @Test
    func trimming_ofAnEmptyAndAnAllTrimmedString_isEmpty() {
        #expect("".trimming(where: \.isWhitespace) == "")
        #expect("   ".trimming(where: \.isWhitespace) == "")
        #expect("\r\n\t ".trimming(where: \.isWhitespace) == "")
        #expect("// /".trimming { $0 == "/" || $0.isWhitespace } == "")
        #expect(""[...].trimming(where: \.isWhitespace) == "")
    }

    @Test
    func trimming_dropsUnicodeWhitespaceAtTheEdgesAndKeepsWhatIsInside() {
        #expect("\u{00A0}a b\u{2028}".trimming(where: \.isWhitespace) == "a b")
        #expect("\u{3000}\u{2029}a\u{00A0}b\u{85}".trimming(where: \.isWhitespace) == "a\u{00A0}b")
    }

    @Test
    func trimming_keepsCarriageReturnAndLineFeedInsideTheString() {
        #expect(" a\r\nb ".trimming(where: \.isWhitespace) == "a\r\nb")
        #expect("\r\na\nb\r".trimming(where: \.isWhitespace) == "a\nb")
    }

    @Test
    func trimming_dropsAWhitespaceCharacterThatIsFollowedByACombiningMark() {
        // A `Character` is a cluster, and `isWhitespace` looks at its first scalar: a space with an
        // accent on it is whitespace to the old code and still is.
        let text = " \u{0301}abc"

        #expect(scalars(text.trimming(where: \.isWhitespace)) == scalars("abc"))
        #expect(scalars(LegacyTrimming.trimming(text, where: \.isWhitespace)) == scalars("abc"))
    }

    @Test
    func trimmingPrefix_isUnchanged() {
        #expect("  a  ".trimmingPrefix(where: \.isWhitespace) == "a  ")
        #expect("".trimmingPrefix(where: \.isWhitespace) == "")
    }

    // MARK: - The ASCII path

    @Test
    func trimmingWhitespace_matchesTheOldImplementationOverTheTable() {
        for text in Self.table {
            #expect(
                scalars(text.trimmingWhitespace()) == scalars(LegacyTrimming.trimming(text, where: \.isWhitespace)),
                "input scalars \(scalars(text))"
            )

            #expect(
                scalars(text.trimmingWhitespace(includingSlashes: true))
                    == scalars(LegacyTrimming.trimmingURLBoundaryCharacters(text)),
                "input scalars \(scalars(text))"
            )
        }
    }

    @Test
    func trimmingURLBoundaryCharacters_matchesTheOldImplementationOverTheTable() {
        for text in Self.table {
            #expect(
                scalars(text.trimmingWhitespace(includingSlashes: true))
                    == scalars(LegacyTrimming.trimming(text) { $0 == "/" || $0.isWhitespace }),
                "input scalars \(scalars(text))"
            )
        }
    }

    @Test
    func asciiWhitespace_isExactlyWhatCharacterIsWhitespaceSays() {
        // The fast path hard codes the set; this is the test that it is the standard library's.
        let asciiWhitespace = (0..<128).filter { Character(UnicodeScalar(UInt8($0))).isWhitespace }
        #expect(asciiWhitespace == [9, 10, 11, 12, 13, 32])
    }

    @Test
    func trimmingWhitespace_whenNothingIsTrimmed_returnsTheSameStorage() {
        let text = String(repeating: "x", count: 64)
        let trimmed = text.trimmingWhitespace()

        #expect(trimmed == text)
        let original = text.utf8.withContiguousStorageIfAvailable { $0.baseAddress }
        let kept = trimmed.utf8.withContiguousStorageIfAvailable { $0.baseAddress }
        #expect(original == kept)
    }

    @Test
    func trimmingWhitespace_ofAnIPv6LiteralBaseURL_keepsTheBrackets() {
        #expect("http://[::1]".trimmingWhitespace(includingSlashes: true) == "http://[::1]")
        #expect(" http://[::1]:8080/ ".trimmingWhitespace(includingSlashes: true) == "http://[::1]:8080")
        #expect("http://[2001:db8::1]//".trimmingWhitespace(includingSlashes: true) == "http://[2001:db8::1]")
    }
}
