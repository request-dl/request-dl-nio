//
// See LICENSE for this package's licensing information.
//

import Foundation
import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

struct InternalsHostNameTests {

    @Test(arguments: [
        ("münchen.de", "xn--mnchen-3ya.de"),
        ("bücher.example", "xn--bcher-kva.example"),
        ("рф", "xn--p1ai"),
        ("пример.рф", "xn--e1afmkfd.xn--p1ai"),
        ("例え.jp", "xn--r8jz45g.jp"),
        ("日本語.jp", "xn--wgv71a119e.jp"),
        ("MÜNCHEN.DE", "xn--mnchen-3ya.de"),
        ("Example.COM", "example.com"),
        ("xn--p1ai", "xn--p1ai"),
        ("127.0.0.1", "127.0.0.1"),
        ("::1", "::1"),
        // The decomposed spelling of the same name.
        ("mu\u{308}nchen.de", "xn--mnchen-3ya.de"),
        // The ideographic full stop separates labels.
        ("例え\u{3002}jp", "xn--r8jz45g.jp"),
    ])
    func ascii_encodesEveryNonASCIILabelAsPunycode(name: String, expected: String) {
        #expect(Internals.HostName.ascii(name) == expected)
    }

    /// The vectors of RFC 3492 section 7.1 (without the `xn--` prefix, which is IDNA's).
    @Test(arguments: [
        ("ليهمابتكلموشعربي؟", "egbpdaj6bu4bxfgehfvwxn"),
        ("他们为什么不说中文", "ihqwcrb4cv8a8dqg056pqjye"),
        ("Pročprostěnemluvíčesky", "Proprostnemluvesky-uyb24dma41a"),
        ("MajiでKoiする5秒前", "MajiKoi5-783gue6qz075azm5e"),
    ])
    func encode_matchesTheRFC3492Vectors(label: String, expected: String) {
        #expect(Internals.HostName.encode(label: label) == "xn--" + expected)
    }

    /// The longest label that is encoded.
    @Test
    func encode_whenTheLabelHasTheMostCharactersADNSLabelAllows_stillEncodes() {
        let label = String(repeating: "a", count: 62) + "\u{FC}"

        #expect(Internals.HostName.encode(label: label) == "xn--" + String(repeating: "a", count: 62) + "-8og")
    }

    /// 2000 characters and U+10FFFF made the `delta` of the encoder pass `Int32.max`, which trapped
    /// where `Int` has 32 bits. No label has that many characters, so it is not encoded at all.
    @Test(arguments: [64, 2_000, 4_000])
    func encode_whenTheLabelHasMoreCharactersThanADNSLabelAllows_returnsItUnchanged(count: Int) {
        let label = String(repeating: "a", count: count - 1) + "\u{10FFFF}"

        #expect(Internals.HostName.encode(label: label) == label)
        #expect(Internals.HostName.ascii(label + ".COM") == label + ".com")
    }

    @Test
    func ascii_whenTheNameHasMoreCharactersThanADNSNameAllows_returnsItLowercasedWithoutEncoding() {
        let name = Array(repeating: "\u{C9}", count: 130).joined(separator: ".")

        #expect(name.unicodeScalars.count > Internals.HostName.maximumNameLength)
        #expect(Internals.HostName.ascii(name) == name.lowercased())
        #expect(Internals.HostName.ascii("\u{C9}.\u{C9}") == "xn--9ca.xn--9ca")
    }

    /// The same long name written decomposed (more scalars) and composed (fewer) is one name: the
    /// limit is counted after the normalization, so both are encoded, to the same string.
    @Test
    func ascii_whenALongNameIsWrittenDecomposedOrComposed_givesTheSameNameForBoth() {
        let decomposed = Array(repeating: String(repeating: "e\u{301}", count: 30), count: 5).joined(separator: ".")
        let composed = Array(repeating: String(repeating: "\u{E9}", count: 30), count: 5).joined(separator: ".")

        #expect(decomposed.unicodeScalars.count > Internals.HostName.maximumNameLength)
        #expect(composed.unicodeScalars.count <= Internals.HostName.maximumNameLength)
        #expect(Internals.HostName.ascii(decomposed) == Internals.HostName.ascii(composed))
        #expect(Internals.HostName.ascii(composed).hasPrefix("xn--"))
    }

    /// The encoder takes time that grows with the square of the label: 20,000 distinct characters
    /// took 143 seconds in a debug build. Refused up front, it takes no time, which is what keeps a
    /// hostile host from stalling a jar (`restore` runs it under the lock).
    @Test
    func ascii_whenTheLabelHasManyDistinctCharacters_returnsAtOnce() throws {
        let scalars = (0..<20_000).compactMap { Unicode.Scalar(0x4E00 + UInt32($0)) }
        let name = String(String.UnicodeScalarView(scalars)) + ".example"

        RunnerStall.watch()
        let start = Date()
        let result = Internals.HostName.ascii(name)
        let elapsed = Date().timeIntervalSince(start)

        #expect(result == name.lowercased())
        // The quadratic encoder took 143 s here, so a bound of 30 s still tells it apart.
        RunnerStall.expect(elapsed, isWithin: 30, "Encoding a label of many distinct characters")
    }
}
