//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)
import AsyncHTTPClient
#endif

extension Internals {

    package enum Decompression: Sendable {

        case disabled
        case enabled(algorithms: [any Internals.DecompressionAlgorithm], limit: Internals.Decompression.Limit)

        // MARK: - Internal properties

        /// Whether resolving this configuration to `.urlSession` requires this package to set its
        /// own `Accept-Encoding` header on every request: whether any configured algorithm isn't
        /// one CFNetwork already decodes transparently on its own (`gzip`/`deflate`/`br`). What
        /// it then announces is `urlSessionManualAlgorithms`, not the whole list.
        ///
        /// `.disabled` also needs this: URLSession's automatic decoding can only be switched off
        /// by taking over `Accept-Encoding` ourselves (`identity`), the same mechanism a genuinely
        /// custom algorithm needs.
        package var requiresManualURLSessionHandling: Bool {
            switch self {
            case .disabled:
                return true
            case .enabled(let algorithms, _):
                return !algorithms.allSatisfy(\.isNativelyDecodedByURLSession)
            }
        }

        /// What `.urlSession` announces and decodes itself once it takes over `Accept-Encoding`:
        /// the algorithms CFNetwork does *not* decode natively, in configured order.
        ///
        /// Never `gzip`/`deflate`/`br`, even when listed next to a custom algorithm: how CFNetwork
        /// treats a caller-set `Accept-Encoding` is not something to build on (on current systems
        /// it still decodes whatever native encoding arrives, whatever the header says), so
        /// announcing one would leave it unknown whether the bytes that reach manual dispatch are
        /// still encoded. Not asking for them makes that question moot: a native encoding in a
        /// response is then unsolicited, matches nothing in this list, and fails as
        /// `Internals.UnsupportedContentEncodingError` rather than being passed through on a guess.
        ///
        /// Meant for `requiresManualURLSessionHandling`'s `.enabled` case; `[]` for `.disabled`.
        package var urlSessionManualAlgorithms: [any Internals.DecompressionAlgorithm] {
            algorithms.filter { !$0.isNativelyDecodedByURLSession }
        }

        /// The `Content-Encoding` values CFNetwork decodes on its own, whatever `Accept-Encoding`
        /// says and whoever's `Decompressor` is configured under that name.
        package static let urlSessionNativeEncodings: Set<String> = ["gzip", "deflate", "br"]

        /// Of what `.urlSession` announces itself (`urlSessionManualAlgorithms`), the encodings
        /// CFNetwork decodes anyway: an app's own `Decompressor` that declares `br`, say, which
        /// is natural since `.nio` has no brotli.
        ///
        /// The server answers `Content-Encoding: br` to that announcement, CFNetwork decodes it
        /// and leaves the header as it was, so running the app's decompressor over the body
        /// would decode plain bytes a second time. Manual dispatch is told to leave these alone,
        /// the same way `.nio` leaves gzip/deflate to its own decoder. The app's `Decompressor`
        /// for such a name therefore never runs under `.urlSession`: the system's decoding is the
        /// one that applies.
        ///
        /// Not the unsolicited ones: a native encoding nobody asked for still fails as
        /// unsupported, see `urlSessionManualAlgorithms`.
        package var urlSessionAnnouncedNativeEncodings: Set<String> {
            Set(
                urlSessionManualAlgorithms
                    .map { $0.contentEncodingValue.lowercased() }
                    .filter(Self.urlSessionNativeEncodings.contains)
            )
        }

        /// The full set of configured algorithms, `[]` for `.disabled`. Used both to build
        /// `Accept-Encoding` and, on the manual-dispatch path, to match an arriving
        /// `Content-Encoding` against one of them.
        package var algorithms: [any Internals.DecompressionAlgorithm] {
            switch self {
            case .disabled:
                return []
            case .enabled(let algorithms, _):
                return algorithms
            }
        }

        /// The `Accept-Encoding` value that says what is configured, in the order it was configured;
        /// `nil` for `.disabled`, which says nothing.
        package var acceptEncoding: String? {
            switch self {
            case .disabled:
                return nil
            case .enabled(let algorithms, _):
                return algorithms.map(\.contentEncodingValue).joined(separator: ", ")
            }
        }

        /// The `Accept-Encoding` value the NIO clients announce: ``acceptEncoding`` without the
        /// algorithms that need `.urlSession` (`.brotliURLSessionOnly`).
        ///
        /// `.nio` and `.nioTransportServices` cannot decode those. Announcing one makes a server
        /// that supports it answer in an encoding this transport then fails on, where leaving it
        /// out gets a `gzip` response that works. `nil` when nothing is left to announce.
        package var nioAcceptEncoding: String? {
            switch self {
            case .disabled:
                return nil
            case .enabled(let algorithms, _):
                let names = algorithms.filter { !$0.requiresURLSession }.map(\.contentEncodingValue)
                return names.isEmpty ? nil : names.joined(separator: ", ")
            }
        }

        // MARK: - Internal methods

        /// `NIOHTTPResponseDecompressor` only ever reacts to a `Content-Encoding: gzip`/`deflate`
        /// response, so enabling it whenever a natively-decoded algorithm is anywhere in the
        /// configured list is safe: whatever it leaves untouched (a custom algorithm, or nothing
        /// at all) is exactly what manual dispatch downstream is for. Unlike `.urlSession`, there
        /// is no all-or-nothing constraint here.
        ///
        /// - Important: It forwards the response head **unmodified**, `Content-Encoding` included
        /// (`fireChannelRead(NIOAny(part))` in the vendored `swift-nio-extras` source this package
        /// actually ships), so nothing downstream can tell an already-decoded response from a
        /// still-encoded one by looking at the header. `Internals.Client.execute` therefore tells
        /// manual dispatch which encodings this handler has taken, via
        /// `ManualDecompressionDispatch.dispatch(algorithms:nativelyDecoded:)`.
        ///
        /// - Important: Gated on `isNativelyDecodedByNIO`, not `contentEncodingValue`, since
        /// `NIOHTTPResponseDecompressor` is a single switch triggered purely by the response's own
        /// header, with no notion of which algorithm instance was configured. A genuinely custom
        /// algorithm that happens to declare `contentEncodingValue == "gzip"` must not enable this,
        /// or `async-http-client` would decode the response out from under it before manual
        /// dispatch ever got a chance to hand it over.
        #if canImport(NIOCore)
        package func build() -> HTTPClient.Decompression {
            switch self {
            case .disabled:
                return .disabled
            case .enabled(let algorithms, let limit):
                let hasNIONativeAlgorithm = algorithms.contains(where: \.isNativelyDecodedByNIO)
                return hasNIONativeAlgorithm ? .enabled(limit: limit.build()) : .disabled
            }
        }
        #endif
    }
}

// MARK: - Equatable

extension Internals.Decompression: Equatable {

    /// `any Internals.DecompressionAlgorithm` has no equality of its own, so this compares what
    /// actually drives observable behavior rather than instance identity.
    ///
    /// Two configurations with the same set produce byte-identical
    /// `HTTPClient.Configuration`/`Accept-Encoding` output, so treating them as equal keeps the
    /// common case (plain `.gzip`/`.deflate`) pooling connections the way it always has, instead
    /// of paying `RedirectConfiguration.strategy`'s "never equal, fresh client every time" cost
    /// for a case that doesn't need it.
    ///
    /// - Important: Each algorithm is compared by its `Content-Encoding` value *and* by which
    /// transport decodes it natively, not by the value alone. `build()` switches NIO's own
    /// decompressor on or off by `isNativelyDecodedByNIO`, and `Internals.ClientManager` reuses a
    /// pooled client for any `==` configuration. A custom algorithm that merely shares the built-in
    /// gzip's `"gzip"` value compared equal to it, so one ran on the other's pooled client: a gzip
    /// response was then decoded twice (NIO, then manual dispatch) or not at all, since manual
    /// dispatch is decided per request from the request's own configuration.
    package static func == (_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.disabled, .disabled):
            return true

        case (.enabled(let lAlgorithms, let lLimit), .enabled(let rAlgorithms, let rLimit)):
            guard lLimit == rLimit, lAlgorithms.count == rAlgorithms.count else {
                return false
            }

            return Set(lAlgorithms.map(AlgorithmIdentity.init)) == Set(rAlgorithms.map(AlgorithmIdentity.init))

        default:
            return false
        }
    }

    /// What about an algorithm actually shapes the client built for it.
    private struct AlgorithmIdentity: Hashable {
        let contentEncodingValue: String
        let isNativelyDecodedByNIO: Bool
        let isNativelyDecodedByURLSession: Bool
        let requiresURLSession: Bool

        init(_ algorithm: any Internals.DecompressionAlgorithm) {
            contentEncodingValue = algorithm.contentEncodingValue
            isNativelyDecodedByNIO = algorithm.isNativelyDecodedByNIO
            isNativelyDecodedByURLSession = algorithm.isNativelyDecodedByURLSession
            requiresURLSession = algorithm.requiresURLSession
        }
    }
}
