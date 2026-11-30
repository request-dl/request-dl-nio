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

/// An HTTPS response with no length ends when the server closes the connection. Through an HTTP
/// proxy the TLS runs inside the tunnel, and the close of that tunnel is the end of the body.
struct ProxyCloseDelimitedResponseTests {

    @Test(arguments: TLSTestExecutor.nioCases)
    func aCloseDelimitedResponseThroughAProxy_isReadToTheEnd(_ executor: TLSTestExecutor) async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes
        let proxy = try await LocalHTTPConnectProxy.start()

        do {
            try await TrustTestServer.withServer(
                presenting: try pki.leaf(names: [.dns("localhost")]),
                framing: .closeDelimited
            ) { server in
                let request = {
                    try await DataTask {
                        BaseURL("localhost:\(server.port)")
                        Session().requiredExecutor(executor.value)
                        Proxy(host: proxy.host, port: proxy.port, connection: .http)
                        SecureConnection {
                            TrustRoots(rootPEM)
                        }
                    }
                    .result()
                }

                #if canImport(Darwin)
                // AsyncHTTPClient's Network.framework path fails the request with
                // `ChannelError.ioOnClosedChannel` when the tunnel closes after the body.
                if executor == .nioTransportServices {
                    await withKnownIssue("NTS through a proxy fails a close-delimited response") {
                        let result = try await request()
                        #expect(String(decoding: result.payload, as: UTF8.self) == "ok")
                    }
                    return
                }
                #endif

                let result = try await request()
                #expect(result.head.status.code == 200)
                #expect(String(decoding: result.payload, as: UTF8.self) == "ok")
            }
        } catch {
            try? await proxy.shutdown()
            throw error
        }

        try await proxy.shutdown()
    }

    @Test(arguments: TLSTestExecutor.nioCases)
    func aCloseDelimitedResponseWithoutAProxy_isReadToTheEnd(_ executor: TLSTestExecutor) async throws {
        let pki = try TestPKI()
        let rootPEM = try pki.root.pemBytes

        try await TrustTestServer.withServer(
            presenting: try pki.leaf(names: [.dns("localhost")]),
            framing: .closeDelimited
        ) { server in
            let result = try await DataTask {
                BaseURL("localhost:\(server.port)")
                Session().requiredExecutor(executor.value)
                SecureConnection {
                    TrustRoots(rootPEM)
                }
            }
            .result()

            #expect(result.head.status.code == 200)
            #expect(String(decoding: result.payload, as: UTF8.self) == "ok")
        }
    }
}

#endif
