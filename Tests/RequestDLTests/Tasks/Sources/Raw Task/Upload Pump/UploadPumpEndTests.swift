//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Testing

@testable import RequestDL
@testable import RequestDLTestSupport

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.URL
import struct Foundation.UUID
#endif

/// An upload that ends while it waits for the network to take more of its body must not leave the
/// task that sends the body behind.
///
/// The task waits on the future of its last write, which AsyncHTTPClient holds while the
/// connection is not writable. When the exchange fails, is cancelled or is redirected at that
/// moment, the fork drops that future without completing it, and the task stays suspended for the
/// life of the process with the body it holds: for a file, an open descriptor. These tests send a
/// file body many times to a server that does not read it, end each exchange in one of those three
/// ways, and count the descriptors still open on the file afterwards.
@Suite(.serialized, .nonFatalWatchdog)
struct UploadPumpEndTests {

    /// Far more than the socket buffers on loopback hold, so the body is waiting on back-pressure
    /// when the exchange ends.
    private static let bodySize = 8 * 1_024 * 1_024

    private static let uploads = 10

    static let executors = TransferTestExecutor.allCases.filter(\.isNIO)

    // MARK: - Tests

    @Test(.timeLimit(.minutes(2)), arguments: executors)
    func whenTheConnectionIsResetWhileTheBodyWaits_noDescriptorIsLeftOpen(
        executor: TransferTestExecutor
    ) async throws {
        try await withBodyFile { fileURL, server in
            for _ in 0..<Self.uploads {
                await #expect(throws: (any Error).self) {
                    try await Self.upload(fileURL, to: server, path: "/reset", executor: executor)
                }
            }

            #expect(await Self.openDescriptorsSettle(on: fileURL) == 0)
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: executors)
    func whenTheServerRedirectsBeforeReadingTheBody_noDescriptorIsLeftOpen(
        executor: TransferTestExecutor
    ) async throws {
        try await withBodyFile { fileURL, server in
            for _ in 0..<Self.uploads {
                let status = try await Self.upload(fileURL, to: server, path: "/redirect", executor: executor)
                #expect(status == 200)
            }

            #expect(server.sinkBytes == Self.bodySize * Self.uploads)
            #expect(await Self.openDescriptorsSettle(on: fileURL) == 0)
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: executors)
    func whenTheUploadIsCancelledWhileTheBodyWaits_noDescriptorIsLeftOpen(
        executor: TransferTestExecutor
    ) async throws {
        try await withBodyFile { fileURL, server in
            for index in 0..<Self.uploads {
                let task = Task {
                    try await Self.upload(fileURL, to: server, path: "/stall", executor: executor)
                }

                // Cancelled once the server has the head and the body is stuck behind it.
                try await eventually(timeout: 10) {
                    server.stalledHeads > index
                }
                try await Task.sleep(for: .milliseconds(100))

                task.cancel()
                _ = await task.result
            }

            #expect(await Self.openDescriptorsSettle(on: fileURL) == 0)
        }
    }

    // MARK: - Private methods

    private static func upload(
        _ fileURL: URL,
        to server: UploadScenarioServer,
        path: String,
        executor: TransferTestExecutor
    ) async throws -> UInt {
        let result = try await UploadTask {
            BaseURL(.http, host: "127.0.0.1:\(server.port)")
            Path(path)
            RequestMethod(.post)
            executor.pinnedSession
            Payload(url: fileURL, contentType: .octetStream)
        }
        .collectData()
        .result()

        return result.head.status.code
    }

    private func withBodyFile(
        _ body: (URL, UploadScenarioServer) async throws -> Void
    ) async throws {
        try await withTemporaryFileURL("upload-pump-end-\(UUID().uuidString).bin") { fileURL in
            try Data(repeating: 0x2A, count: Self.bodySize).write(to: fileURL)

            let server = try await UploadScenarioServer()

            do {
                try await body(fileURL, server)
            } catch {
                await server.stop()
                throw error
            }

            await server.stop()
        }
    }

    /// The descriptors of this process open on `fileURL`, once they stop changing: a pump that ends
    /// closes its file from a task of its own, a moment after the request returned.
    private static func openDescriptorsSettle(on fileURL: URL) async -> Int {
        var count = openDescriptors(on: fileURL)
        let deadline = ContinuousClock.now + .seconds(5)

        while count > 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            count = openDescriptors(on: fileURL)
        }

        return count
    }

    /// Matched on the file's name, which is unique to the test: the path a descriptor reports is
    /// the resolved one (`/private/var/...` on Darwin).
    private static func openDescriptors(on fileURL: URL) -> Int {
        let name = fileURL.lastPathComponent
        var count = 0

        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for descriptor in 0..<getdtablesize() {
            let found = buffer.withUnsafeMutableBufferPointer {
                fcntl(descriptor, F_GETPATH, $0.baseAddress!) != -1
            }

            if found, Self.path(in: buffer).hasSuffix("/" + name) {
                count += 1
            }
        }
        #elseif canImport(Glibc)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        for descriptor in 0..<getdtablesize() {
            let length = buffer.withUnsafeMutableBufferPointer {
                readlink("/proc/self/fd/\(descriptor)", $0.baseAddress!, $0.count - 1)
            }

            if length > 0 {
                buffer[length] = 0
                if Self.path(in: buffer).hasSuffix("/" + name) {
                    count += 1
                }
            }
        }
        #endif

        return count
    }

    /// The path a C buffer holds, up to its terminating zero.
    private static func path(in buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

#endif
