//
// See LICENSE for this package's licensing information.
//

import Crypto
import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(NIOCore)
import NIOSSL
#else
import SwiftASN1
import X509
#endif

#if canImport(Darwin)

import Foundation
import Security

/// Covers `Internals.ServerTrustPolicy`: the server-trust half `Internals.URLSessionIdentityPolicy`
/// now composes rather than duplicates, and the piece `BackgroundDownloadTask` resolves at
/// schedule time and rebuilds again from a persisted ``Internals/ServerTrustPolicy/Descriptor``,
/// simulating what happens after a relaunch with nothing else in memory.
struct InternalsServerTrustPolicyTests {

    // MARK: - resolve(from:)

    @Test
    func resolve_whenTrustRootsConfigured_capturesCertificateAndDefaultsToFullVerification() async throws {
        // Given
        let server = Certificates().server()

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.trustedRootCertificatesDER.count == 1)
        #expect(descriptor.verification == .fullVerification)
    }

    @Test
    func resolve_whenNoTrustRootsConfigured_capturesNoCertificates() async throws {
        // Given
        let secureConnection = Internals.SecureConnection()

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.trustedRootCertificatesDER.isEmpty)
    }

    @Test(
        arguments: [
            (Internals.CertificateVerification.none, Internals.ServerTrustPolicy.Descriptor.Verification.none),
            (.fullVerification, .fullVerification),
            (.noHostnameVerification, .noHostnameVerification),
        ]
    )
    func resolve_capturesConfiguredVerificationMode(
        _ pair: (Internals.CertificateVerification, Internals.ServerTrustPolicy.Descriptor.Verification)
    ) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.certificateVerification = pair.0

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.verification == pair.1)
    }

    @Test
    func resolve_whenAdditionalTrustRootsConfigured_appendsToTrustRoots() async throws {
        // Given
        let server = Certificates().server()

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.additionalTrustRoots = [
            .file(server.certificateURL.absolutePath(percentEncoded: false))
        ]

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.trustedRootCertificatesDER.count == 2)
    }

    // MARK: - Revocation policy

    @Test
    func resolve_whenRevocationPolicyConfigured_capturesInDescriptor() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.revocationPolicy = .strict

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.revocationPolicy == .strict)
    }

    @Test
    func resolve_whenNoRevocationPolicyConfigured_descriptorHasNone() async throws {
        // Given
        let secureConnection = Internals.SecureConnection()

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.revocationPolicy == nil)
    }

    @Test
    func descriptor_roundTripsRevocationPolicyThroughInit() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.revocationPolicy = .disabled

        let original = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        // When
        let encoded = try JSONEncoder().encode(original.descriptor())
        let decoded = try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: encoded)
        let rebuilt = Internals.ServerTrustPolicy(descriptor: decoded)

        // Then
        #expect(try rebuilt.descriptor() == original.descriptor())
    }

    // MARK: - SPKI pinning

    @Test
    func resolve_whenSPKIPinningConfiguredWithKnownAlgorithm_capturesItInDescriptor() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: SHA256.self)

        var secureConnection = Internals.SecureConnection()
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .audit

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.spkiPinning?.pins == [.init(algorithm: .sha256, digest: pin)])
        #expect(descriptor.spkiPinning?.policy == .audit)
    }

    @Test
    func resolve_whenNoSPKIPinningConfigured_descriptorHasNone() async throws {
        // Given
        let secureConnection = Internals.SecureConnection()

        // When
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Then
        #expect(descriptor.spkiPinning == nil)
    }

    /// `Internals.SPKIHash.KnownAlgorithm` only names SHA-256/384/512. Anything else, like
    /// `Insecure.SHA1` here, still works for live pinning (see
    /// `liveResolvedPolicy_whenSPKIPinningUsesUnnamedAlgorithm_stillMatchesRealServerCertificate`
    /// below) but can't be captured into a `Descriptor`.
    @Test
    func descriptor_whenSPKIPinningUsesUnnamedAlgorithm_throwsUnpersistableAlgorithm() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: Insecure.SHA1.self)

        var secureConnection = Internals.SecureConnection()
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: Insecure.SHA1.self)]

        let policy = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        // When / Then
        #expect(throws: Internals.ServerTrustPolicy.DescriptorError.self) {
            try policy.descriptor()
        }
    }

    @Test
    func descriptor_roundTripsSPKIPinningThroughInit() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: SHA256.self)

        var secureConnection = Internals.SecureConnection()
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .strict

        let original = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        // When
        let encoded = try JSONEncoder().encode(original.descriptor())
        let decoded = try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: encoded)
        let rebuilt = Internals.ServerTrustPolicy(descriptor: decoded)

        // Then
        #expect(try rebuilt.descriptor() == original.descriptor())
    }

    // MARK: - Descriptor round trip

    @Test
    func descriptor_roundTripsThroughInit() async throws {
        // Given
        let server = Certificates().server()

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.certificateVerification = .noHostnameVerification

        let original = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        // When: exactly what survives a relaunch. The `Descriptor` is JSON round-tripped the same
        // way `BackgroundDownloads.Session` persists it on `taskDescription`, then rebuilt from
        // that alone.
        let encoded = try JSONEncoder().encode(original.descriptor())
        let decoded = try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: encoded)
        let rebuilt = Internals.ServerTrustPolicy(descriptor: decoded)

        // Then
        #expect(try rebuilt.descriptor() == original.descriptor())
    }

    // `SecTrustCopyAnchorCertificates` exists only on macOS.
    #if os(macOS)
    /// A descriptor damaged on disk can name exclusive roots that no longer parse. Dropping all
    /// of them must not leave the system roots in charge, the opposite of what `TrustRoots`
    /// asked for.
    @Test
    func rebuiltPolicy_whenEveryExclusiveRootIsUnreadable_refusesASystemTrustedChain() async throws {
        // Given
        let server = Certificates().server()
        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))

        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()
        let damaged = try Self.replacingTrustedRoots(of: descriptor, with: [Data([0x30, 0x03, 0x02, 0x01, 0x00])])
        let policy = Internals.ServerTrustPolicy(descriptor: damaged)

        // When
        let isTrusted = policy.isTrusted(try Self.systemTrustedChain())

        // Then
        #expect(!isTrusted)
    }

    /// The control: a descriptor that never named any root keeps the system's.
    @Test
    func rebuiltPolicy_whenNoRootWasConfigured_trustsASystemTrustedChain() async throws {
        // Given
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: Internals.SecureConnection()).descriptor()
        let policy = Internals.ServerTrustPolicy(descriptor: descriptor)

        // When
        let isTrusted = policy.isTrusted(try Self.systemTrustedChain())

        // Then
        #expect(isTrusted)
    }

    /// `descriptor` as it would decode from a `taskDescription` whose roots were replaced by
    /// `roots`.
    private static func replacingTrustedRoots(
        of descriptor: Internals.ServerTrustPolicy.Descriptor,
        with roots: [Data]
    ) throws -> Internals.ServerTrustPolicy.Descriptor {
        let encoded = try JSONEncoder().encode(descriptor)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["trustedRootCertificatesDER"] = roots.map { $0.base64EncodedString() }
        let damaged = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: damaged)
    }

    /// A self-signed system root, alone, under a basic X.509 policy: trusted offline by the
    /// system roots and by nothing else.
    private static func systemTrustedChain() throws -> SecTrust {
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

    // MARK: - Trust decision observer

    /// A live (never `descriptor()`-rebuilt) policy, since `Descriptor` is `Codable`-only and
    /// can't carry an observer across a relaunch. See ``Internals/ServerTrustPolicy/init(descriptor:)``'s
    /// own doc comment.
    @Test
    func handle_whenChainAndPinsBothMatch_notifiesObserverWithTrustedDecision() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: SHA256.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .strict
        let observer = RecordingTrustDecisionObserver()
        secureConnection.trustDecisionObserver = observer

        let policy = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        let delegate = ForwardingChallengeDelegate(policy: policy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        _ = try await session.data(for: request)

        // Then
        #expect(observer.decisions == [TrustDecision(isTrusted: true, pinsMatched: true)])
    }

    @Test
    func handle_whenPinMismatch_notifiesObserverWithUntrustedDecisionAndUnmatchedPins() async throws {
        // Given
        let server = Certificates().server()
        let unrelatedCertificate = Certificates().client()
        let wrongPin = try hashSPKI(from: unrelatedCertificate.certificateURL, algorithm: SHA256.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        localServer.cleanup(at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(wrongPin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .strict
        let observer = RecordingTrustDecisionObserver()
        secureConnection.trustDecisionObserver = observer

        let policy = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        let delegate = ForwardingChallengeDelegate(policy: policy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        await #expect(throws: (any Error).self) {
            try await session.data(for: request)
        }

        // Then
        #expect(observer.decisions == [TrustDecision(isTrusted: false, pinsMatched: false)])
    }

    // MARK: - handle(challenge:completionHandler:) (real handshake, rebuilt policy)

    /// The whole point of splitting this type out: a policy rebuilt from nothing but a
    /// `Descriptor` (no `Internals.SecureConnection`, no `Property` tree, exactly what a
    /// `BackgroundDownloadTask` delegate callback has after a relaunch) still has to genuinely
    /// validate a real server certificate against real trust roots, not just hold the right bytes
    /// in memory.
    @Test
    func rebuiltPolicy_whenTrustRootsConfigured_stillVerifiesRealServerCertificateAgainstThem() async throws {
        // Given
        let server = Certificates().server()
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.certificateVerification = .fullVerification

        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()

        // Simulates a relaunch: the only thing carried forward is the `Descriptor` itself, JSON
        // round-tripped, exactly like `taskDescription`.
        let encoded = try JSONEncoder().encode(descriptor)
        let decoded = try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: encoded)
        let rebuiltPolicy = Internals.ServerTrustPolicy(descriptor: decoded)

        let delegate = ForwardingChallengeDelegate(policy: rebuiltPolicy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        let (data, response2) = try await session.data(for: request)

        // Then
        #expect((response2 as? HTTPURLResponse)?.statusCode == 200)
        let decodedBody = try HTTPResult<String>(data)
        #expect(decodedBody.response == output)
    }

    @Test
    func rebuiltPolicy_whenTrustRootsDoNotMatch_rejectsRealServerCertificate() async throws {
        // Given: the client fixture's own certificate is not the one `LocalServer` presents, so
        // anchoring to it specifically must fail the handshake.
        let unrelatedCertificate = Certificates().client()
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        localServer.cleanup(at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(unrelatedCertificate.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.certificateVerification = .fullVerification

        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()
        let rebuiltPolicy = Internals.ServerTrustPolicy(descriptor: descriptor)

        let delegate = ForwardingChallengeDelegate(policy: rebuiltPolicy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When / Then
        await #expect(throws: (any Error).self) {
            try await session.data(for: request)
        }
    }

    // MARK: - handle(challenge:completionHandler:) (SPKI pinning, real handshake)

    @Test
    func rebuiltPolicy_whenSPKIPinningMatchesServerCertificate_acceptsHandshake() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: SHA256.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .strict

        // Simulates a relaunch, same as the trust-roots tests above.
        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()
        let encoded = try JSONEncoder().encode(descriptor)
        let decoded = try JSONDecoder().decode(Internals.ServerTrustPolicy.Descriptor.self, from: encoded)
        let rebuiltPolicy = Internals.ServerTrustPolicy(descriptor: decoded)

        let delegate = ForwardingChallengeDelegate(policy: rebuiltPolicy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        let (data, response2) = try await session.data(for: request)

        // Then
        #expect((response2 as? HTTPURLResponse)?.statusCode == 200)
        let decodedBody = try HTTPResult<String>(data)
        #expect(decodedBody.response == output)
    }

    @Test
    func rebuiltPolicy_whenSPKIPinningDoesNotMatchUnderStrictPolicy_rejectsHandshake() async throws {
        // Given: trust roots anchor to the real server certificate (so plain chain validation
        // passes), but the configured pin is some other certificate's SPKI, not the one
        // `LocalServer` actually presents. This isolates the rejection to the pin check itself.
        let server = Certificates().server()
        let unrelatedCertificate = Certificates().client()
        let wrongPin = try hashSPKI(from: unrelatedCertificate.certificateURL, algorithm: SHA256.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        localServer.cleanup(at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(wrongPin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .strict

        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()
        let rebuiltPolicy = Internals.ServerTrustPolicy(descriptor: descriptor)

        let delegate = ForwardingChallengeDelegate(policy: rebuiltPolicy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When / Then
        await #expect(throws: (any Error).self) {
            try await session.data(for: request)
        }
    }

    @Test
    func rebuiltPolicy_whenSPKIPinningDoesNotMatchUnderAuditPolicy_stillAcceptsHandshake() async throws {
        // Given: same mismatch as the strict-policy test above, but `.audit` is meant to warn
        // rather than block, mirroring what `SPKIPinningConfiguration` already does on the
        // NIOSSL/AsyncHTTPClient side.
        let server = Certificates().server()
        let unrelatedCertificate = Certificates().client()
        let wrongPin = try hashSPKI(from: unrelatedCertificate.certificateURL, algorithm: SHA256.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(wrongPin), algorithm: SHA256.self)]
        secureConnection.tlsPinningPolicy = .audit

        let descriptor = try Internals.ServerTrustPolicy.resolve(from: secureConnection).descriptor()
        let rebuiltPolicy = Internals.ServerTrustPolicy(descriptor: descriptor)

        let delegate = ForwardingChallengeDelegate(policy: rebuiltPolicy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        let (data, response2) = try await session.data(for: request)

        // Then
        #expect((response2 as? HTTPURLResponse)?.statusCode == 200)
        let decodedBody = try HTTPResult<String>(data)
        #expect(decodedBody.response == output)
    }

    /// `Internals.SPKIHash.KnownAlgorithm` (SHA-256/384/512) only gates what a `Descriptor` can
    /// carry across a `BackgroundDownloadTask` relaunch. A live, in-process
    /// `Internals.ServerTrustPolicy` (`URLSessionClient`'s own case, never persisted) pins
    /// correctly with any `Crypto.HashFunction`.
    @Test
    func liveResolvedPolicy_whenSPKIPinningUsesUnnamedAlgorithm_stillMatchesRealServerCertificate() async throws {
        // Given
        let server = Certificates().server()
        let pin = try hashSPKI(from: server.certificateURL, algorithm: Insecure.SHA1.self)
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .file(server.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.tlsPins = [.init(source: .rawData(pin), algorithm: Insecure.SHA1.self)]
        secureConnection.tlsPinningPolicy = .strict

        let policy = try Internals.ServerTrustPolicy.resolve(from: secureConnection)

        let delegate = ForwardingChallengeDelegate(policy: policy)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)

        var request = URLRequest(url: try #require(URL(string: "https://\(localServer.baseURL)\(uri)")))
        request.httpMethod = "GET"

        // When
        let (data, response2) = try await session.data(for: request)

        // Then
        #expect((response2 as? HTTPURLResponse)?.statusCode == 200)
        let decodedBody = try HTTPResult<String>(data)
        #expect(decodedBody.response == output)
    }
}

extension InternalsServerTrustPolicyTests {

    /// Mirrors `SPKIPinningTests.hashSPKI(from:)`: the exact same SPKI-DER-then-hash pipeline
    /// `Internals.SPKIHash`/`Internals.ServerTrustPolicy` use, generalized over the hash algorithm
    /// so `descriptor_whenSPKIPinningUsesUnnamedAlgorithm_throwsUnpersistableAlgorithm` and
    /// `liveResolvedPolicy_whenSPKIPinningUsesUnnamedAlgorithm_stillMatchesRealServerCertificate`
    /// can exercise an algorithm outside `Internals.SPKIHash.KnownAlgorithm`.
    ///
    /// SPKI extraction mirrors `Internals.DarwinTrustEvaluation.chainSPKIDERBytes(of:)` exactly
    /// (NIOSSL when it's in the build, `X509`'s own portable ASN.1 parser otherwise), so this
    /// keeps agreeing with whatever `.urlSession`'s real handshake actually pins against under
    /// either build configuration, and this suite needs nothing beyond `canImport(Darwin)`.
    func hashSPKI<Algorithm: HashFunction>(from url: URL, algorithm: Algorithm.Type) throws -> Data {
        let derBytes = try Internals.Certificate.resolvedPEMCertificateDERBytes(of: Data(contentsOf: url))[0]

        #if canImport(NIOCore)
        let certificate = try NIOSSLCertificate(bytes: [UInt8](derBytes), format: .der)
        let bytes = try certificate.extractPublicKey().toSPKIBytes()
        #else
        let parsed = try X509.Certificate(derEncoded: [UInt8](derBytes))
        var serializer = DER.Serializer()
        try parsed.publicKey.serialize(into: &serializer)
        let bytes = serializer.serializedBytes
        #endif

        return Data(algorithm.hash(data: Data(bytes)))
    }
}

/// Forwards a session's server-trust challenge straight to a `ServerTrustPolicy`: the same
/// hookup `BackgroundDownloads.Session`'s own `urlSession(_:task:didReceive:completionHandler:)`
/// does, minus the `taskDescription` decoding step, since this suite already has the policy in
/// hand directly.
private final class ForwardingChallengeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    private let policy: Internals.ServerTrustPolicy

    init(policy: Internals.ServerTrustPolicy) {
        self.policy = policy
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        policy.handle(challenge: challenge, completionHandler: completionHandler)
    }
}

/// A test double recording every ``TrustDecision`` it's notified of, in order. `@unchecked
/// Sendable` is safe here, since `URLSession`'s challenge delegate callback runs each handshake's
/// decision serially, one at a time, for these single-request tests.
private final class RecordingTrustDecisionObserver: TrustDecisionObserver, @unchecked Sendable {
    private(set) var decisions: [TrustDecision] = []

    func callAsFunction(_ decision: TrustDecision) {
        decisions.append(decision)
    }
}

#endif
