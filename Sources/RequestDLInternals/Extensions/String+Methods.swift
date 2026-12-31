//
// See LICENSE for this package's licensing information.
//

extension String {

    /// Percent encodes this string for use in a URI.
    ///
    /// - Parameter allowedCharacters: Characters to leave alone *in addition to* the RFC 3986
    /// query set. The predicate widens the set and cannot narrow it, so passing one that
    /// returns `false` everywhere, the default, means the query set alone.
    ///
    /// - Note: Encodes UTF-8 byte by byte, which is what RFC 3986 asks for. A character outside
    /// ASCII has no `asciiValue`, so it always takes the escaping path and comes out as one
    /// `%XX` per byte.
    package func addingRFC3986PercentEncoding(
        withAllowedCharacters allowedCharacters: (Character) -> Bool = { _ in false }
    ) -> String {
        var result = ""
        result.reserveCapacity(count)

        for character in self {
            if character.isRFC3986QueryAllowed || allowedCharacters(character) {
                result.append(character)
                continue
            }

            for byte in character.utf8 {
                result.append("%")

                let hex = String(byte, radix: 16, uppercase: true)

                if hex.count == 1 {
                    result.append("0")
                }

                result.append(hex)
            }

        }

        return result
    }

    /// Splits on the boundary before each uppercase character.
    ///
    /// `"contentType"` becomes `["content", "Type"]`. Used to turn a property name into header
    /// or query words.
    package func splitByUppercasedCharacters() -> [String] {
        reduce([String]()) {
            guard let last = $0.last else {
                return ["\($1)"]
            }

            let reduced = $0.dropLast()

            if let lastReducedCharacter = last.last, !lastReducedCharacter.isUppercase, $1.isUppercase {
                return reduced + [last] + ["\($1)"]
            }

            return reduced + ["\(last)\($1)"]
        }
    }

}

// MARK: - Trimming

// On `StringProtocol`, not `String`, so these also apply to a `Substring`. Everything that
// splits a header value works in slices, and `Foundation.trimmingCharacters(in:)`, which these
// replace, was available there too.
extension StringProtocol {

    /// Drops matching characters from the front.
    ///
    /// - Note: Was branching on `#available` to reach the standard library's
    /// `trimmingPrefix(while:)` above macOS 13, falling back to `drop(while:)` below it. The two
    /// do the same thing, so the availability check and its second code path are gone.
    package func trimmingPrefix(where shouldBeTrimmed: (Character) -> Bool) -> String {
        String(drop(while: shouldBeTrimmed))
    }

    /// Drops matching characters from both ends.
    ///
    /// Walks in from the front and from the back and slices once, so it allocates nothing but the
    /// result. It was `reversed().drop(while:)` twice, which went through the generic collection
    /// accessors for every character: about 8,500 ns for a base URL, and most of a small request's
    /// allocations.
    ///
    /// - Note: Asks `shouldBeTrimmed` about the same `Character`s, in the same order from each end,
    /// as the reversing version did, so it returns the same text for every input.
    package func trimming(where shouldBeTrimmed: (Character) -> Bool) -> String {
        var start = startIndex

        while start < endIndex, shouldBeTrimmed(self[start]) {
            start = index(after: start)
        }

        guard start < endIndex else {
            return ""
        }

        var end = endIndex

        while end > start {
            let before = index(before: end)

            guard shouldBeTrimmed(self[before]) else {
                break
            }

            end = before
        }

        return String(self[start..<end])
    }

    /// Replaces every character outside the RFC 9110 `token` grammar with `-`, so the result is
    /// safe to use unquoted as a `product` token in headers like `User-Agent`.
    ///
    /// - Note: Falls back to `"-"` when nothing survives (an empty or fully non-ASCII input),
    /// since an empty token would leave a stray `/` in `product/version`.
    package var sanitizedAsRFC9110Token: String {
        let sanitized = String(map { $0.isRFC9110TokenAllowed ? $0 : "-" })
        return sanitized.isEmpty ? "-" : sanitized
    }
}

// MARK: - Trimming, ASCII path

extension String {

    /// Drops whitespace, and optionally `/`, from both ends: what `trimming(where:)` does with
    /// `\.isWhitespace` (or `$0 == "/" || $0.isWhitespace`), at the speed of a loop over bytes.
    ///
    /// A `Character` is a whole grapheme cluster, and `isWhitespace` looks at its first scalar, so a
    /// space followed by a combining mark is whitespace and a mark-less `/` is not the same
    /// character as `/` with an accent on it. The byte loop only decides what it can: it gives
    /// the work to `trimming(where:)` as soon as the byte where it stops is not ASCII, since
    /// that byte can be Unicode whitespace (U+00A0, U+2028) or can extend the character before
    /// it. The same goes for a string that is not stored as contiguous UTF-8.
    ///
    /// Returns `self`, sharing its storage, when there is nothing to trim.
    package func trimmingWhitespace(includingSlashes: Bool = false) -> String {
        let bytesToKeep: Range<Int>?? = utf8.withContiguousStorageIfAvailable { bytes -> Range<Int>? in
            // `Character.isWhitespace` for the ASCII scalars: U+0009...U+000D and U+0020.
            func isTrimmed(_ byte: UInt8) -> Bool {
                byte == 0x20 || (0x09...0x0D).contains(byte) || (includingSlashes && byte == 0x2F)
            }

            var start = 0
            while start < bytes.count, isTrimmed(bytes[start]) {
                start += 1
            }

            if start == bytes.count {
                return 0..<0
            }

            // The byte where the loop stopped: anything above ASCII is the generic path's call.
            guard bytes[start] < 0x80 else {
                return nil
            }

            var end = bytes.count
            while end > start, isTrimmed(bytes[end - 1]) {
                end -= 1
            }

            // `end > start` here, since `bytes[start]` is not trimmed. The last byte kept is where
            // this side stopped, trimmed anything or not.
            guard bytes[end - 1] < 0x80 else {
                return nil
            }

            return start..<end
        }

        guard let bytesToKeep, let kept = bytesToKeep else {
            return includingSlashes
                ? trimming { $0 == "/" || $0.isWhitespace }
                : trimming(where: \.isWhitespace)
        }

        if kept.lowerBound == 0 && kept.upperBound == utf8.count {
            return self
        }

        let lower = utf8.index(utf8.startIndex, offsetBy: kept.lowerBound)
        let upper = utf8.index(utf8.startIndex, offsetBy: kept.upperBound)
        return String(self[lower..<upper])
    }
}

// MARK: - Path encoding

extension StringProtocol {

    /// This text as it goes on the wire in a URL path, the way a URL string is canonicalized.
    ///
    /// - A `%` followed by two hexadecimal digits is a percent-encoded byte already and stays
    ///   one, with the digits in upper case (`%2f` and `%2F` are the same byte). That is what
    ///   keeps `%2F` a segment's own slash and `%25` a literal percent sign.
    /// - Anything else a path may not contain is encoded, one `%XX` per UTF-8 byte: a space, a
    ///   non-ASCII character, a `%` that is not part of an escape, `#`, `?`, `\`.
    ///
    /// Text that already means something else by an escape, such as `100%AB` that is meant to be
    /// the literal `100%AB`, can't be told apart from an encoded byte and is taken as one.
    package func addingPercentEncodingForURLPath() -> String {
        let bytes = Array(utf8)
        var result = ""
        result.reserveCapacity(bytes.count)

        var index = 0

        while index < bytes.count {
            let byte = bytes[index]

            if byte == UInt8(ascii: "%"),
                index + 2 < bytes.count,
                Self.isHexDigit(bytes[index + 1]),
                Self.isHexDigit(bytes[index + 2])
            {
                result.append("%")
                result.append(Character(UnicodeScalar(bytes[index + 1])).uppercased())
                result.append(Character(UnicodeScalar(bytes[index + 2])).uppercased())
                index += 3
                continue
            }

            if byte < 0x80, Character(UnicodeScalar(byte)).isURLPathAllowed {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append("%")
                let hex = String(byte, radix: 16, uppercase: true)
                result.append(hex.count == 1 ? "0\(hex)" : hex)
            }

            index += 1
        }

        return result
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"),
            UInt8(ascii: "a")...UInt8(ascii: "f"),
            UInt8(ascii: "A")...UInt8(ascii: "F"):
            return true
        default:
            return false
        }
    }
}

extension StringProtocol {

    /// This text with its `%XX` escapes decoded, or `nil` when it is not valid percent-encoded
    /// text.
    ///
    /// Written by hand because `String.removingPercentEncoding` is a Foundation method that
    /// `FoundationEssentials` (Linux, Android, static SDK) does not have. It keeps what
    /// Foundation's does:
    ///
    /// - a `%` that is not followed by two hexadecimal digits is invalid, so it is `nil`, never
    ///   a literal `%`;
    /// - the decoded bytes must be valid UTF-8, so a lone `%FF` is `nil`;
    /// - `%00` decodes to a NUL character, and the caller decides what to do with it.
    package var removingPercentEscapes: String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)

        var iterator = utf8.makeIterator()

        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }

            guard
                let high = iterator.next().flatMap(Self.hexValue),
                let low = iterator.next().flatMap(Self.hexValue)
            else {
                return nil
            }

            bytes.append(high << 4 | low)
        }

        return String(validatingUTF8Bytes: bytes)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return byte - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }
}

extension String {

    /// `nil` when the bytes are not valid UTF-8, instead of repairing them with U+FFFD.
    fileprivate init?(validatingUTF8Bytes bytes: [UInt8]) {
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        var scalars = String.UnicodeScalarView()

        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar):
                scalars.append(scalar)
            case .emptyInput:
                self.init(scalars)
                return
            case .error:
                return nil
            }
        }
    }
}

extension Array where Element == String {

    /// Joins path components with single separators, dropping empties, in the form that goes on
    /// the wire (see ``addingPercentEncodingForURLPath()``).
    ///
    /// Each component is trimmed of whitespace and of its own slashes, so
    /// `["a/", "/b/", "", "c"]` comes out as `"a/b/c"`. A trailing slash on the last component
    /// survives, because that is the difference between a directory and a file.
    package func joinedAsPath() -> String {
        var cleanedComponents = Array(
            lazy
                .map { component in
                    component.trimmingWhitespace(includingSlashes: true)
                }
                .filter { !$0.isEmpty }
                .map { $0.addingPercentEncodingForURLPath() }
        )

        if let lastOriginal = last, lastOriginal.hasSuffix("/"), !cleanedComponents.isEmpty {
            cleanedComponents[cleanedComponents.count - 1] += "/"
        }

        return cleanedComponents.joined(separator: "/")
    }
}
