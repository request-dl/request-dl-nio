//
// See LICENSE for this package's licensing information.
//

// `Internals.NIOTrustEvaluator` only exists under `canImport(NIOCore)`; `.urlSession` has its
// own separate trust-evaluation path (`Internals.DarwinTrustEvaluation`/`ServerTrustPolicy`).
#if canImport(NIOCore)

import Crypto
import NIOCore
import NIOPosix
import NIOSSL
import Testing

#if canImport(Darwin)
import Security
#else
import Foundation
import X509
#endif

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// Tests `Internals.NIOTrustEvaluator` against a real, `openssl`-generated and
/// `openssl verify`-checked three-level certificate chain (root CA -> intermediate CA -> leaf),
/// not mocks, so a broken chain genuinely fails to validate and a matching SPKI pin genuinely
/// hashes to the configured digest. Covers the behavior this type exists for: pinning the
/// intermediate (not just the leaf) matches, a pin mismatch only rejects under `.strict`, and a
/// broken chain rejects unconditionally regardless of policy.
struct InternalsNIOTrustEvaluatorTests {

    @Test
    func resolve_whenNothingConfigured_returnsNil() throws {
        // Given: SPKI pinning is the trigger this file's own chain-validation tests exercise,
        // but it's not the only one: on Darwin, `additionalTrustRoots`/`.noHostnameVerification`
        // alone also install this evaluator (see `InternalsSecureConnectionTests`'s
        // `secureConnection_whenNetworkFrameworkReachableFieldSet_remainsCompatible` for that).
        // With none of the three configured at all, though, no custom verification is installed,
        // so the TLS backend's own native trust-root handling stays untouched.
        let secureConnection = Internals.SecureConnection()

        // Then
        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) == nil)
    }

    /// `.verification(.none)` opts out of trust evaluation under `.nio` and `.urlSession`. The
    /// Network.framework executor used to evaluate the chain anyway for any of these, and reject a
    /// server the other two accept.
    @Test
    func resolve_whenVerificationIsNone_installsNothingForAdditionalRootsRevocationOrObserver() throws {
        var additionalRoots = Internals.SecureConnection()
        additionalRoots.certificateVerification = Internals.CertificateVerification.none
        additionalRoots.additionalTrustRoots = [.certificates([])]

        var revocation = Internals.SecureConnection()
        revocation.certificateVerification = Internals.CertificateVerification.none
        revocation.revocationPolicy = .strict

        var observed = Internals.SecureConnection()
        observed.certificateVerification = Internals.CertificateVerification.none
        observed.trustDecisionObserver = NoOpTrustDecisionObserver()

        #expect(try Internals.NIOTrustEvaluator.resolve(from: additionalRoots) == nil)
        #expect(try Internals.NIOTrustEvaluator.resolve(from: revocation) == nil)
        #expect(try Internals.NIOTrustEvaluator.resolve(from: observed) == nil)
    }

    /// Pins are the exception: they are still enforced under `.none` where the executor can (see
    /// `SPKIPinning`), and `Resolve` warns about the combination.
    @Test
    func resolve_whenVerificationIsNoneWithPins_stillInstallsEvaluator() throws {
        var secureConnection = Internals.SecureConnection()
        secureConnection.certificateVerification = Internals.CertificateVerification.none
        secureConnection.tlsPins = [.init(source: .base64String(Self.unrelatedPinBase64), algorithm: SHA256.self)]

        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) != nil)
    }

    /// `TrustRoots` replaces the system's roots. On Darwin an empty anchor list makes the
    /// evaluator skip anchoring, which would hand trust back to the system's roots, so an
    /// exclusive set with nothing in it is rejected instead of being evaluated.
    @Test
    func resolve_whenExclusiveTrustRootsResolveToNothing_throws() throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .certificates([])
        secureConnection.tlsPins = [.init(source: .base64String(Self.unrelatedPinBase64), algorithm: SHA256.self)]

        // Then
        #expect(throws: Internals.EmptyTrustRootsError.self) {
            _ = try Internals.NIOTrustEvaluator.resolve(from: secureConnection)
        }
    }

    @Test
    func resolve_whenOnlyAdditionalTrustRootsAreEmpty_stillInstallsEvaluator() throws {
        // Given: additional roots extend the system's, so an empty list is not an error.
        var secureConnection = Internals.SecureConnection()
        secureConnection.additionalTrustRoots = [.certificates([])]
        secureConnection.tlsPins = [.init(source: .base64String(Self.unrelatedPinBase64), algorithm: SHA256.self)]

        // Then
        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) != nil)
    }

    #if canImport(Darwin)
    @Test
    func resolve_whenOnlyRevocationPolicyConfigured_installsEvaluator() throws {
        // Given: NIOSSL/BoringSSL implements no revocation checking of its own, so this only
        // ever installs the custom-verification evaluator on Darwin, the same way
        // `additionalTrustRoots`/`.noHostnameVerification` alone do (see
        // `resolve_whenNothingConfigured_returnsNil` above).
        var secureConnection = Internals.SecureConnection()
        secureConnection.revocationPolicy = .strict

        // Then
        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) != nil)
    }

    private final class NoOpTrustDecisionObserver: TrustDecisionObserver, @unchecked Sendable {
        func callAsFunction(_ decision: TrustDecision) {}
    }

    @Test
    func resolve_whenOnlyObserverConfigured_installsEvaluator() throws {
        // Given: the observer alone is a reason to install custom verification on Darwin, even
        // with every other trigger left at its default.
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustDecisionObserver = NoOpTrustDecisionObserver()

        // Then
        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) != nil)
    }
    #endif

    /// The server-auth `extendedKeyUsage` check, on whichever platform evaluator this compiles
    /// against:
    ///
    /// - On Darwin, `NIOTrustEvaluator+Darwin`'s plain (non-Network.framework)
    ///   `tlsCustomVerification` closure builds its from-scratch `SecTrust` with a real SSL
    ///   policy rather than `SecPolicyCreateBasicX509()`, a bare chain-of-trust policy with no
    ///   purpose/EKU checks at all. The closure always passes `skipsHostnameVerification: false`
    ///   to `DarwinTrustEvaluation.prepare`, so that method's own policy swap to a real SSL
    ///   policy never triggers there (its `skipsHostnameVerification` branch never runs, and its
    ///   `revocationPolicy` branch only *appends* to the existing, still-EKU-less array). A
    ///   certificate lacking the server-auth `extendedKeyUsage` must therefore be rejected by the
    ///   policy itself, as on the `.urlSession`/Network.framework paths. See
    ///   `InternalsDarwinTrustEvaluationTests`'s
    ///   `prepare_whenSkipsHostnameVerification_stillEnforcesServerAuthExtendedKeyUsage`, which
    ///   covers the same check for the Network.framework closure.
    /// - Off Darwin, `NIOTrustEvaluator+Portable`'s `tlsCustomVerification` closure validates
    ///   with `swift-certificates`' `RFC5280Policy` alone, which deliberately doesn't check
    ///   purpose/EKU either (chain building, signature, validity period, basic constraints only).
    ///   Installing this evaluator replaces BoringSSL's own default verification, which does
    ///   enforce the `ssl_server` purpose, so `ServerAuthExtendedKeyUsagePolicy` is composed
    ///   alongside `RFC5280Policy` to close that gap.
    @Test
    func tlsCustomVerification_whenLeafLacksServerAuthExtendedKeyUsage_rejects() async throws {
        // Given: `Self.ekuClientOnlyLeafPEM`, chaining to (not self-signed as) `Self.ekuRootPEM`,
        // deliberately not this file's shared self-signed `rootPEM`/`Certificates(.pem)
        // .client()`-style single-node fixture. `BasicConstraintsPolicy` special-cases a
        // self-signed cert presented as the end-entity: it requires that cert to be marked as a
        // CA, which would reject it before this test's own `ServerAuthExtendedKeyUsagePolicy`
        // check is ever reached, making the test pass for the wrong reason. A real two-level chain
        // sidesteps that special case entirely, isolating this test to the EKU check alone.
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .certificates([.init(Array(Self.ekuRootPEM.utf8), format: .pem)])
        // An unrelated pin under `.audit` installs the evaluator without making the outcome
        // depend on a pin match (already covered by `tlsCustomVerification_whenPinMismatch...`
        // above) or on network-dependent revocation checking, isolating this test to the EKU
        // check alone.
        secureConnection.tlsPins = [.init(source: .base64String(Self.unrelatedPinBase64), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .audit

        let evaluator = try #require(try Internals.NIOTrustEvaluator.resolve(from: secureConnection))
        let certificate = try NIOSSLCertificate(bytes: Array(Self.ekuClientOnlyLeafPEM.utf8), format: .pem)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let promise = group.next().makePromise(of: NIOSSLVerificationResult.self)

        // When
        evaluator.tlsCustomVerification([certificate], promise)

        // Then
        let result = try await promise.futureResult.get()
        try await group.shutdownGracefully()

        #expect(result == .failed)
    }

    #if os(macOS)
    /// `additionalTrustRoots` alone installs this evaluator's Network.framework closure on
    /// Darwin (Network.framework has no native way to see them). Those roots are *additional*:
    /// a chain the system already trusts must keep validating, exactly as it does under plain
    /// NIOSSL, where `TLSConfiguration.additionalTrustRoots` extends the default store.
    @Test
    func tlsCustomVerificationNetworkFramework_whenOnlyAdditionalTrustRoots_stillTrustsSystemRoots() async throws {
        // Given
        let pemBytes = try Array(Data(contentsOf: Certificates(.pem).server().certificateURL))
        var secureConnection = Internals.SecureConnection()
        secureConnection.additionalTrustRoots = [.certificates([.init(pemBytes, format: .pem)])]

        let evaluator = try #require(try Internals.NIOTrustEvaluator.resolve(from: secureConnection))
        let trust = try systemTrustedTrust()

        // When
        let isTrusted = await withCheckedContinuation { continuation in
            evaluator.tlsCustomVerificationNetworkFramework(trust) { continuation.resume(returning: $0) }
        }

        // Then
        #expect(isTrusted)
    }

    /// `trustRoots`, by contrast, replaces the system roots.
    @Test
    func tlsCustomVerificationNetworkFramework_whenTrustRootsConfigured_rejectsSystemRoots() async throws {
        // Given
        let pemBytes = try Array(Data(contentsOf: Certificates(.pem).server().certificateURL))
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .certificates([.init(pemBytes, format: .pem)])
        secureConnection.revocationPolicy = .disabled

        let evaluator = try #require(try Internals.NIOTrustEvaluator.resolve(from: secureConnection))
        let trust = try systemTrustedTrust()

        // When
        let isTrusted = await withCheckedContinuation { continuation in
            evaluator.tlsCustomVerificationNetworkFramework(trust) { continuation.resume(returning: $0) }
        }

        // Then
        #expect(!isTrusted)
    }

    /// A self-signed system root that evaluates as trusted with no custom anchors, offline.
    private func systemTrustedTrust() throws -> SecTrust {
        var anchors: CFArray?
        try #require(SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess)

        for root in try #require(anchors as? [SecCertificate]) {
            var probe: SecTrust?
            guard SecTrustCreateWithCertificates(root, SecPolicyCreateBasicX509(), &probe) == errSecSuccess,
                let probe
            else { continue }
            SecTrustSetNetworkFetchAllowed(probe, false)

            guard SecTrustEvaluateWithError(probe, nil) else { continue }

            var fresh: SecTrust?
            _ = SecTrustCreateWithCertificates(root, SecPolicyCreateBasicX509(), &fresh)
            let trust = try #require(fresh)
            SecTrustSetNetworkFetchAllowed(trust, false)
            return trust
        }

        Issue.record("No system root evaluates as trusted offline")
        throw CancellationError()
    }
    #endif

    #if !canImport(Darwin)
    /// Linux/other-only: `resolve(from:)`'s portable branch must also install the evaluator for
    /// a `trustDecisionObserver` configured with no pins, like its Darwin sibling above, instead
    /// of guarding on `!tlsPins.isEmpty` alone. A caller wiring `.trustDecisionObserver(_:)` as
    /// an audit/observability hook with no pinning configured would otherwise get it invoked on
    /// every Darwin executor but silently never at all off Darwin: `makePortableEvaluator`
    /// already calls `observer` unconditionally on every branch, so the only thing missing would
    /// be installing the evaluator in the first place. Can't be exercised on Darwin-only
    /// development machines (no non-Darwin toolchain available), so it is left for CI to run.
    private final class NoOpTrustDecisionObserver: TrustDecisionObserver, @unchecked Sendable {
        func callAsFunction(_ decision: TrustDecision) {}
    }

    @Test
    func resolve_whenOnlyObserverConfigured_installsEvaluator() throws {
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustDecisionObserver = NoOpTrustDecisionObserver()

        // Then
        #expect(try Internals.NIOTrustEvaluator.resolve(from: secureConnection) != nil)
    }

    private struct BundleReadFailure: Error {}

    /// A failed first read of the system CA bundle (file missing, unreadable or half written at
    /// that moment) must not leave every later evaluator without system roots for the rest of
    /// the process: the next one retries, and a success from then on is kept.
    @Test
    func systemCertificatesCache_whenFirstReadFails_retriesAndThenCaches() throws {
        // Given
        let cache = Internals.NIOTrustEvaluator.SystemCertificatesCache()
        let root = try Certificate(pemEncoded: Self.rootPEM)
        var loads = 0

        // When
        let failed = cache.certificates {
            loads += 1
            throw BundleReadFailure()
        }
        let recovered = cache.certificates {
            loads += 1
            return [root]
        }
        let cached = cache.certificates {
            loads += 1
            throw BundleReadFailure()
        }

        // Then
        #expect(failed.isEmpty)
        #expect(recovered == [root])
        #expect(cached == [root])
        #expect(loads == 2)
    }

    /// A read that completes but finds no certificates (no bundle at any known path, an empty
    /// directory) is not a usable trust store either, so it is retried instead of cached.
    @Test
    func systemCertificatesCache_whenReadFindsNoCertificates_isNotCached() throws {
        // Given
        let cache = Internals.NIOTrustEvaluator.SystemCertificatesCache()
        let root = try Certificate(pemEncoded: Self.rootPEM)

        // When
        let empty = cache.certificates { [] }
        let loaded = cache.certificates { [root] }

        // Then
        #expect(empty.isEmpty)
        #expect(loaded == [root])
    }

    /// The speed-up for the success case: once read, the bundle is not parsed again.
    @Test
    func systemCertificatesCache_whenReadSucceeds_loadsOnlyOnce() throws {
        // Given
        let cache = Internals.NIOTrustEvaluator.SystemCertificatesCache()
        let root = try Certificate(pemEncoded: Self.rootPEM)
        var loads = 0

        // When
        let results = (0..<3).map { _ in
            cache.certificates {
                loads += 1
                return [root]
            }
        }

        // Then
        #expect(results == [[root], [root], [root]])
        #expect(loads == 1)
    }

    #if !os(Android)
    /// A system with a directory of certificates and no bundle file still has system roots:
    /// NIOSSL loads the directory, so the evaluator must too. A file that is not PEM is skipped,
    /// and a certificate under two names (a hashed link next to its file) is kept once.
    @Test
    func systemDefaultCertificates_whenOnlyADirectoryExists_readsEveryCertificateInIt() throws {
        // Given
        let directory = temporaryDirectoryURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data(Self.rootPEM.utf8).write(to: directory.appendingPathComponent("root.pem"))
        try Data(Self.rootPEM.utf8).write(to: directory.appendingPathComponent("0a1b2c3d.0"))
        try Data(Self.intermediatePEM.utf8).write(to: directory.appendingPathComponent("intermediate.pem"))
        try Data("not a certificate".utf8).write(to: directory.appendingPathComponent("README"))

        // When
        let certificates = try Internals.NIOTrustEvaluator.systemDefaultCertificates(
            fileSearchPaths: [directory.appendingPathComponent("missing-bundle.crt").path],
            directorySearchPaths: [directory.path]
        )

        // Then
        #expect(
            Set(certificates)
                == [try Certificate(pemEncoded: Self.rootPEM), try Certificate(pemEncoded: Self.intermediatePEM)]
        )
    }

    /// The bundle file, when there is one, is what NIOSSL reads first, and is enough.
    @Test
    func systemDefaultCertificates_whenABundleFileExists_readsIt() throws {
        // Given
        let directory = temporaryDirectoryURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bundle = directory.appendingPathComponent("bundle.crt")
        try Data(Self.rootPEM.utf8).write(to: bundle)
        try Data(Self.intermediatePEM.utf8).write(to: directory.appendingPathComponent("intermediate.pem"))

        // When
        let certificates = try Internals.NIOTrustEvaluator.systemDefaultCertificates(
            fileSearchPaths: [bundle.path],
            directorySearchPaths: [directory.path]
        )

        // Then
        #expect(certificates == [try Certificate(pemEncoded: Self.rootPEM)])
    }
    #endif
    #endif

    @Test
    func tlsCustomVerification_whenPinningLeaf_acceptsChain() async throws {
        try await assertVerification(pinningBase64: Self.leafSPKIPinBase64, expectVerified: true)
    }

    @Test
    func tlsCustomVerification_whenPinningIntermediate_acceptsChain() async throws {
        // The whole point of leaf+intermediate pinning (OWASP's recommended backup-pin practice):
        // a pin on the intermediate, which rotates far less often than the leaf, matches too.
        try await assertVerification(pinningBase64: Self.intermediateSPKIPinBase64, expectVerified: true)
    }

    @Test
    func tlsCustomVerification_whenPinMismatchUnderStrictPolicy_rejects() async throws {
        try await assertVerification(pinningBase64: Self.unrelatedPinBase64, policy: .strict, expectVerified: false)
    }

    @Test
    func tlsCustomVerification_whenPinMismatchUnderAuditPolicy_stillAccepts() async throws {
        try await assertVerification(pinningBase64: Self.unrelatedPinBase64, policy: .audit, expectVerified: true)
    }

    @Test
    func tlsCustomVerification_whenTrustRootNotConfigured_rejectsRegardlessOfPolicy() async throws {
        // The self-signed test root isn't in the real system trust store, so chain validation
        // itself fails when it's never installed as a trust anchor here, and that must reject
        // even under `.audit`, which only ever relaxes a *pin* mismatch, never a broken chain.
        try await assertVerification(
            pinningBase64: Self.leafSPKIPinBase64,
            policy: .audit,
            includeTrustRoot: false,
            expectVerified: false
        )
    }

    // MARK: - Private methods

    private func assertVerification(
        pinningBase64: String,
        policy: Internals.SPKIPinningPolicy = .strict,
        includeTrustRoot: Bool = true,
        expectVerified: Bool
    ) async throws {
        var secureConnection = Internals.SecureConnection()
        if includeTrustRoot {
            secureConnection.trustRoots = .certificates([.init(Array(Self.rootPEM.utf8), format: .pem)])
        }
        secureConnection.tlsPins = [.init(source: .base64String(pinningBase64), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = policy

        let evaluator = try #require(try Internals.NIOTrustEvaluator.resolve(from: secureConnection))

        let leaf = try NIOSSLCertificate(bytes: Array(Self.leafPEM.utf8), format: .pem)
        let intermediate = try NIOSSLCertificate(bytes: Array(Self.intermediatePEM.utf8), format: .pem)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let promise = group.next().makePromise(of: NIOSSLVerificationResult.self)

        evaluator.tlsCustomVerification([leaf, intermediate], promise)

        let result = try await promise.futureResult.get()
        try await group.shutdownGracefully()

        #expect((result == .certificateVerified) == expectVerified)
    }

    // MARK: - Test fixtures
    //
    // A real chain, generated with openssl and confirmed with `openssl verify -CAfile root.crt
    // -untrusted intermediate.crt leaf.crt` before being pasted in here. Root and intermediate
    // are P-256, the intermediate has `basicConstraints=critical,CA:TRUE,pathlen:0`, and the leaf
    // has `basicConstraints=critical,CA:FALSE` with `extendedKeyUsage=serverAuth`.

    private static let rootPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBMDCB2AIJAJn1z1LZ3C5OMAoGCCqGSM49BAMCMCExHzAdBgNVBAMMFlJlcXVl
        c3RETCBUZXN0IFJvb3QgQ0EwHhcNMjYwOTA4MjI0MjUzWhcNMzYwOTA1MjI0MjUz
        WjAhMR8wHQYDVQQDDBZSZXF1ZXN0REwgVGVzdCBSb290IENBMFkwEwYHKoZIzj0C
        AQYIKoZIzj0DAQcDQgAEoF93a/3YNMpbMWInI3+vSci+u8AOQ/U/UkYkqSaB1gzm
        0jPvRqtVxO84OT+l+7rsjMtr3Bq7pQNi3pVJvZYsZTAKBggqhkjOPQQDAgNHADBE
        AiBRoOg8Bc4+QBFM+WF/ISad8cbUPYYpokhcOb9NAaDTRQIgZa8nv6eTKug1jLEc
        ZfhyirOmWGAvNaGKd1f0Nsg3fV0=
        -----END CERTIFICATE-----
        """

    private static let intermediatePEM = """
        -----BEGIN CERTIFICATE-----
        MIIBZjCCAQ2gAwIBAgIJAMSyavHobm5wMAoGCCqGSM49BAMCMCExHzAdBgNVBAMM
        FlJlcXVlc3RETCBUZXN0IFJvb3QgQ0EwHhcNMjYwOTA4MjI0MjUzWhcNMzEwOTA3
        MjI0MjUzWjApMScwJQYDVQQDDB5SZXF1ZXN0REwgVGVzdCBJbnRlcm1lZGlhdGUg
        Q0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAT5bjXBe2Yy0yokxdnPtb15xXuY
        qe0uXVrkbJ68tWzZFvddbSdbzBTBl+JtJM5EzTtq+UdrYSn9NrlaejoTRSm8oyYw
        JDASBgNVHRMBAf8ECDAGAQH/AgEAMA4GA1UdDwEB/wQEAwIBBjAKBggqhkjOPQQD
        AgNHADBEAiBZu3vsZhCHabe7HEg1G+ihwpUB9CqxBtU6dkUYt1lsFAIgPgEoFhv8
        4OxDy7akMrmhjYF8tss+3Egp2chJHt7HjoI=
        -----END CERTIFICATE-----
        """

    private static let leafPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBjjCCATOgAwIBAgIJAI7yfkO2eqn0MAoGCCqGSM49BAMCMCkxJzAlBgNVBAMM
        HlJlcXVlc3RETCBUZXN0IEludGVybWVkaWF0ZSBDQTAeFw0yNjA5MDgyMjQyNTNa
        Fw0yODEyMTEyMjQyNTNaMBsxGTAXBgNVBAMMEGxlYWYuZXhhbXBsZS5jb20wWTAT
        BgcqhkjOPQIBBggqhkjOPQMBBwNCAATJWysghI3r7ZYFneo8Dnvp8PcCgg97NYsR
        +74XzDpHLTiqSohx+D0v2G0vvGP7kmAxrrtoO8RyD2ne2bQAhPaxo1IwUDAMBgNV
        HRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcDATAb
        BgNVHREEFDASghBsZWFmLmV4YW1wbGUuY29tMAoGCCqGSM49BAMCA0kAMEYCIQCl
        mCofAAWSYQ7ePRnKPgMY+SIIj0rdmKZglhiNYCvrsQIhALJVr92AyseZbc4Mkopg
        L8EpopmdnbqqsW7jzb1SL9mC
        -----END CERTIFICATE-----
        """

    /// `openssl x509 -in leaf.crt -pubkey -noout | openssl pkey -pubin -outform der | openssl
    /// dgst -sha256 -binary | base64`, computed independently of any code under test.
    private static let leafSPKIPinBase64 = "IikJpHu0p+Tm4dpFCXRFXMkLLYsRjwePLjgvHYMYnJw="

    /// Same recipe as `leafSPKIPinBase64`, run against `intermediate.crt`.
    private static let intermediateSPKIPinBase64 = "0715ggkh3Sde/vilUaD01AjS05rQT2NopWpK584Krrc="

    /// `openssl rand -base64 32`, doesn't match any certificate in the chain, on purpose.
    private static let unrelatedPinBase64 = "tH0BF9jVlk3y2e1huTk41UtsPgrhf4cFbJLczhAfH3g="

    // A second, independent two-level chain for
    // `tlsCustomVerification_whenLeafLacksServerAuthExtendedKeyUsage_rejects` alone: a
    // `basicConstraints=critical,CA:TRUE` self-signed root, and a
    // `basicConstraints=critical,CA:FALSE` leaf it signs with `extendedKeyUsage=clientAuth`
    // (deliberately not `serverAuth`). Generated with openssl and confirmed with
    // `openssl verify -CAfile root.crt leaf.crt` before being pasted in here.

    private static let ekuRootPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBZDCCAQqgAwIBAgIJAPJmiONULL1OMAoGCCqGSM49BAMCMCUxIzAhBgNVBAMM
        GlJlcXVlc3RETCBUZXN0IEVLVSBSb290IENBMB4XDTI2MDkyMzE0MjMzNVoXDTM2
        MDkyMDE0MjMzNVowJTEjMCEGA1UEAwwaUmVxdWVzdERMIFRlc3QgRUtVIFJvb3Qg
        Q0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAARA1dC+sqsGD8uabeMd9r6xLM9P
        zxJaMyHyQukggULwH++Ogp3uO1SS8BUK2aLFEWhSoGHkjKeu9RCG1JVji/QkoyMw
        ITAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggqhkjOPQQDAgNI
        ADBFAiEA4lBoNdR9O3UAVeom67HRsrFtFvuTiaHgLnndEejSymECICVqoKZY9CAQ
        RQcuRbUoMLU5gDggALPnsIlXDokO4arb
        -----END CERTIFICATE-----
        """

    private static let ekuClientOnlyLeafPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBhzCCAS2gAwIBAgIJAJXNMtWKYP9CMAoGCCqGSM49BAMCMCUxIzAhBgNVBAMM
        GlJlcXVlc3RETCBUZXN0IEVLVSBSb290IENBMB4XDTI2MDkyMzE0MjMzNVoXDTI4
        MTIwMTE0MjMzNVowIjEgMB4GA1UEAwwXY2xpZW50LW9ubHkuZXhhbXBsZS5jb20w
        WTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATkaTT1ciPvQcY77iN2rtuD6EkPKFu2
        cx9b8SzOXNMuAmc/pQGEQrYCEHFsgrxJHCTnheAdr77qPcTm2lrVL5Ggo0kwRzAM
        BgNVHRMBAf8EAjAAMBMGA1UdJQQMMAoGCCsGAQUFBwMCMCIGA1UdEQQbMBmCF2Ns
        aWVudC1vbmx5LmV4YW1wbGUuY29tMAoGCCqGSM49BAMCA0gAMEUCIEF/90QC8apa
        HtZTdqMxrZqvN+AyDa9ZIeflhtDJJJZ4AiEAvDg5+E1C1Fg71ALA6yAHq1X77p8P
        19Y+QOg1bs6Gvhg=
        -----END CERTIFICATE-----
        """
}

#endif
