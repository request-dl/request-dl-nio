//
// See LICENSE for this package's licensing information.
//

/// A snapshot of one TLS trust evaluation's outcome, handed to a configured
/// ``TrustDecisionObserver`` right after a peer certificate chain has been evaluated. Purely
/// informational, produced *after* the accept/reject decision it describes has already been made.
public struct TrustDecision: Sendable, Equatable {

    /// Whether RequestDL's evaluation trusted the peer's certificate chain.
    ///
    /// On `.urlSession`, and on `.nioTransportServices` without a proxy, it is the outcome the
    /// connection acts on. On `.nio` it covers the chain, the revocation status and the pins, but not the host name,
    /// which NIOSSL checks afterwards: a `true` there can still end in a refused connection. See
    /// ``TrustDecisionObserver``.
    public let isTrusted: Bool

    /// Whether SPKI pinning was configured for this connection and, if so, whether the presented
    /// chain matched one of the configured pins. `nil` when no pins were configured at all, in
    /// which case `isTrusted` reflects chain validity alone.
    public let pinsMatched: Bool?

    package init(isTrusted: Bool, pinsMatched: Bool?) {
        self.isTrusted = isTrusted
        self.pinsMatched = pinsMatched
    }
}
