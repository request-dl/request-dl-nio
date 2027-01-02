//
// See LICENSE for this package's licensing information.
//

/// Observes each TLS trust-evaluation decision a secure connection makes, for observability or
/// security-audit logging. A ``TrustDecision`` has already been decided by the time this is
/// called, and nothing the observer does can change it.
///
/// - Important: Setting an observer is not neutral on `.nio` on Apple platforms: it moves the chain
/// check from BoringSSL to Security.framework, which disagrees with BoringSSL on a few certificates
/// (see "Adding a secure connection protocol" in the documentation).
///
/// It fires only when a trust decision is evaluated through RequestDL's own logic rather than the
/// TLS backend's native path:
///
/// - `.urlSession`: every server-trust challenge, except under ``CertificateVerification/none``,
///   where the server is accepted without an evaluation.
/// - `.nio` and `.nioTransportServices`: only when something requires RequestDL's evaluator (SPKI
///   pinning, `verification(_:)` set to skip hostname verification, `revocationPolicy(_:)` on
///   Apple platforms, additional trust roots, or the observer itself). On `.nio` it never fires
///   under ``CertificateVerification/none``.
///
/// On `.nio`, and on `.nioTransportServices` through a proxy (which uses NIOSSL too), the decision
/// covers the chain, the revocation status and the pins, not the host name. NIOSSL checks the name
/// after the observer is called, so a certificate for another host can be reported as trusted and
/// the connection still refused. A refused handshake on `.nio` is retried until the connect
/// timeout, and each attempt is reported.
///
/// The observer is called off the caller's context: on a serial queue per client on Apple
/// platforms, on the `URLSession` delegate queue under `.urlSession`, and from a task elsewhere.
/// Return quickly, since a slow observer holds up the other handshakes of the same client.
public protocol TrustDecisionObserver: Sendable, AnyObject {

    ///
    /// Called once per evaluated peer certificate chain, right after its accept/reject decision
    /// has been made.
    ///
    /// - Parameter decision: The trust decision that was just made.
    ///
    func callAsFunction(_ decision: TrustDecision)
}
