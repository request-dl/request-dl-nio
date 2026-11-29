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
import struct Foundation.Data
#endif

/// A server that answers a streaming upload with a `2xx`, keep-alive, with a body or without one (a
/// `204`, or a `Content-Length: 0`), as soon as it has the head, and keeps the connection open
/// while the client is still sending.
///
/// AsyncHTTPClient used to finish the task here and keep the connection (or, over HTTP/2, the
/// stream) leased until the server closed it: the answer arrived, and every later request to that
/// host waited for a connection that never came back. With a limit of one connection per host,
/// the second request of the same session failed with its deadline. The fork this package
/// requires (1.42.5) cancels the request once the task is finished and its body is not, so the
/// connection is closed and the next request opens another. 1.42.4 did it for an answer with a
/// body; an answer with none (a `204`, a `Content-Length: 0`) finishes the task at the head, and
/// the connection stayed leased until 1.42.5. The upload ends there: the server may answer before
/// it has all of the body, and what the client had not sent is not sent.
///
/// The two uploads are the two ways the body can be when the answer arrives: parked, because the
/// server is not reading it, and still being written, because the server reads it slowly. Either
/// way the upload is not finished when the second request is made, and the server proves it by
/// the bytes it got.
@Suite(.serialized, .concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct EarlyResponseConnectionReleaseTests {

    // MARK: - Private types

    private struct TimedOut: Error {}

    /// More than any socket buffer or HTTP/2 window holds, and far more than the server reads
    /// while the test runs.
    private static let bodySize = 32 * 1_024 * 1_024

    /// Every executor built on AsyncHTTPClient that this build has.
    static let executors = TransferTestExecutor.allCases.filter(\.isNIO)

    /// What the server answers with, and what it does with the rest of the upload.
    struct Scenario: Sendable, CustomTestStringConvertible {

        enum Answer: String, Sendable {
            case withBody = "200 with a body"
            case noContent = "204"
            case emptyContentLength = "200 with Content-Length: 0"
        }

        let answer: Answer
        let requestBody: EarlyResponseServer.RequestBody

        var status: Int {
            answer == .noContent ? 204 : 200
        }

        var emptyBody: Bool {
            answer != .withBody
        }

        var testDescription: String {
            "\(answer.rawValue), \(requestBody == .stalled ? "body stalled" : "body still being written")"
        }
    }

    static let scenarios: [Scenario] = [Scenario.Answer.withBody, .noContent, .emptyContentLength].flatMap { answer in
        [EarlyResponseServer.RequestBody.stalled, .trickle].map { Scenario(answer: answer, requestBody: $0) }
    }

    // MARK: - Tests

    @Test(.timeLimit(.minutes(2)), arguments: executors, scenarios)
    func http1_whenTheServerAnswersWhileTheBodyIsStillOpen_theNextRequestOfTheSessionIsServed(
        executor: TransferTestExecutor,
        scenario: Scenario
    ) async throws {
        // Given
        let server = try await EarlyResponseServer(
            status: scenario.status,
            keepAlive: true,
            requestBody: scenario.requestBody,
            emptyBody: scenario.emptyBody
        )
        let session = executor.pinnedSession.maximumConnectionsPerHost(1)

        // When
        let first: TaskResult<Data>
        let second: TaskResult<Data>

        do {
            first = try await Self.within(seconds: 30) {
                try await UploadTask {
                    BaseURL(.http, host: "127.0.0.1:\(server.port)")
                    Path("/first")
                    RequestMethod(.post)
                    session
                    Payload(data: Data(repeating: 0x2A, count: Self.bodySize))
                }
                .collectData()
                .result()
            }

            second = try await Self.within(seconds: 15) {
                try await DataTask {
                    BaseURL(.http, host: "127.0.0.1:\(server.port)")
                    Path("/second")
                    session
                }
                .result()
            }
        } catch {
            await server.stop()
            throw error
        }

        let uploaded = server.receivedBodyBytes
        await server.stop()

        // Then
        #expect(first.head.status.code == scenario.status)
        #expect(second.head.status.code == scenario.status)
        #expect(uploaded < Self.bodySize)
    }

    @Test(.timeLimit(.minutes(2)), arguments: executors, scenarios)
    func http2_whenTheServerAnswersWhileTheBodyIsStillOpen_theNextRequestOfTheSessionIsServed(
        executor: TransferTestExecutor,
        scenario: Scenario
    ) async throws {
        // Given: the server only speaks `h2`, so a request that completes went over it, and it
        // allows one stream at a time.
        let server = try await HTTP2EarlyResponseServer(
            requestBody: scenario.requestBody,
            status: scenario.status == 204 ? .noContent : .ok,
            emptyBody: scenario.emptyBody
        )
        let certificate = Certificates().server()
        let trustedCertificate = certificate.certificateURL.absolutePath(percentEncoded: false)
        let session = executor.pinnedSession.maximumConnectionsPerHost(1)

        // When
        let first: TaskResult<Data>
        let second: TaskResult<Data>

        do {
            first = try await Self.within(seconds: 30) {
                try await UploadTask {
                    BaseURL(server.baseURL)
                    Path("/first")
                    RequestMethod(.post)
                    session

                    SecureConnection {
                        TrustRoots(trustedCertificate)
                    }

                    Payload(data: Data(repeating: 0x2A, count: Self.bodySize))
                }
                .collectData()
                .result()
            }

            second = try await Self.within(seconds: 15) {
                try await DataTask {
                    BaseURL(server.baseURL)
                    Path("/second")
                    session

                    SecureConnection {
                        TrustRoots(trustedCertificate)
                    }
                }
                .result()
            }
        } catch {
            await server.stop()
            throw error
        }

        let uploaded = server.receivedBodyBytes
        await server.stop()

        // Then
        #expect(first.head.status.code == scenario.status)
        #expect(second.head.status.code == scenario.status)
        #expect(uploaded < Self.bodySize)
    }

    // MARK: - Private methods

    /// `operation` with a limit of time of its own: a request that waits for a connection that
    /// never comes back is a failure that says so, instead of a suite that never ends.
    private static func within<Value: Sendable>(
        seconds: UInt64,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask(operation: operation)

            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                throw TimedOut()
            }

            defer { group.cancelAll() }

            guard let result = try await group.next() else {
                throw TimedOut()
            }

            return result
        }
    }
}

#endif
