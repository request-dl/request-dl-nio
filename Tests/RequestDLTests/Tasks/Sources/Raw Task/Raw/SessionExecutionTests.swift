//
// See LICENSE for this package's licensing information.
//

// This whole file drives `Internals.Session.client()`/`.execute(client:request:...)` and
// `RequestConfiguration.build(eventLoop:)` directly: the `.nio`-only low-level dispatch path
// `RawTask.executeTraced` itself uses, all three gated `#if canImport(NIOCore)` at their own
// declarations, with no `.urlSession` equivalent to take over here: that side of the same public
// API is already covered end to end by `DataTaskTests`/`RawTaskExecutorDispatchTests`.
#if canImport(NIOCore)

import SwiftAsyncTesting
import Testing

@testable import RequestDL
@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.UUID
import struct Foundation.URL
#endif

/// Executes `requestConfiguration` through `session` with caching bypassed, mirroring the
/// cache-then-execute orchestration `RawTask.result()` performs. This file drives
/// `Internals.Session` directly (no `Property` tree to resolve), so it takes over just the
/// `applyCompression()` + `client()` + `execute(client:request:...)` half of that pipeline
/// (`RawTask.executeTraced` is the other caller of the first of those).
///
/// Compression itself isn't read off `session.configuration`: it's already captured on
/// `requestConfiguration` (via `Property.compression(_:onDuplicateHeader:shouldCompressBodyData:)`)
/// by the time this runs, same as `RawTask.executeTraced` sees it.
private func execute(
    session: Internals.Session,
    requestConfiguration: RequestConfiguration
) async throws -> AsyncResponse {
    var requestConfiguration = requestConfiguration
    try requestConfiguration.applyCompression()

    let client = try await session.client()
    let request = try requestConfiguration.build(eventLoop: client.eventLoopGroup.any())

    let task = try await session.execute(
        client: client,
        request: request,
        url: requestConfiguration.url,
        readingMode: requestConfiguration.readingMode,
        uploadingBytes: requestConfiguration.body?.totalSize ?? .zero,
        cache: nil,
        logger: nil
    )

    return AsyncResponse(seed: task.seed, response: task.response)
}

// `session_whenUploadingFile_shouldBeValid` pushes 100MB through the same 2-thread event loop
// group (`Session.provider`, see below) that the other three tests here use for a prompt
// response; swift-testing runs `@Test`s in a suite concurrently by default, and the upload
// starves the group's threads until the others hit `connectTimeout`. `.serialized` keeps this
// suite's tests from overlapping, which the connection-pool tuning below alone didn't fix.
@Suite(.serialized, .concurrent(watchdogAffectedPlatformConcurrencyLimit), .nonFatalWatchdog)
struct SessionExecutionTests {

    final class TestState: Sendable {

        let uri: String
        let localServer: LocalServer
        let session: Internals.Session

        init() async throws {
            uri = "/" + UUID().uuidString
            localServer = try await .init(.standard)
            localServer.cleanup(at: uri)

            var configuration = Internals.Session.Configuration()
            var secureConnection = Internals.SecureConnection()

            secureConnection.certificateVerification = .some(.none)
            configuration.secureConnection = secureConnection

            // Same dedicated pool `Session.localServer` (see LocalServerSession.swift) gives the
            // rest of this suite family, not `.shared`. `.shared` is `MultiThreadedEventLoopGroup
            // .shared`, one thread, process-wide, and this file's own
            // `session_whenUploadingFile_shouldBeValid` pushes 100MB through it in the same run
            // as three tests that expect a prompt response; on that single thread, the upload
            // starves the others until they hit `connectTimeout`.
            configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 64

            // `LocalServer.ServerManager.shared`'s server-side group (LocalServer.swift) is also
            // process-wide, shared with every other LocalServer-backed suite; AsyncHTTPClient's
            // 10s default connect timeout can be too tight for this suite's requests when heavy
            // CI contention queues its TLS handshake behind other suites' traffic.
            configuration.timeout.connect = 60_000_000_000

            session = Internals.Session(
                provider: .identified("com.requestdl.tests.local-server", numberOfThreads: 2),
                configuration: configuration
            )
        }

        deinit {
            localServer.cleanup(at: uri)
        }
    }

    @Test
    func session_whenPerformingGet_shouldBeValid() async throws {
        let testState = try await TestState()
        // Given
        let session = testState.session

        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://" + testState.localServer.baseURL
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]

        // When
        let result = try await Array(execute(session: session, requestConfiguration: requestConfiguration))

        // Then
        #expect(result.count == 1)

        guard case .download? = result.first else {
            Issue.record("The obtained result is different from the expected result")
            return
        }
    }

    @Test
    func session_whenPerformingPostUploadingData_shouldBeValid() async throws {
        let testState = try await TestState()

        // Given
        let session = testState.session
        let length = 1_023
        let data = await Data.randomData(length: length)

        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://" + testState.localServer.baseURL
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]
        requestConfiguration.method = "POST"
        requestConfiguration.body = await RequestBody(buffers: [
            Internals.DataBuffer(data)
        ])

        // When
        let result = try await Array(execute(session: session, requestConfiguration: requestConfiguration))

        // Then
        let uploadSteps = result.compactMap { step -> UploadStep? in
            guard case .upload(let step) = step else {
                return nil
            }

            return step
        }

        // Whatever the chunking policy is, every part has to report the same total and the
        // parts have to add up to the body. Asserting a step count instead pinned the policy.
        #expect(uploadSteps.count == result.count - 1)
        #expect(uploadSteps.allSatisfy { $0.totalSize == length })
        #expect(uploadSteps.map(\.chunkSize).reduce(.zero, +) == length)

        // Regression guard: a body this small must go out in one chunk, not one byte at a time.
        #expect(uploadSteps.count == 1)

        guard case .download? = result.last else {
            Issue.record("The obtained result is different from the expected result")
            return
        }
    }

    /// An `AsyncResponse` iterated a second time replays its upload steps and its head, as it
    /// did in 4.5.7: only the body bytes are single use. The upload progress stream is therefore
    /// left `.unbounded`; this pins that on the real client rather than on a hand-built response.
    @Test
    func session_whenIteratedTwice_shouldReplayUploadSteps() async throws {
        let testState = try await TestState()

        // Given
        let session = testState.session
        let data = await Data.randomData(length: 1_023)

        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://" + testState.localServer.baseURL
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]
        requestConfiguration.method = "POST"
        requestConfiguration.body = await RequestBody(buffers: [
            Internals.DataBuffer(data)
        ])

        let response = try await execute(session: session, requestConfiguration: requestConfiguration)

        // When
        let first = try await Array(response)
        let second = try await Array(response)

        // Then
        func uploadSteps(_ steps: [ResponseStep]) -> [UploadStep] {
            steps.compactMap { step in
                guard case .upload(let step) = step else {
                    return nil
                }

                return step
            }
        }

        #expect(!uploadSteps(first).isEmpty)
        #expect(uploadSteps(second) == uploadSteps(first))
        #expect(second.count == first.count)
    }

    @Test
    func session_whenPerformingPostEmptyData_shouldBeValid() async throws {
        let testState = try await TestState()
        // Given
        let session = testState.session

        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://" + testState.localServer.baseURL
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]
        requestConfiguration.method = "POST"
        requestConfiguration.body = RequestBody(buffers: [])

        // When
        let result = try await Array(execute(session: session, requestConfiguration: requestConfiguration))

        // Then
        #expect(result.count == 1)

        guard case .download? = result.first else {
            Issue.record("The obtained result is different from the expected result")
            return
        }
    }

    @Test
    func session_whenUploadingFile_shouldBeValid() async throws {
        let testState = try await TestState()
        // Given
        let localServer = testState.localServer
        let testingSession = testState.session

        let certificates = Certificates().server()
        let message = "Hello World"

        let length = 100_000_000
        let fragment = 1_024 * 8

        let url = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("UploadingFile.txt")

        defer { url.scheduleRemoval() }
        try await url.createPathIfNeeded()

        var fileBuffer = await Internals.FileBuffer(url)
        await fileBuffer.writeData(Data.randomData(length: length))

        let response = try LocalServer.ResponseConfiguration(
            jsonObject: message
        )

        localServer.insert(response, at: testState.uri)

        // When
        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://\(localServer.baseURL)"
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]
        requestConfiguration.method = "POST"
        requestConfiguration.body = RequestBody(
            chunkSize: fragment,
            buffers: [fileBuffer]
        )

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .certificates([
            .init(certificates.certificateURL.absolutePath(percentEncoded: false), format: .pem)
        ])

        var configuration = testingSession.configuration
        configuration.secureConnection = secureConnection

        let session = Internals.Session(
            provider: testingSession.provider,
            configuration: configuration
        )

        let asyncResponse = try await execute(session: session, requestConfiguration: requestConfiguration)

        var uploadedBytes: [Int] = []
        var download: (ResponseHead, Data)?

        for try await result in asyncResponse {
            switch result {
            case .upload(let step):
                print("Send \(step.chunkSize) bytes of \(step.totalSize) (\(uploadedBytes.count))")
                uploadedBytes.append(step.chunkSize)
            case .download(let step):
                print("Head \(step.head.status.code) \(step.head.status.reason)")
                download = (step.head, try await Data(Array(step.bytes).joined()))
            }
        }

        // Then
        let uploadedTotal = uploadedBytes.reduce(.zero, +)

        #expect(fileBuffer.writerIndex == length)
        #expect(uploadedTotal == length)
        #expect(uploadedBytes.allSatisfy { $0 <= fragment })
        #expect(download != nil)
        #expect(download?.0.status.code == 200)
        #expect(
            try (download?.1).map(HTTPResult<String>.init)
                == HTTPResult(
                    receivedBytes: length,
                    response: message
                )
        )
    }

    @Test
    func session_whenCompressionEnabled_shouldSendCompressedBody() async throws {
        let testState = try await TestState()
        // Given
        let localServer = testState.localServer
        let testingSession = testState.session

        let certificates = Certificates().server()
        let message = "Hello World"

        // Highly-compressible: a single repeated byte, so gzip shrinks it drastically.
        let payload = Data(String(repeating: "a", count: 100_000).utf8)

        let response = try LocalServer.ResponseConfiguration(
            jsonObject: message
        )

        localServer.insert(response, at: testState.uri)

        // When
        var requestConfiguration = RequestConfiguration()
        requestConfiguration.baseURL = "https://\(localServer.baseURL)"
        requestConfiguration.pathComponents = [testState.uri.trimmingCharacters(in: .init(charactersIn: "/"))]
        requestConfiguration.method = "POST"
        requestConfiguration.body = await RequestBody(buffers: [Internals.DataBuffer(payload)])
        requestConfiguration.compression = InternalsCompressionAlgorithmAdapter(algorithm: GzipAlgorithm())

        var secureConnection = Internals.SecureConnection()
        secureConnection.trustRoots = .certificates([
            .init(certificates.certificateURL.absolutePath(percentEncoded: false), format: .pem)
        ])

        var configuration = testingSession.configuration
        configuration.secureConnection = secureConnection

        let session = Internals.Session(
            provider: testingSession.provider,
            configuration: configuration
        )

        let asyncResponse = try await execute(session: session, requestConfiguration: requestConfiguration)

        var download: (ResponseHead, Data)?

        for try await result in asyncResponse {
            if case .download(let step) = result {
                download = (step.head, try await Data(Array(step.bytes).joined()))
            }
        }

        // Then
        let result = try (download?.1).map(HTTPResult<String>.init)

        #expect(result?.response == message)

        // The server only ever sees the wire bytes it read, so a `receivedBytes` well below the
        // original payload size is proof the request body actually went out gzip-compressed.
        let receivedBytes = try #require(result?.receivedBytes)
        #expect(receivedBytes < payload.count / 2)
    }
}

#endif
