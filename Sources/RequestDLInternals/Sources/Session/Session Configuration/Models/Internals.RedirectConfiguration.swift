//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)
import AsyncHTTPClient
#endif

extension Internals {

    package enum RedirectConfiguration: Sendable {

        case disallow
        case follow(max: Int, allowCycles: Bool)

        /// Redirects are handed to a pluggable ``Internals/RedirectStrategy``. There is no
        /// built-in redirect-count/cycle limit in this mode: it replaces, not composes with,
        /// `.follow`'s limits, mirroring `AsyncHTTPClient.HTTPClient.Configuration
        /// .RedirectConfiguration.strategy(_:)`, which this bridges to for the NIO executor. See
        /// `RequestDL.RedirectStrategy` for why.
        case strategy(any Internals.RedirectStrategy)

        // MARK: - Internal methods

        /// How many redirects a session that declares no redirect configuration follows: the number
        /// `URLSession` itself stops at, and OkHttp and the Fetch standard too. AsyncHTTPClient's own
        /// default is 5, which a chain of SSO, tracker or locale hops can pass.
        package static let defaultMaximum = 20

        /// What a session that declares no redirect configuration follows, on every executor.
        package static let `default`: Self = .follow(max: defaultMaximum, allowCycles: false)

        #if canImport(NIOCore)
        /// - Parameter urlOverrides: The rules each hop is rewritten with before it is followed.
        /// Empty (the default) follows every `Location` as the server wrote it. Not applied to
        /// `.disallow`, which follows nothing.
        /// - Parameter hiddenHeaders: The headers each hop is stripped of besides the ones every
        /// redirect to another origin loses. See ``Internals/RedirectHiddenHeaders``.
        package func build(
            urlOverrides: Internals.URLOverrides = .init(),
            hiddenHeaders: Internals.RedirectHiddenHeaders = .init()
        ) -> HTTPClient.Configuration.RedirectConfiguration {
            switch self {
            case .disallow:
                return .disallow
            case .follow(let max, let allowCycles):
                // Not `.follow(max:allowCycles:)`: see ``Internals/NIOFollowRedirectStrategy``.
                return .strategy(
                    Internals.NIOFollowRedirectStrategy(
                        max: max,
                        allowCycles: allowCycles,
                        urlOverrides: urlOverrides,
                        hiddenHeaders: hiddenHeaders
                    )
                )
            case .strategy(let strategy):
                return .strategy(
                    Internals.NIORedirectStrategyAdapter(
                        strategy: strategy,
                        urlOverrides: urlOverrides,
                        hiddenHeaders: hiddenHeaders
                    )
                )
            }
        }
        #endif
    }
}

// MARK: - Equatable

// `.strategy` carries an existential with no meaningful notion of equality, so, like `NaN`,
// a `.strategy` value is never equal to any other value, including another `.strategy`. This is
// deliberate, matching AsyncHTTPClient's own `RedirectConfiguration.Mode`: a `Session` carrying a
// `.strategy` never matches a previously pooled client's `Internals.Session.Configuration` by
// equality (see ``Internals/RedirectStrategy``/`RequestDL.RedirectStrategy`'s own doc comment for
// the connection-pooling consequence), so every resolution gets a fresh client.
extension Internals.RedirectConfiguration: Equatable {

    package static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.disallow, .disallow):
            return true
        case (.follow(let lhsMax, let lhsAllowCycles), .follow(let rhsMax, let rhsAllowCycles)):
            return lhsMax == rhsMax && lhsAllowCycles == rhsAllowCycles
        default:
            return false
        }
    }
}

// MARK: - Hashable

extension Internals.RedirectConfiguration: Hashable {

    package func hash(into hasher: inout Hasher) {
        switch self {
        case .disallow:
            hasher.combine(0)
        case .follow(let max, let allowCycles):
            hasher.combine(1)
            hasher.combine(max)
            hasher.combine(allowCycles)
        case .strategy:
            hasher.combine(2)
        }
    }
}
