//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)
import Foundation
#else
// The standard library's own NFC, since `precomposedStringWithCanonicalMapping` belongs to the full
// `Foundation`, and linking that is what the package avoids off Apple platforms.
@_spi(_Unicode) import Swift
#endif

extension Internals {

    /// The one spelling a host name is compared in: lowercase ASCII, with every label that is not
    /// ASCII in its Punycode form (`xn--...`).
    ///
    /// A Public Suffix List is written in Unicode, while a host reaches the jar as whichever of the
    /// two spellings the URL, the `Domain` attribute and the platform's `Foundation` happened to
    /// use. Compared as they come, `Domain=рф` and a rule for `xn--p1ai` are different strings, and
    /// a cookie for a public suffix gets through. Every host, `Domain` and rule is put through
    /// here before it is compared.
    ///
    /// This is the encoding half of IDNA (RFC 3492 over NFC-normalized, lowercased labels), which is
    /// what comparing needs. It is not the full UTS #46 mapping: characters that mapping would
    /// rewrite (the German `ß`, for instance) keep their own code point.
    package enum HostName {

        // MARK: - Internal static methods

        /// The most characters a name may have: DNS allows 253 of text.
        package static let maximumNameLength = 253

        /// The most characters a label may have: DNS allows 63 bytes, and a label with more
        /// characters than that cannot encode to fewer.
        package static let maximumLabelLength = 63

        /// A name with a character that is not ASCII is put in Punycode label by label. One that
        /// is longer than a name can be (``maximumNameLength``) is returned lowercased and
        /// otherwise as it is: no name that resolves is that long, the encoder costs time that
        /// grows with the square of a label, and a host comes from a server (a redirect) or a
        /// saved snapshot.
        package static func ascii(_ name: String) -> String {
            let lowercased = name.lowercased()

            guard !lowercased.unicodeScalars.allSatisfy(\.isASCII) else {
                return lowercased
            }

            // Counted after the normalization, so that a name written decomposed and the same name
            // written composed are both over the limit or both under it.
            let composed = normalized(lowercased)

            guard composed.unicodeScalars.count <= maximumNameLength else {
                return lowercased
            }

            return labels(of: composed)
                .map { encode(label: $0) }
                .joined(separator: ".")
        }

        private static func normalized(_ name: String) -> String {
            #if canImport(Darwin)
            name.precomposedStringWithCanonicalMapping
            #else
            String(String.UnicodeScalarView(name._nfc))
            #endif
        }

        /// RFC 3492 section 6.3 for one label: `label` unchanged when it is ASCII.
        ///
        /// A label of more than ``maximumLabelLength`` characters is returned as it is, before any
        /// work is done: no name that resolves has one, and the encoder takes time that grows with
        /// the square of the label (about 143 seconds for 20,000 characters in a debug build). So is
        /// a label the arithmetic would take past the 32 bits the RFC allows (section 6.4 asks for the
        /// overflow to be detected), which the limit above makes unreachable. A label that stays in
        /// Unicode matches no suffix rule and no other host.
        package static func encode(label: String) -> String {
            guard !label.unicodeScalars.allSatisfy(\.isASCII) else {
                return label
            }

            guard label.unicodeScalars.count <= maximumLabelLength else {
                return label
            }

            guard let encoded = punycode(label.unicodeScalars.map(\.value)) else {
                return label
            }

            return "xn--" + encoded
        }

        // MARK: - Private static methods

        /// IDNA treats the ideographic full stops as dots too.
        private static func labels(of name: String) -> [String] {
            name.split(
                omittingEmptySubsequences: false,
                whereSeparator: { $0 == "." || $0 == "\u{3002}" || $0 == "\u{FF0E}" || $0 == "\u{FF61}" }
            ).map(String.init)
        }

        // The RFC's own width, held in `Int64` so that a 32-bit `Int` (watchOS devices) cannot trap
        // before the check, and the same input fails the same way on every platform.
        private static let base: Int64 = 36
        private static let minimumThreshold: Int64 = 1
        private static let maximumThreshold: Int64 = 26
        private static let skew: Int64 = 38
        private static let damp: Int64 = 700
        private static let maximumInteger: Int64 = 0xFFFF_FFFF

        /// - Returns: The encoding, or `nil` when it does not fit in the 32 bits the RFC allows.
        private static func punycode(_ input: [UInt32]) -> String? {
            var output = input.filter { $0 < 0x80 }.compactMap(Unicode.Scalar.init).map(Character.init)
            let basicCount = output.count
            var handled = basicCount

            if basicCount > 0 {
                output.append("-")
            }

            var codePoint: Int64 = 0x80
            var delta: Int64 = 0
            var bias: Int64 = 72

            while handled < input.count {
                let next = input.map(Int64.init).filter { $0 >= codePoint }.min() ?? codePoint

                // At most 0x10FFFF times the number of scalars: far from `Int64`'s limit.
                delta += (next - codePoint) * Int64(handled + 1)

                guard delta <= maximumInteger else {
                    return nil
                }

                codePoint = next

                for scalar in input.map(Int64.init) {
                    if scalar < codePoint {
                        delta += 1

                        guard delta <= maximumInteger else {
                            return nil
                        }
                    }

                    guard scalar == codePoint else {
                        continue
                    }

                    var quotient = delta
                    var k = base

                    while true {
                        let threshold =
                            k <= bias ? minimumThreshold : (k >= bias + maximumThreshold ? maximumThreshold : k - bias)

                        guard quotient >= threshold else {
                            break
                        }

                        output.append(digit(threshold + (quotient - threshold) % (base - threshold)))
                        quotient = (quotient - threshold) / (base - threshold)
                        k += base
                    }

                    output.append(digit(quotient))
                    bias = adapt(delta: delta, points: Int64(handled + 1), isFirst: handled == basicCount)
                    delta = 0
                    handled += 1
                }

                delta += 1
                codePoint += 1
            }

            return String(output)
        }

        private static func adapt(delta: Int64, points: Int64, isFirst: Bool) -> Int64 {
            var delta = isFirst ? delta / damp : delta / 2
            delta += delta / points

            var k: Int64 = 0

            while delta > ((base - minimumThreshold) * maximumThreshold) / 2 {
                delta /= base - minimumThreshold
                k += base
            }

            return k + (base - minimumThreshold + 1) * delta / (delta + skew)
        }

        private static func digit(_ value: Int64) -> Character {
            Character(Unicode.Scalar(UInt8(value < 26 ? value + 97 : value - 26 + 48)))
        }
    }
}
