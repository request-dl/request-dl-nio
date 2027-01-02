//
// See LICENSE for this package's licensing information.
//

// Every test here either calls `secureConnection.build()` or touches `keyLogger`/
// `pskIdentityResolver`/`pskHint`; all only exist under `canImport(NIOCore)`. See the main
// declaration's own doc comment, in `InternalsSecureConnectionTests.swift`.
#if canImport(NIOCore)

import Crypto
import NIOCore
import NIOSSL
import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
import NIOFoundationEssentialsCompat
#else
import struct Foundation.Data
#endif

extension InternalsSecureConnectionTests {

    @Test
    func secureConnection_whenTrustRoots_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let server = Certificates().server()
        let certificatePath = server.certificateURL.absolutePath(percentEncoded: false)

        // When
        secureConnection.trustRoots = .file(certificatePath)

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.trustRoots == .file(certificatePath))
    }

    @Test
    func secureConnection_whenAdditionalTrustRoots_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let server = Certificates().server()
        let certificatePath = server.certificateURL.absolutePath(percentEncoded: false)

        // When
        secureConnection.additionalTrustRoots = [.file(certificatePath)]

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.additionalTrustRoots == [.file(certificatePath)])
    }

    @Test
    func secureConnection_whenCertificateVerification_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let certificateVerification: Internals.CertificateVerification = .noHostnameVerification

        // When
        secureConnection.certificateVerification = certificateVerification

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.certificateVerification == certificateVerification.build())
    }

    @Test
    func secureConnection_whenSigningSignatureAlgorithms_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let signatureAlgorithms: [Internals.SignatureAlgorithm] = [
            .ecdsaSecp256R1Sha256,
            .ecdsaSecp384R1Sha384,
        ]

        // When
        secureConnection.signingSignatureAlgorithms = signatureAlgorithms

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.signingSignatureAlgorithms == signatureAlgorithms.map { $0.build() })
    }

    @Test
    func secureConnection_whenVerifySignatureAlgorithms_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let signatureAlgorithms: [Internals.SignatureAlgorithm] = [
            .ecdsaSecp256R1Sha256,
            .ecdsaSecp384R1Sha384,
        ]

        // When
        secureConnection.verifySignatureAlgorithms = signatureAlgorithms

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.verifySignatureAlgorithms == signatureAlgorithms.map { $0.build() })
    }

    @Test
    func secureConnection_whenSendCANameList_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let sendCANameList = true

        // When
        secureConnection.sendCANameList = sendCANameList

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.sendCANameList == sendCANameList)
    }

    @Test
    func secureConnection_whenRenegotiationSupport_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let renegotiationSupport: Internals.RenegotiationSupport = .once

        // When
        secureConnection.renegotiationSupport = renegotiationSupport

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.renegotiationSupport == renegotiationSupport.build())
    }

    @Test
    func secureConnection_whenShutdownTimeout_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let timeout: Int64 = 50_000_000_000

        // When
        secureConnection.shutdownTimeout = timeout

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.shutdownTimeout == .nanoseconds(timeout))
    }

    @Test
    func secureConnection_whenPSKHint_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let pskHint = "example.com"

        // When
        secureConnection.pskHint = pskHint

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.pskHint == pskHint)
    }

    @Test
    func secureConnection_whenApplicationProtocols_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let applicationProtocolos = ["h2"]

        // When
        secureConnection.applicationProtocols = applicationProtocolos

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.applicationProtocols == applicationProtocolos)
    }

    @Test
    func secureConnection_whenTLSVersion_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let minimumVersion = Internals.TLSVersion.tlsv11
        let maximumVersion = Internals.TLSVersion.tlsv13

        // When
        secureConnection.minimumTLSVersion = minimumVersion
        secureConnection.maximumTLSVersion = maximumVersion

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.minimumTLSVersion == minimumVersion.build())
        #expect(sut.tlsConfiguration.maximumTLSVersion == maximumVersion.build())
    }

    /// Under `.none` BoringSSL calls an installed verification callback and drops its answer, so
    /// installing one only tells a `trustDecisionObserver` about refusals that never happen.
    /// Network.framework, which still enforces pins under `.none`, keeps its evaluator.
    @Test
    func secureConnection_whenVerificationIsNoneWithPinsAndObserver_installsNoNIOSSLCallback() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.certificateVerification = Internals.CertificateVerification.none
        secureConnection.tlsPins = [
            .init(source: .rawData(Data(repeating: 0x1, count: 32)), algorithm: SHA256.self)
        ]
        secureConnection.trustDecisionObserver = NoOpTrustDecisionObserver()

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsCustomVerification == nil)
        #if canImport(Darwin)
        #expect(sut.tlsCustomVerificationNetworkFramework != nil)
        #endif
    }

    @Test
    func secureConnection_whenFullVerificationWithPins_installsTheNIOSSLCallback() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.tlsPins = [
            .init(source: .rawData(Data(repeating: 0x1, count: 32)), algorithm: SHA256.self)
        ]

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsCustomVerification != nil)
    }

    @Test
    func secureConnection_withoutAMinimumTLSVersion_refusesTLS10And11() async throws {
        // Given
        let secureConnection = Internals.SecureConnection()

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.minimumTLSVersion == .tlsv12)
    }

    @Test(arguments: [Internals.TLSVersion.tlsv1, .tlsv11, .tlsv12, .tlsv13])
    func secureConnection_withAMinimumTLSVersion_keepsIt(_ version: Internals.TLSVersion) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.minimumTLSVersion = version

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.minimumTLSVersion == version.build())
    }

    @Test(arguments: [Internals.TLSVersion.tlsv1, .tlsv11])
    func secureConnection_withALegacyMaximumAndNoMinimum_usesTheMaximumAsTheFloor(
        _ version: Internals.TLSVersion
    ) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.maximumTLSVersion = version

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.minimumTLSVersion == version.build())
        #expect(sut.tlsConfiguration.maximumTLSVersion == version.build())
    }

    @Test(arguments: [Internals.TLSVersion.tlsv12, .tlsv13])
    func secureConnection_withAModernMaximumAndNoMinimum_keepsTLS12AsTheFloor(
        _ version: Internals.TLSVersion
    ) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.maximumTLSVersion = version

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.minimumTLSVersion == .tlsv12)
    }

    @Test
    func secureConnection_whenCipherSuites_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        let cipherSuitesValues: [Internals.TLSCipher] = [
            .TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA,
            .TLS_RSA_WITH_AES_256_GCM_SHA384,
        ]

        let cipherSuites = [
            "TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA",
            "TLS_RSA_WITH_AES_256_GCM_SHA384",
        ].joined(separator: ":")

        // When
        secureConnection.cipherSuites = cipherSuites
        secureConnection.cipherSuiteValues = cipherSuitesValues

        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.cipherSuites == cipherSuites)
        #expect(sut.tlsConfiguration.cipherSuiteValues == cipherSuitesValues.map { $0.build() })
    }

    @Test
    func secureConnection_whenClient_shouldBeValid() async throws {
        // Given
        let secureConnection = Internals.SecureConnection()
        let configuration: TLSConfiguration = .clientDefault

        // When
        let sut = try secureConnection.build()

        // Then
        #expect(sut.tlsConfiguration.certificateChain == configuration.certificateChain)
        #expect(sut.tlsConfiguration.certificateVerification == configuration.certificateVerification)
        #expect(sut.tlsConfiguration.trustRoots == configuration.trustRoots)
        #expect(sut.tlsConfiguration.additionalTrustRoots == configuration.additionalTrustRoots)
        #expect(sut.tlsConfiguration.privateKey == configuration.privateKey)
        #expect(sut.tlsConfiguration.signingSignatureAlgorithms == configuration.signingSignatureAlgorithms)
        #expect(sut.tlsConfiguration.verifySignatureAlgorithms == configuration.verifySignatureAlgorithms)
        #expect(sut.tlsConfiguration.sendCANameList == configuration.sendCANameList)
        #expect(sut.tlsConfiguration.renegotiationSupport == configuration.renegotiationSupport)
        #expect(sut.tlsConfiguration.shutdownTimeout == configuration.shutdownTimeout)
        #expect(sut.tlsConfiguration.pskHint == configuration.pskHint)
        #expect(sut.tlsConfiguration.applicationProtocols == configuration.applicationProtocols)
        #expect(sut.tlsConfiguration.keyLogCallback == nil)
        #expect(sut.tlsConfiguration.pskClientProvider == nil)
        #expect(sut.tlsConfiguration.pskServerProvider == nil)
        #expect(sut.tlsConfiguration.minimumTLSVersion == .tlsv12)
        #expect(sut.tlsConfiguration.maximumTLSVersion == configuration.maximumTLSVersion)
        #expect(sut.tlsConfiguration.cipherSuites == configuration.cipherSuites)
        #expect(sut.tlsConfiguration.cipherSuiteValues == configuration.cipherSuiteValues)
    }
}

extension InternalsSecureConnectionTests {

    private final class KeyLogger: SSLKeyLogger {

        private let data: @Sendable (Data?) -> Void

        init(_ data: @escaping @Sendable (Data?) -> Void) {
            self.data = data
        }

        func callAsFunction(_ bytes: ByteBuffer) {
            data(bytes.getData(at: .zero, length: bytes.readableBytes))
        }
    }

    @Test
    func secureConnection_whenKeyLog_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let data = Data("Hello World".utf8)

        // When
        secureConnection.keyLogger = KeyLogger {
            #expect($0 == data)
        }

        let sut = try secureConnection.build()

        // Then
        sut.tlsConfiguration.keyLogCallback?(.init(data: data))
    }

    @Test
    func secureConnection_whenKeyLoggerSet_urlSessionIncompatibilityReasonsContainsKeyLogger() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        secureConnection.keyLogger = KeyLogger { _ in }

        // Then
        #expect(secureConnection.urlSessionIncompatibilityReasons().contains(.keyLogger))
    }
}

extension InternalsSecureConnectionTests {

    private final class ClientResolver: SSLPSKIdentityResolver {

        func callAsFunction(_ context: PSKClientContext) throws -> PSKClientIdentityResponse {
            let hint = context.hint ?? "pskHint"
            return .init(
                key: .init(Data(hint.utf8)),
                identity: hint
            )
        }
    }

    @Test
    func secureConnection_whenPSKClient_shouldBeValid() async throws {
        // Given
        var secureConnection = Internals.SecureConnection()
        let identity = "apple.com"
        let resolver = ClientResolver()

        // When
        secureConnection.pskIdentityResolver = resolver

        let sut = try secureConnection.build()
        let result = try sut.tlsConfiguration.pskClientProvider.map {
            try $0(.init(hint: identity, maxPSKLength: 1_000))
        }

        // Then

        #expect(result?.identity == identity)

        #expect(result.map { Data($0.key) } == Data(identity.utf8))
    }

    /// The fields AsyncHTTPClient's NIOTransportServices bridge either traps on (`keyLogger`,
    /// with no custom verification callback able to work around it, unlike
    /// `.noHostnameVerification`, see the doc comment below) or silently drops (everything else
    /// here; they're read from the built `TLSConfiguration` and then never looked at again) when
    /// running on Network.framework.
    ///
    /// Each one must flip `isCompatibleWithNetworkFramework` to `false` so the caller falls back
    /// to plain NIO instead of crashing or losing the setting without any signal.
    /// `certificateChain`/`privateKey` (mTLS), `tlsPins` (SPKI pinning), `additionalTrustRoots`,
    /// and `.noHostnameVerification` are deliberately *not* in this list; see
    /// `secureConnection_whenNetworkFrameworkReachableFieldSet_remainsCompatible` (main file).
    @Test(
        arguments: [
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.renegotiationSupport = .once
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.signingSignatureAlgorithms = [.ecdsaSecp256R1Sha256]
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.verifySignatureAlgorithms = [.ecdsaSecp256R1Sha256]
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.sendCANameList = true
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.shutdownTimeout = 5_000_000_000
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.pskHint = "hint"
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.cipherSuiteValues = [.TLS_AES_128_GCM_SHA256]
            },
        ] as [@Sendable (inout Internals.SecureConnection) -> Void]
    )
    func secureConnection_whenNetworkFrameworkUnsupportedFieldSet_isIncompatible(
        _ mutate: @Sendable (inout Internals.SecureConnection) -> Void
    ) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        // When
        mutate(&secureConnection)

        // Then
        #expect(!secureConnection.isCompatibleWithNetworkFramework)
    }

    /// Mirrors `secureConnection_whenNetworkFrameworkUnsupportedFieldSet_isIncompatible` above,
    /// but for the URLSession-facing reason list: deliberately a *different* field set, since
    /// the two executors aren't a strict hierarchy of each other.
    @Test(
        arguments: [
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.signingSignatureAlgorithms = [.ecdsaSecp256R1Sha256]
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.verifySignatureAlgorithms = [.ecdsaSecp256R1Sha256]
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.sendCANameList = true
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.renegotiationSupport = .once
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.shutdownTimeout = 5_000_000_000
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.pskHint = "hint"
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.cipherSuiteValues = [.TLS_AES_128_GCM_SHA256]
            },
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.cipherSuites = "DEFAULT"
            },
            // `maximumTLSVersion` deliberately not included here: it has a direct
            // URLSession-reachable equivalent (`tlsMaximumSupportedProtocolVersion`) and stays
            // compatible. See `InternalsSecureConnectionTests`'s
            // `secureConnection_whenMaximumTLSVersionSet_remainsCompatible`.
            { (secureConnection: inout Internals.SecureConnection) in
                secureConnection.applicationProtocols = ["h2"]
            },
        ] as [@Sendable (inout Internals.SecureConnection) -> Void]
    )
    func secureConnection_whenURLSessionUnsupportedFieldSet_isIncompatible(
        _ mutate: @Sendable (inout Internals.SecureConnection) -> Void
    ) async throws {
        // Given
        var secureConnection = Internals.SecureConnection()

        // When
        mutate(&secureConnection)

        // Then
        #expect(!secureConnection.urlSessionIncompatibilityReasons().isEmpty)
    }

    /// `build()` must not call `makeLocalIdentityForNetworkFramework()` on Darwin whenever both
    /// `certificateChain`/`privateKey` are configured, for a caller that is never going to run
    /// over Network.framework at all. Otherwise configuring mTLS for `.urlSession`/
    /// `.nioTransportServices` would make a `.nio`-pinned request fail on a pair that cannot form
    /// an identity, though NIOSSL has no use for one.
    ///
    /// See `DataTaskTests.dataTask_whenCAEnabled()`, which pins `.requiredExecutor(.nio)`
    /// specifically to avoid this.
    @Test
    func secureConnection_whenMTLSConfiguredButNetworkFrameworkNotNeeded_skipsTheNFIdentityBuild() async throws {
        // Given
        let client = Certificates().client()

        var secureConnection = Internals.SecureConnection()
        secureConnection.certificateChain = .file(client.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.privateKey = .privateKey(
            .init(client.privateKeyURL.absolutePath(percentEncoded: false), format: .pem)
        )

        // When
        let sut = try secureConnection.build(isCompatibleWithNetworkFramework: false)

        // Then: completes without building a Network.framework identity. The identity is in `nioSSLCertificateChain`
        // and `nioSSLPrivateKey`, proving `build()` did real work rather than short-circuiting,
        // and not on `tlsConfiguration`: set there it would go to every host the client connects
        // to, redirect targets included (see `Internals.IdentityOrigins`).
        #expect(sut.nioSSLCertificateChain?.isEmpty == false)
        #expect(sut.nioSSLPrivateKey != nil)
        #expect(sut.tlsConfiguration.certificateChain.isEmpty)
        #expect(sut.tlsConfiguration.privateKey == nil)
        #if canImport(Darwin)
        #expect(sut.localIdentityHandle == nil)
        #endif
    }

    /// `TLSConfiguration.getNWProtocolTLSOptions()` (AsyncHTTPClient's NIOTransportServices
    /// bridge) `preconditionFailure`s the instant `certificateChain`/`privateKey` is non-empty,
    /// unconditionally, so leaving either set, even alongside a correctly-built
    /// `localIdentityHandle`, would crash the process the moment this configuration actually ran
    /// over `.nioTransportServices`.
    ///
    /// The identity `build(isCompatibleWithNetworkFramework: true)` makes
    /// (`makeLocalIdentityForNetworkFramework()`) is built in memory, so it needs no Keychain
    /// access or entitlement and builds the same on macOS and on every Simulator.
    @Test
    func secureConnection_whenMTLSConfiguredAndNetworkFrameworkNeeded_omitsRawCertificateChainFromTLSConfiguration()
        async throws
    {
        // Given
        let client = Certificates().client()

        var secureConnection = Internals.SecureConnection()
        secureConnection.certificateChain = .file(client.certificateURL.absolutePath(percentEncoded: false))
        secureConnection.privateKey = .privateKey(
            .init(client.privateKeyURL.absolutePath(percentEncoded: false), format: .pem)
        )

        // When / Then
        let sut = try secureConnection.build(isCompatibleWithNetworkFramework: true)

        #expect(sut.tlsConfiguration.certificateChain.isEmpty)
        #expect(sut.tlsConfiguration.privateKey == nil)
    }
}

private final class NoOpTrustDecisionObserver: TrustDecisionObserver {
    func callAsFunction(_ decision: TrustDecision) {}
}

#endif
