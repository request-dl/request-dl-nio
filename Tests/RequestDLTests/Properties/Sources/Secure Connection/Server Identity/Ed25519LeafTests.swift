//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A server whose leaf has an Ed25519 key.
struct Ed25519LeafTests {

    @Test(arguments: TLSTestExecutor.allCases)
    func anEd25519Leaf_isRefusedByDefault(_ executor: TLSTestExecutor) async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(presenting: try pki.leaf(names: [.dns("localhost")], keyType: .ed25519)) {
            server in
            await #expect(throws: (any Error).self) {
                try await DataTask {
                    BaseURL("localhost:\(server.port)")
                    Session().requiredExecutor(executor.value)
                    Timeout(.seconds(3), for: .connect)
                    SecureConnection {
                        TrustRoots(rootPEM)
                    }
                }
                .result()
            }
        }
    }

    @Test
    func anEd25519Leaf_isAcceptedOnNIOWhenTheAlgorithmIsAllowed() async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(presenting: try pki.leaf(names: [.dns("localhost")], keyType: .ed25519)) {
            server in
            let result = try await DataTask {
                BaseURL("localhost:\(server.port)")
                Session().requiredExecutor(.nio)
                Timeout(.seconds(3), for: .connect)
                SecureConnection {
                    TrustRoots(rootPEM)
                }
                .verifySignatureAlgorithms(.ed25519, .ecdsaSecp256R1Sha256)
            }
            .result()

            #expect(result.head.status.code == 200)
        }
    }
}

#endif
