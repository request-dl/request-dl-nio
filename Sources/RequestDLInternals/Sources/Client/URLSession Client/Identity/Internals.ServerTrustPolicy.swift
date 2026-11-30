//
// See LICENSE for this package's licensing information.
//

// The server-trust half of `Internals.URLSessionIdentityPolicy`, pulled out on its own: unlike
// the client-identity half, it needs no client identity, so it can be rebuilt from nothing
// but raw certificate bytes. That's exactly what a `BackgroundDownloadTask` needs to do after
// a relaunch, with no `Internals.SecureConnection` left in memory to resolve from.

#if canImport(Darwin)

import Crypto
import Security

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension Internals {

    package final class ServerTrustPolicy: @unchecked Sendable {

        /// A `Codable`, `NIOSSL`-free snapshot of one `ServerTrustPolicy`: what actually
        /// survives a relaunch. Certificates are carried as raw DER bytes rather than file paths,
        /// since the original source (`.bytes` or `.file`) has already been resolved once by the
        /// time this is built, and a persisted path could stop pointing at the same content (or
        /// anything at all) between one launch and the next.
        package struct Descriptor: Codable, Equatable, Sendable {
            package let trustedRootCertificatesDER: [Data]
            package let verification: Verification
            package let spkiPinning: SPKIPinning?
            package let revocationPolicy: Revocation?

            /// Whether `trustedRootCertificatesDER` replaces the system roots (`TrustRoots`) or
            /// extends them (`AdditionalTrustRoots` alone). `nil` for a descriptor persisted
            /// before this field existed: rebuilt as exclusive, exactly how it was evaluated
            /// when it was written.
            package let trustedRootsAreExclusive: Bool?

            package enum Verification: String, Codable, Equatable, Sendable {
                case none
                case fullVerification
                case noHostnameVerification

                package init(_ verification: Internals.CertificateVerification) {
                    switch verification {
                    case .none:
                        self = .none
                    case .noHostnameVerification:
                        self = .noHostnameVerification
                    case .fullVerification:
                        self = .fullVerification
                    }
                }

                package var internalValue: Internals.CertificateVerification {
                    switch self {
                    case .none: return .none
                    case .fullVerification: return .fullVerification
                    case .noHostnameVerification: return .noHostnameVerification
                    }
                }
            }

            /// Mirrors `Internals.RevocationPolicy`'s two cases: a separate `Codable` enum
            /// rather than making that type itself `Codable`, the same way `SPKIPinning.Policy`
            /// mirrors `Internals.SPKIPinningPolicy` instead of reusing it.
            package enum Revocation: String, Codable, Equatable, Sendable {
                case strict
                case disabled

                package init(_ revocationPolicy: Internals.RevocationPolicy) {
                    switch revocationPolicy {
                    case .strict: self = .strict
                    case .disabled: self = .disabled
                    }
                }

                package var value: Internals.RevocationPolicy {
                    switch self {
                    case .strict: return .strict
                    case .disabled: return .disabled
                    }
                }
            }

            /// SPKI pinning, captured as raw digests rather than `Internals.SPKIHash`, since the
            /// latter type-erases its hash algorithm into a closure that can't survive `Codable`
            /// encoding. `algorithm` is restricted to the three named ones
            /// (`Internals.SPKIHash.KnownAlgorithm`) precisely so a `Descriptor` can recompute the
            /// matching digest of a peer's SPKI bytes after a relaunch with no
            /// `Internals.SecureConnection` in hand. See ``ServerTrustPolicy/resolve(from:)``,
            /// which throws rather than silently dropping a pin it can't capture this way.
            package struct SPKIPinning: Codable, Equatable, Sendable {
                package let pins: [Pin]
                package let policy: Policy

                package struct Pin: Codable, Equatable, Sendable {
                    package let algorithm: Internals.SPKIHash.KnownAlgorithm
                    package let digest: Data

                    package init(algorithm: Internals.SPKIHash.KnownAlgorithm, digest: Data) {
                        self.algorithm = algorithm
                        self.digest = digest
                    }
                }

                package enum Policy: String, Codable, Equatable, Sendable {
                    case strict
                    case audit
                }

                package init(pins: [Pin], policy: Policy) {
                    self.pins = pins
                    self.policy = policy
                }
            }

            package init(
                trustedRootCertificatesDER: [Data],
                verification: Verification,
                spkiPinning: SPKIPinning? = nil,
                revocationPolicy: Revocation? = nil,
                trustedRootsAreExclusive: Bool? = true
            ) {
                self.trustedRootCertificatesDER = trustedRootCertificatesDER
                self.verification = verification
                self.spkiPinning = spkiPinning
                self.revocationPolicy = revocationPolicy
                self.trustedRootsAreExclusive = trustedRootsAreExclusive
            }
        }

        /// Thrown by ``descriptor`` when a configured SPKI pin can't be captured into a
        /// `Descriptor`. Only ever `.unpersistableAlgorithm`, for a pin built with a
        /// `Crypto.HashFunction` other than SHA-256/384/512
        /// (`Internals.SPKIHash.KnownAlgorithm`'s three cases). Live, in-process pinning still
        /// works fine with any such algorithm; only surviving a `BackgroundDownloadTask` relaunch
        /// needs the algorithm to be nameable in `Codable` form.
        package enum DescriptorError: Swift.Error, CustomStringConvertible, Sendable {
            case unpersistableAlgorithm

            package var description: String {
                switch self {
                case .unpersistableAlgorithm:
                    return
                        "SPKI pinning under BackgroundDownloadTask only supports SHA-256, SHA-384, or SHA-512 -- the configured SPKIHash uses a different Crypto.HashFunction, which can't be captured into a Codable descriptor that survives an app relaunch."
                }
            }
        }

        // MARK: - Private properties

        /// The trust-root/SPKI pin decision itself, shared with `Internals.NIOTrustEvaluator`.
        /// This type only owns what's specific to a `URLAuthenticationChallenge`: the `.none`
        /// bypass, and `Descriptor` persistence for `BackgroundDownloadTask`.
        private let evaluation: Internals.DarwinTrustEvaluation
        private let certificateVerification: Internals.CertificateVerification
        private let spkiPinningDescriptor: Descriptor.SPKIPinning?

        /// Set when a descriptor asked for exclusive trust roots and none of them could be read
        /// back. See ``init(descriptor:)``.
        private let refusesEveryServer: Bool

        // MARK: - Inits

        private init(
            trustedRootCertificates: [SecCertificate],
            certificateVerification: Internals.CertificateVerification,
            spkiPins: [Internals.ResolvedSPKIPin],
            spkiPinningIsStrict: Bool,
            spkiPinningDescriptor: Descriptor.SPKIPinning?,
            revocationPolicy: Internals.RevocationPolicy?,
            observer: (any TrustDecisionObserver)?,
            trustedRootsAreExclusive: Bool,
            refusesEveryServer: Bool = false
        ) {
            self.refusesEveryServer = refusesEveryServer
            self.evaluation = Internals.DarwinTrustEvaluation(
                trustRootCertificates: trustedRootCertificates,
                pins: spkiPins,
                isStrict: spkiPinningIsStrict,
                revocationPolicy: revocationPolicy,
                observer: observer,
                trustRootsAreExclusive: trustedRootsAreExclusive
            )
            self.certificateVerification = certificateVerification
            self.spkiPinningDescriptor = spkiPinningDescriptor
        }

        /// Rebuilds a policy from a previously captured ``descriptor``. A certificate that fails
        /// to parse back out of its own DER bytes is dropped rather than thrown; it was already
        /// valid DER when captured (`SecCertificateCopyData` never produces anything else), so
        /// this only happens to a descriptor that was damaged on disk. Trusting one fewer root
        /// than intended fails closed.
        ///
        /// Dropping all of them would not: an exclusive set with no anchor left leaves the system
        /// roots in charge, the opposite of what `TrustRoots` asked for. A policy rebuilt from
        /// such a descriptor refuses every server instead.
        ///
        /// - Note: Never carries a ``TrustDecisionObserver``. `Descriptor` is `Codable`-only, and
        /// an observer is a live object reference with nothing left to reference after a relaunch.
        package convenience init(descriptor: Descriptor) {
            let trustedRootCertificates = descriptor.trustedRootCertificatesDER.compactMap {
                SecCertificateCreateWithData(nil, $0 as CFData)
            }
            let trustedRootsAreExclusive = descriptor.trustedRootsAreExclusive ?? true

            self.init(
                trustedRootCertificates: trustedRootCertificates,
                certificateVerification: descriptor.verification.internalValue,
                spkiPins: (descriptor.spkiPinning?.pins ?? []).map { pin in
                    Internals.ResolvedSPKIPin { spkiDERBytes in
                        Self.constantTimeEquals(Self.digest(spkiDERBytes, algorithm: pin.algorithm), pin.digest)
                    }
                },
                spkiPinningIsStrict: descriptor.spkiPinning?.policy == .strict,
                spkiPinningDescriptor: descriptor.spkiPinning,
                revocationPolicy: descriptor.revocationPolicy?.value,
                observer: nil,
                trustedRootsAreExclusive: trustedRootsAreExclusive,
                refusesEveryServer: trustedRootsAreExclusive && trustedRootCertificates.isEmpty
                    && !descriptor.trustedRootCertificatesDER.isEmpty
            )
        }

        // MARK: - Internal properties

        /// The `Codable` snapshot of this exact policy: everything ``init(descriptor:)`` needs
        /// to rebuild an equivalent one later, with no `Internals.SecureConnection` in hand.
        ///
        /// - Throws: ``DescriptorError/unpersistableAlgorithm`` if `resolve(from:)` was given SPKI
        /// pins built with a `Crypto.HashFunction` other than SHA-256/384/512.
        package func descriptor() throws -> Descriptor {
            if spkiPinningDescriptor == nil, !evaluation.pins.isEmpty {
                // Only reachable via `resolve(from:)`, whose SPKI pins never populated
                // `spkiPinningDescriptor` because at least one used an unnameable algorithm.
                // `init(descriptor:)` always sets `spkiPinningDescriptor` when `spkiPins` is
                // non-empty, so this branch can't fire for an already-rebuilt policy.
                throw DescriptorError.unpersistableAlgorithm
            }

            return Descriptor(
                trustedRootCertificatesDER: evaluation.trustRootCertificates.map { SecCertificateCopyData($0) as Data },
                verification: Descriptor.Verification(certificateVerification),
                spkiPinning: spkiPinningDescriptor,
                revocationPolicy: evaluation.revocationPolicy.map(Descriptor.Revocation.init),
                trustedRootsAreExclusive: evaluation.trustRootsAreExclusive
            )
        }

        // MARK: - Internal methods

        /// Resolves trust roots and SPKI pinning straight from a `SecureConnection`, the same
        /// `Internals.TrustRoots`/`Internals.AdditionalTrustRoots` parsing
        /// `Internals.URLSessionIdentityPolicy` uses for its own server-trust half, shared rather
        /// than duplicated between the two. Every pin's digest is resolved eagerly (base64
        /// decoded, length-checked) here rather than lazily on first challenge, so a malformed pin
        /// throws when the session is configured, not silently on every request afterward.
        package static func resolve(from secureConnection: Internals.SecureConnection) throws -> ServerTrustPolicy {
            var trustedRootCertificates: [SecCertificate] = []

            if let trustRoots = secureConnection.trustRoots {
                trustedRootCertificates += try trustRoots.resolvedDERBytes().map {
                    try RawBytesIdentityBuilder.certificate(fromDER: $0)
                }
            }

            if let additionalTrustRoots = secureConnection.additionalTrustRoots {
                for additionalTrustRoot in additionalTrustRoots {
                    trustedRootCertificates += try additionalTrustRoot.resolvedDERBytes().map {
                        try RawBytesIdentityBuilder.certificate(fromDER: $0)
                    }
                }
            }

            // Same as `NIOTrustEvaluator.resolve(from:)`: an exclusive set with no certificate in it
            // would make `DarwinTrustEvaluation.prepare` skip anchoring and fall back to the system's.
            if secureConnection.trustRootsAreExclusive, trustedRootCertificates.isEmpty {
                throw Internals.EmptyTrustRootsError()
            }

            let isStrict = (secureConnection.tlsPinningPolicy ?? .strict) == .strict

            // Each pin's digest is resolved exactly once here (base64 decoded, length-checked):
            // both `spkiPins` below (the live matcher, re-fetching this same digest per challenge
            // via `matchesSPKI`) and `spkiPinningDescriptor` reuse it, and a malformed pin throws
            // right here rather than lazily on first challenge or first background schedule.
            let resolvedPins: [(pin: Internals.SPKIHash, digest: Data)] = try (secureConnection.tlsPins ?? []).map {
                ($0, try $0.resolvedDigest())
            }

            let spkiPins = resolvedPins.map { resolved in
                Internals.ResolvedSPKIPin { spkiDERBytes in
                    (try? resolved.pin.matchesSPKI(spkiDERBytes)) ?? false
                }
            }

            // `nil` whenever there are no pins at all, or whenever any pin's algorithm isn't one
            // of the three `Internals.SPKIHash.KnownAlgorithm` cases. This is deliberately *not*
            // thrown here: an unnameable algorithm still pins correctly for live, in-process use
            // (`URLSessionClient`), it just can't be captured for a `BackgroundDownloadTask` to
            // rebuild after a relaunch. `descriptor()` is what throws, and only if it's actually
            // called with pins present but nothing capturable.
            let spkiPinningDescriptor: Descriptor.SPKIPinning? = {
                guard !resolvedPins.isEmpty else { return nil }

                var pins: [Descriptor.SPKIPinning.Pin] = []
                for resolved in resolvedPins {
                    guard let algorithm = resolved.pin.knownAlgorithm else { return nil }
                    pins.append(.init(algorithm: algorithm, digest: resolved.digest))
                }
                return Descriptor.SPKIPinning(pins: pins, policy: isStrict ? .strict : .audit)
            }()

            return ServerTrustPolicy(
                trustedRootCertificates: trustedRootCertificates,
                certificateVerification: secureConnection.certificateVerification ?? .fullVerification,
                spkiPins: spkiPins,
                spkiPinningIsStrict: isStrict,
                spkiPinningDescriptor: spkiPinningDescriptor,
                revocationPolicy: secureConnection.revocationPolicy,
                observer: secureConnection.trustDecisionObserver,
                trustedRootsAreExclusive: secureConnection.trustRootsAreExclusive
            )
        }

        /// Answers a server-trust challenge. Anything else (client-certificate, or any other
        /// authentication method) defers to the system's default handling; this type only ever
        /// speaks to the server side of a handshake.
        package func handle(
            challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard
                challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                let serverTrust = challenge.protectionSpace.serverTrust
            else {
                completionHandler(.performDefaultHandling, nil)
                return
            }

            if case .none = certificateVerification {
                // Mirrors NIOSSL's `CertificateVerification.none`: deliberately unsafe,
                // opt-in only. SPKI pins, like every other check below, don't apply here either:
                // `.none` means trust evaluation itself was opted out of.
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }

            if isTrusted(serverTrust) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        /// The accept/reject decision for `serverTrust`, under every setting but
        /// `.none`, which `handle` answers before evaluating anything.
        package func isTrusted(_ serverTrust: SecTrust) -> Bool {
            guard !refusesEveryServer else {
                evaluation.observer?(TrustDecision(isTrusted: false, pinsMatched: nil))
                return false
            }

            evaluation.prepare(
                serverTrust,
                skipsHostnameVerification: certificateVerification == .noHostnameVerification
            )

            var evaluationError: CFError?
            let chainIsTrusted = SecTrustEvaluateWithError(serverTrust, &evaluationError)

            // `.audit` accepts a mismatch (or a leaf the SPKI bytes couldn't even be extracted
            // from) anyway, on the assumption this is a deliberate debugging/migration window
            // rather than production traffic.
            return evaluation.evaluate(chain: serverTrust, chainIsTrusted: chainIsTrusted)
        }

        // MARK: - Private methods

        private static func digest(_ data: Data, algorithm: Internals.SPKIHash.KnownAlgorithm) -> Data {
            switch algorithm {
            case .sha256: return Data(SHA256.hash(data: data))
            case .sha384: return Data(SHA384.hash(data: data))
            case .sha512: return Data(SHA512.hash(data: data))
            }
        }

        /// Same rationale and shape as `Internals.SPKIHash.matchesSPKI`: a length or byte
        /// mismatch here should not be distinguishable by timing from a match, which plain
        /// `Data.==` would allow by bailing out on the first differing byte.
        private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
            guard lhs.count == rhs.count else {
                return false
            }

            var difference: UInt8 = 0
            for (byte1, byte2) in zip(lhs, rhs) {
                difference |= byte1 ^ byte2
            }
            return difference == 0
        }

    }
}

#endif
