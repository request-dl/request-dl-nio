//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin) && canImport(NIOCore)

import Crypto
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// On `.urlSession` a session with a `SecureConnection` answers every server-trust challenge
/// itself. A certificate it refuses must reach the caller as the refusal it is, the code
/// `URLSession` uses when the system refuses one, and not as `NSURLErrorCancelled`, which reads
/// as the caller having cancelled.
struct URLSessionServerTrustRefusalTests {

    @Test
    func aCertificateForAnotherHost_failsAsUntrusted() async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(presenting: try pki.leaf(names: [.dns("other.example")])) { server in
            let error = await #expect(throws: URLError.self) {
                try await DataTask {
                    BaseURL("localhost:\(server.port)")
                    Session().requiredExecutor(.urlSession)
                    SecureConnection {
                        TrustRoots(rootPEM)
                    }
                }
                .result()
            }

            #expect(error?.code == .serverCertificateUntrusted)
            #expect(error?.failureURLString?.hasPrefix("https://localhost:\(server.port)") == true)
        }
    }

    @Test
    func aPinThatMatchesNothing_failsAsUntrusted() async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes
        let pin = Data(SHA256.hash(data: Data("matches nothing".utf8))).base64EncodedString()

        try await TrustTestServer.withServer(presenting: try pki.leaf(names: [.dns("localhost")])) { server in
            let error = await #expect(throws: URLError.self) {
                try await DataTask {
                    BaseURL("localhost:\(server.port)")
                    Session().requiredExecutor(.urlSession)
                    SecureConnection {
                        TrustRoots(rootPEM)
                        SPKIPinning {
                            SPKIHash(pin)
                        }
                    }
                }
                .result()
            }

            #expect(error?.code == .serverCertificateUntrusted)
        }
    }

    /// A `SecureConnection` that sets only a version still answers the challenge, so an unknown
    /// root fails the way it does with no `SecureConnection` at all.
    @Test
    func anUnknownRootUnderAVersionOnlySecureConnection_failsAsUntrusted() async throws {
        let pki = try TestPKI()

        try await TrustTestServer.withServer(presenting: try pki.leaf(names: [.dns("localhost")])) { server in
            let error = await #expect(throws: URLError.self) {
                try await DataTask {
                    BaseURL("localhost:\(server.port)")
                    Session().requiredExecutor(.urlSession)
                    SecureConnection()
                        .version(minimum: .v1_2)
                }
                .result()
            }

            #expect(error?.code == .serverCertificateUntrusted)
        }
    }
}

#endif
