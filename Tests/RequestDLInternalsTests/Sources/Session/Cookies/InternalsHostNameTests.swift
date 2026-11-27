//
// See LICENSE for this package's licensing information.
//

import Foundation
import Testing

@testable import RequestDLInternals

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

    /// 2000 characters and U+10FFFF made the `delta` of the encoder pass `Int32.max`, which trapped
    /// where `Int` has 32 bits. It is within what RFC 3492 allows, and is encoded everywhere now.
    @Test
    func encode_whenTheDeltaPassesInt32Max_stillEncodes() {
        let label = String(repeating: "a", count: 2_000) + "\u{10FFFF}"

        #expect(Internals.HostName.encode(label: label) == "xn--" + String(repeating: "a", count: 2_000) + "-x027703p")
        #expect(
            Internals.HostName.ascii(label + ".com") == "xn--" + String(repeating: "a", count: 2_000) + "-x027703p.com"
        )
    }

    /// Past the 32 bits of the RFC (section 6.4 asks for the overflow to be detected), the label is
    /// returned as it is instead of trapping or wrapping into a different name.
    @Test
    func encode_whenTheDeltaPassesTheRFCsLimit_returnsTheLabelUnchanged() {
        let label = String(repeating: "a", count: 4_000) + "\u{10FFFF}"

        #expect(Internals.HostName.encode(label: label) == label)
        #expect(Internals.HostName.ascii(label + ".COM") == label + ".com")
    }
}
