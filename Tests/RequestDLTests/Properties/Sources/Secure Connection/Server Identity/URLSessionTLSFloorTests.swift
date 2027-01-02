//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin) && canImport(NIOCore)

import NIOSSL
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// `.urlSession` refuses TLS 1.0 and 1.1 unless the caller asks for them, as `.nio` and
/// `.nioTransportServices` do, and accepts them when the minimum allows it.
///
/// On macOS 27.2 the system's own default already refuses them, so the first test passes there
/// without RequestDL's floor; it guards older systems.
struct URLSessionTLSFloorTests {

    @Test
    func aServerCappedAtTLS11_isRefusedByDefault() async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(
            presenting: try pki.leaf(names: [.dns("localhost")]),
            minimumTLSVersion: .tlsv1,
            maximumTLSVersion: .tlsv11
        ) { server in
            await #expect(throws: (any Error).self) {
                try await DataTask {
                    BaseURL("localhost:\(server.port)")
                    Session().requiredExecutor(.urlSession)
                    SecureConnection {
                        TrustRoots(rootPEM)
                    }
                }
                .result()
            }
        }
    }

    @Test
    func aServerCappedAtTLS11_isAcceptedWhenTheMinimumAllowsIt() async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(
            presenting: try pki.leaf(names: [.dns("localhost")]),
            minimumTLSVersion: .tlsv1,
            maximumTLSVersion: .tlsv11
        ) { server in
            let result = try await DataTask {
                BaseURL("localhost:\(server.port)")
                Session().requiredExecutor(.urlSession)
                SecureConnection {
                    TrustRoots(rootPEM)
                }
                .version(minimum: .v1_1)
            }
            .result()

            #expect(result.head.status.code == 200)
        }
    }
}

#endif
