//
// See LICENSE for this package's licensing information.
//

/// `StringProtocol.trimming(where:)` as it was before 4.6.2, kept as the oracle the faster
/// versions are compared with. It reverses the string twice, which is why it was slow.
///
/// - Important: Do not "improve" this. Its only job is to say what the old code returned.
public enum LegacyTrimming {

    /// The body of the old `trimming(where:)`, unchanged.
    public static func trimming<Text: StringProtocol>(
        _ text: Text,
        where shouldBeTrimmed: (Character) -> Bool
    ) -> String {
        let trimmedPrefix = text.drop(while: shouldBeTrimmed)

        guard !trimmedPrefix.isEmpty else {
            return ""
        }

        let trimmedSuffix = trimmedPrefix.reversed().drop(while: shouldBeTrimmed)
        return String(trimmedSuffix.reversed())
    }

    /// The old `String.trimmingURLBoundaryCharacters()`: whitespace and slashes at both ends.
    public static func trimmingURLBoundaryCharacters(_ text: String) -> String {
        trimming(text) { $0 == "/" || $0.isWhitespace }
    }

    /// The strings the comparisons run over: edges of every kind around a core, with the
    /// characters that are easy to get wrong. A core is what must survive.
    public static let edgePieces: [String] = [
        "", " ", "  ", "/", "//", "\t", "\n", "\r", "\r\n", "\u{0B}", "\u{0C}",
        " /", "/ ", "\u{00A0}", "\u{2028}", "\u{2029}", "\u{3000}", "\u{0085}", "\u{200B}",
        "\u{0301}", " \u{0301}", "/\u{0301}", "\u{0600}", "\u{0600} ", "\u{1F1E6}", "\u{FEFF}",
    ]

    /// Middles, empty included.
    public static let cores: [String] = [
        "", "a", "abc", "a b", "a/b", "a\r\nb", "a\nb", " a ", "/a/", "é", "e\u{0301}",
        "🙂", "🇧🇷", "http://[::1]:8080/x", "https://example.com/some/long/path/segment",
        "日本語", "a\u{0301}\u{0301}", "\u{0600}x",
    ]
}
