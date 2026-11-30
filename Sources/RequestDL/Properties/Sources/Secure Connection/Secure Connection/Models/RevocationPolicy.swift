//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// How strictly a peer certificate's revocation status (OCSP/CRL) is checked during the TLS
/// handshake.
///
/// - Important: Reachable under ``Session/Executor/nio``, ``Session/Executor/nioTransportServices``,
/// and ``Session/Executor/urlSession`` on Apple platforms only. NIOSSL/BoringSSL implements no
/// revocation checking of its own, so setting this has no effect at all on Linux.
public enum RevocationPolicy: Sendable, Hashable {

    /// Requires a definitive, verified positive response from OCSP or CRL before trusting the
    /// certificate, failing the handshake outright if that can't be obtained, including when the
    /// revocation responder is simply unreachable.
    ///
    /// - Warning: A certificate from a private authority usually has no revocation source the
    /// system will query, and is then refused at once, without any attempt to reach the responder
    /// its certificate names. Reserve `.strict` for chains whose revocation status you know the
    /// system can obtain.
    case strict

    /// Skips network-based revocation checking (OCSP/CRL fetches) entirely, consulting only
    /// locally cached responses if any, and never fails a handshake over revocation status.
    ///
    /// - Warning: Also disallows network access for intermediate CA issuer (AIA) fetching, not
    /// only revocation checking itself. A chain that depends on that to complete may fail to
    /// validate at all under this policy, independent of revocation status.
    case disabled

    // MARK: - Internal methods

    func build() -> Internals.RevocationPolicy {
        switch self {
        case .strict:
            return .strict
        case .disabled:
            return .disabled
        }
    }
}
