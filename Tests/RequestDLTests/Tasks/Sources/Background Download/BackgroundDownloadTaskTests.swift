//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin)

import Crypto
import Testing

@testable import RequestDL
@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.CocoaError
import struct Foundation.Data
import struct Foundation.URL
#endif

/// Only covers `result()`'s validation guard: the part that runs and throws (or doesn't) before
/// ever reaching `BackgroundDownloads.Session.shared.schedule(...)`. Actually scheduling a
/// download would start a real `URLSessionConfiguration.background` session from this bare
/// SwiftPM test harness, an unsigned CLI process with none of the entitlements a real app target
/// has; that path is not exercised here.
///
/// A file-backed client certificate is legitimately *accepted* (it is not a rejection case);
/// see `InternalsClientIdentityDescriptorTests` for that half, since proving it doesn't throw
/// here would mean letting `result()` run all the way to `schedule(...)`.
struct BackgroundDownloadTaskTests {

    /// The file is moved from the delegate, possibly in a later launch, and only a file URL says
    /// where; by the time that failed, the system would already have deleted the download.
    @Test
    func result_whenTheDestinationIsNotAFileURL_throwsBeforeScheduling() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: try #require(URL(string: "https://example.com/episode-42.mp3"))
        ) {
            BaseURL("localhost")
        }

        do {
            try await task.result()
            Issue.record("Expected CocoaError.fileWriteUnsupportedScheme")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteUnsupportedScheme)
        }
    }

    @Test
    func result_whenClientCertificateIsBytesBacked_throwsUnsupportedConfigurationError() async throws {
        // Given: valid, complete, in-memory bytes rather than a file path.
        let client = Certificates().client()
        let certificateBytes = try [UInt8](Data(contentsOf: client.certificateURL))
        let privateKeyBytes = try [UInt8](Data(contentsOf: client.privateKeyURL))

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection {
                RequestDL.Certificates(certificateBytes)
                PrivateKey(privateKeyBytes)
            }
        }

        // When / Then
        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .nonFileBackedSource = error.reason else {
                Issue.record("Expected .nonFileBackedSource, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("file path"))
        }
    }

    /// Refused before anything is scheduled, so it is covered without a real background session.
    @Test
    func result_whenAGzipIsListedNextToACustomDecompressor_throwsUnsupportedConfigurationError() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            Session()
                .decompressionAlgorithms([.gzip, UppercaseDecompressor()])
        }

        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .nativeAlgorithmNextToCustomAlgorithm = error.reason else {
                Issue.record("Expected .nativeAlgorithmNextToCustomAlgorithm, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("decompression"))
        }
    }

    /// The system follows the redirects of a background download by itself, so the marker could
    /// not be honored; it is refused before anything is scheduled rather than ignored.
    @Test(arguments: [RedirectHeaderScope.otherOrigins, .anyRedirect])
    func result_whenAHeaderIsHiddenOnRedirect_throwsUnsupportedConfigurationError(
        scope: RedirectHeaderScope
    ) async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            CustomHeader(name: "X-Api-Key", value: "secret")
                .hiddenOnRedirect(scope)
        }

        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .hiddenOnRedirectHeaders = error.reason else {
                Issue.record("Expected .hiddenOnRedirectHeaders, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("hiddenOnRedirect"))
            #expect(!error.description.contains("secret"))
        }
    }

    /// The system's process has its own cookie storage and never the jar, so a jar would be
    /// ignored. Refused before anything is scheduled.
    @Test
    func result_whenACookieJarIsGiven_throwsUnsupportedConfigurationError() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            Session()
                .cookieJar(CookieJar())
        }

        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .cookieJar = error.reason else {
                Issue.record("Expected .cookieJar, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("cookieJar"))
        }
    }

    /// The system's process connects the way the system is configured to, not through the proxy
    /// of `content`. Refused before anything is scheduled.
    @Test
    func result_whenAProxyIsDeclared_throwsUnsupportedConfigurationError() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            Proxy(host: "proxy.example.com", port: 8_080, connection: .http)
        }

        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .proxy = error.reason else {
                Issue.record("Expected .proxy, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("proxy"))
        }
    }

    /// The system's process asks its own DNS for the host, so the request would go to the address
    /// DNS gives, headers included, and not to the one the override names.
    @Test
    func result_whenADNSOverrideIsDeclared_throwsUnsupportedConfigurationError() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            DNSOverride("10.0.0.1", from: "localhost")
        }

        let reason = await refusal(of: task)

        #expect(reason == .dnsOverride)
        #expect(reason?.description.contains("DNSOverride") == true)
    }

    /// A download that asked for TLS 1.3 only must not go out with the system's default range.
    @Test(arguments: [
        TLSRange.minimum,
        .maximum,
        .both,
        .halfOpenRange,
        .closedRange,
    ])
    func result_whenATLSVersionRangeIsDeclared_throwsUnsupportedConfigurationError(
        range: TLSRange
    ) async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection()
                .applying(range)
        }

        let reason = await refusal(of: task)

        #expect(reason == .tlsVersionRange)
        #expect(reason?.description.contains("TLS version range") == true)
    }

    #if canImport(NIOCore)
    /// Cipher suites are only declared in a build that has NIO, and only a NIO executor applies
    /// them.
    @Test
    func result_whenCipherSuitesAreDeclared_throwsUnsupportedConfigurationError() async throws {
        let asStrings = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection()
                .cipherSuites("ECDHE-RSA-AES256-GCM-SHA384")
        }

        let asValues = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection()
                .cipherSuites(.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384)
        }

        for task in [asStrings, asValues] {
            let reason = await refusal(of: task)

            #expect(reason == .cipherSuites)
            #expect(reason?.description.contains("cipher suites") == true)
        }
    }
    #endif

    /// A session that declares none of the three still gets past their guards: the SPKI pin below
    /// is what refuses it, and it is checked after them. Proves the guards do not look at the
    /// secure connection as a whole, or at the trust settings.
    @Test
    func result_whenASecureConnectionHasNoVersionRangeNorCipherSuites_isNotRefusedForThem() async throws {
        let dummyDigest = Data(repeating: 0, count: Insecure.SHA1.Digest.byteCount)

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection {
                SPKIPinning {
                    SPKIHash(dummyDigest, algorithm: Insecure.SHA1.self)
                }
            }
        }

        let reason = await refusal(of: task)

        #expect(reason == .spkiPinningAlgorithmNotSupported)
    }

    private func refusal<Content: Property>(
        of task: BackgroundDownloadTask<Content>
    ) async -> BackgroundDownloadUnsupportedConfigurationError.Reason? {
        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            #expect((error as any Error).localizedDescription == error.description)
            return error.reason
        } catch {
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError, got \(error)")
        }

        return nil
    }

    /// A system that has a proxy (a corporate network, Proxyman) must not change what the same code
    /// does: the download is not asked about it, and so is not refused for it. The jar is what ends
    /// this one (it is checked before a proxy is), so `.cookieJar` shows whatever happens to the
    /// proxy: only the count of asks pins that the system was not asked.
    @Test
    func result_whenASystemProxyIsDeclaredAndTheSystemHasOne_doesNotAskForItNorRefuseIt() async throws {
        let asked = LockedValueBox(0)

        let resolver: SystemProxyLookup.Resolver = { _, _, _ in
            asked.withLockedValue { $0 += 1 }

            return Internals.Proxy(
                host: "system-proxy.example.test",
                port: 3_128,
                connection: .http,
                authorization: nil
            )
        }

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SystemProxy()

            Session()
                .cookieJar(CookieJar())
        }

        var reason: BackgroundDownloadUnsupportedConfigurationError.Reason?

        do {
            try await SystemProxyLookup.$resolver.withValue(resolver) {
                try await task.result()
            }
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            reason = error.reason
        }

        #expect(reason == .cookieJar)
        #expect(asked.withLockedValue { $0 } == 0)
    }

    /// The system decodes `br` whoever's decompressor is named so, and a download continued later
    /// from resume data could not tell its still-encoded file from one the system decoded.
    /// Refused before anything is scheduled.
    @Test
    func result_whenACustomDecompressorIsNamedBr_throwsUnsupportedConfigurationError() async throws {
        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            Session()
                .decompressionAlgorithms([UppercaseDecompressor(), NamedBrDecompressor()])
        }

        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .customAlgorithmNamedLikeSystemEncoding = error.reason else {
                Issue.record("Expected .customAlgorithmNamedLikeSystemEncoding, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("decompression"))
        }
    }

    private struct NamedBrDecompressor: Decompressor {
        var contentEncodingValue: String { "br" }

        func callAsFunction() throws -> any DecompressorStream { UppercaseDecompressor.Stream() }
    }

    private struct UppercaseDecompressor: Decompressor {
        var contentEncodingValue: String { "upper" }

        func callAsFunction() throws -> any DecompressorStream { Stream() }

        struct Stream: DecompressorStream {
            mutating func callAsFunction(decompressing bytes: [UInt8]) throws -> [UInt8] { bytes }
            func finish() throws -> [UInt8] { [] }
        }
    }

    @Test
    func result_whenPrivateKeyIsPasswordProtected_throwsUnsupportedConfigurationError() async throws {
        // Given
        let client = Certificates().client(password: true)

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection {
                RequestDL.Certificates(client.certificateURL.absolutePath(percentEncoded: false))
                PrivateKey(
                    client.privateKeyURL.absolutePath(percentEncoded: false),
                    password: SecureBytes("password".utf8)
                )
            }
        }

        // When / Then
        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .passwordProtectedPrivateKey = error.reason else {
                Issue.record("Expected .passwordProtectedPrivateKey, got \(error.reason)")
                return
            }
        }
    }

    /// Only half a client identity configured (`Certificates` without `PrivateKey`) must still be
    /// rejected; it's just as unable to answer a challenge as any other unsupported shape.
    @Test
    func result_whenContentConfiguresOnlyCertificateChain_throwsUnsupportedConfigurationError() async throws {
        // Given
        let client = Certificates().client()

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection {
                RequestDL.Certificates(client.certificateURL.absolutePath(percentEncoded: false))
            }
        }

        // When / Then
        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .incompleteClientIdentity = error.reason else {
                Issue.record("Expected .incompleteClientIdentity, got \(error.reason)")
                return
            }
        }
    }

    /// `Insecure.SHA1` isn't one of `Internals.SPKIHash.KnownAlgorithm`'s three cases, so it pins
    /// correctly live (see `InternalsServerTrustPolicyTests`) but can't be captured for a relaunch.
    /// This is exactly the same "works live, not here" split `result_whenClientCertificateIsBytesBacked...`
    /// above exercises for mTLS.
    @Test
    func result_whenSPKIPinningUsesUnnamedAlgorithm_throwsUnsupportedConfigurationError() async throws {
        // Given: any digest of the right byte count for the algorithm; SPKIHash's own length
        // validation, not a real match against a server certificate, is what this test needs.
        let dummyDigest = Data(repeating: 0, count: Insecure.SHA1.Digest.byteCount)

        let task = BackgroundDownloadTask(
            id: "episode-42",
            destination: URL(fileURLWithPath: "/tmp/episode-42.mp3")
        ) {
            BaseURL("localhost")

            SecureConnection {
                SPKIPinning {
                    SPKIHash(dummyDigest, algorithm: Insecure.SHA1.self)
                }
            }
        }

        // When / Then
        do {
            try await task.result()
            Issue.record("Expected BackgroundDownloadUnsupportedConfigurationError")
        } catch let error as BackgroundDownloadUnsupportedConfigurationError {
            guard case .spkiPinningAlgorithmNotSupported = error.reason else {
                Issue.record("Expected .spkiPinningAlgorithmNotSupported, got \(error.reason)")
                return
            }
            #expect((error as any Error).localizedDescription == error.description)
            #expect(error.description.contains("SHA-256"))
            // A pin is a server trust setting, not a client certificate.
            #expect(error.description.contains("server trust configuration"))
            #expect(!error.description.contains("client certificate"))
        }
    }
}

// MARK: - Helpers

/// The ways a TLS version range is declared on a ``SecureConnection``.
enum TLSRange: Sendable {
    case minimum
    case maximum
    case both
    case halfOpenRange
    case closedRange
}

extension SecureConnection {

    fileprivate func applying(_ range: TLSRange) -> Self {
        switch range {
        case .minimum: version(minimum: .v1_3)
        case .maximum: version(maximum: .v1_2)
        case .both: version(minimum: .v1_2, maximum: .v1_3)
        case .halfOpenRange: version(TLSVersion.v1_2..<TLSVersion.v1_3)
        case .closedRange: version(TLSVersion.v1_2...TLSVersion.v1_3)
        }
    }
}

#endif
