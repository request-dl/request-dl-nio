//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.UUID
import struct Foundation.Data
#endif

/// Only the executor-agnostic half of this suite: every test here runs whichever executor
/// `resolveExecutor()` picks on its own, with nothing pinning it to `.nio`/`.nioTransportServices`
/// specifically. The half that does (mTLS, PSK, `.nioTransportServices`-specific trust-evaluator
/// regressions, `requiredExecutor(_:)` against `.nio`/`.nioTransportServices`) lives in
/// `DataTaskTests+NIO.swift`, which needs NIOCore to exist at all.
struct DataTaskTests {

    @Test
    func dataTask() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        let certificate = Certificates().server()
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(
            jsonObject: output
        )

        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        // When
        let data = try await DataTask {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session.localServer

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }
        }
        .extractPayload()
        .result()

        let result = try HTTPResult<String>(data)

        // Then
        #expect(result.response == output)
    }

    /// A deadline this short is guaranteed to already have elapsed by the time the request even
    /// reaches the network: deterministic without needing an artificially slow server, the same
    /// technique real-network cancellation tests elsewhere in this suite rely on.
    @Test
    func dataTask_whenResourceTimeoutAlreadyElapsed_throwsResourceTimeoutError() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        let certificate = Certificates().server()

        let response = try LocalServer.ResponseConfiguration(jsonObject: "Hello World")
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        // When / Then
        await #expect(throws: ResourceTimeoutError.self) {
            try await DataTask {
                BaseURL(localServer.baseURL)
                Path(uri)

                Session.localServer
                Timeout(.nanoseconds(1), for: .resource)

                SecureConnection {
                    TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
                }
            }
            .extractPayload()
            .result()
        }
    }

    @Test
    func dataTask_whenResourceTimeoutNotExceeded_completesNormally() async throws {
        // Given
        let localServer = try await LocalServer(.standard)
        let uri = "/" + UUID().uuidString

        let certificate = Certificates().server()
        let output = "Hello World"

        let response = try LocalServer.ResponseConfiguration(jsonObject: output)
        localServer.cleanup(at: uri)
        localServer.insert(response, at: uri)
        defer { localServer.cleanup(at: uri) }

        // When
        let data = try await DataTask {
            BaseURL(localServer.baseURL)
            Path(uri)

            Session.localServer
            // Wide on purpose: the pre-flight steps ahead of the request share this same budget too
            // (descriptor hooks, client resolution, network-path waiting), so a contended CI
            // simulator adding real seconds to each of those must not turn "completes normally"
            // into a false timeout.
            Timeout(.seconds(90), for: .resource)

            SecureConnection {
                TrustRoots(certificate.certificateURL.absolutePath(percentEncoded: false))
            }
        }
        .extractPayload()
        .result()

        let result = try HTTPResult<String>(data)

        // Then
        #expect(result.response == output)
    }

    /// Stands in for any pre-flight step that can block for an unbounded stretch before the
    /// request itself starts: a descriptor hook doing its own I/O here, but equally a client
    /// cache entry whose lock is held by a slow neighbour, or a system-proxy PAC script being
    /// fetched and evaluated over the network.
    ///
    /// Reaching the deadline through a hook is what makes that class of stall testable at all:
    /// unlike the others, it is the one the caller supplies themselves.
    private struct StallingDescriptor: TaskDescriptor {

        func describe(_ context: TaskDescriptorContext) async throws -> Bool {
            try await _Concurrency.Task.sleep(nanoseconds: 300_000_000_000)
            return true
        }
    }

    @available(iOS 16, tvOS 16, watchOS 9, macOS 13, *)
    @Test
    func dataTask_whenAPreFlightStepStallsPastTheResourceTimeout_throwsInsteadOfWaitingItOut()
        async throws
    {
        // Given: a `.resource` budget far shorter than a pre-flight step that runs before the
        // request is ever sent.
        let task = DataTask {
            BaseURL("example.com")
            Timeout(.milliseconds(200), for: .resource)
        }
        .description(StallingDescriptor()) { _ in }

        // When
        let clock = ContinuousClock()
        let start = clock.now

        await #expect(throws: ResourceTimeoutError.self) {
            _ = try await task.result()
        }

        let elapsed = clock.now - start

        // Then: the budget bounds that step too, rather than starting to count only once it is
        // done. What a regression looks like here is waiting the stall out in full, 300s, and not
        // missing the deadline by a hair, so the limit is far below that and far above what a
        // contended CI simulator takes to cancel a `Task.sleep`, which has been seen to be 27s
        // (it still has to wait for a free cooperative-pool thread).
        #expect(elapsed < .seconds(200))
    }

    #if !canImport(NIOCore) && canImport(Darwin)
    /// Without the `NIOTransport` trait `.urlSession` is the only executor, with no pin needed to get
    /// it. A `DNSOverride` it cannot apply must not be dropped: the request would go to the address
    /// DNS gives, with its credentials. Only a build with the trait off runs this one.
    @Test
    func dataTask_withoutNIO_whenTheSessionNeedsOneOnlyNIOHas_throwsBeforeAnyNetworkIO() async throws {
        // Given
        let task = DataTask {
            BaseURL("api.example.com")
            DNSOverride("10.0.0.1", from: "api.example.com")
        }
        .extractPayload()

        // When / Then
        let error = await #expect(throws: ExecutorRequirementError.self) {
            try await task.result()
        }

        #expect(error?.requiredExecutor == .urlSession)
        #expect(error?.reasons == [.dnsOverrideUnderURLSession])
        #expect(error?.description.contains("NIOTransport") == true)
    }
    #endif
}
