//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream
import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

struct InternalsAsyncResponseTests {

    @Test
    func response_whenOnlyUploading_shouldReceiveParts() async throws {
        // Given
        let uploadingBytes = 16
        let parts = 0..<uploadingBytes
        let configuration = response(uploadingBytes: uploadingBytes)

        // When
        for part in parts {
            configuration.upload.append(.success(part))
        }

        configuration.upload.close()
        configuration.head.close()
        configuration.download.close()

        let received = try await Array(configuration.response)

        // Then
        #expect(
            received
                == parts.map {
                    .upload(
                        .init(
                            chunkSize: $0,
                            totalSize: uploadingBytes
                        )
                    )
                }
        )
    }

    @Test
    func response_whenOnlyHead_shouldReceiveHead() async throws {
        // Given
        let configuration = response()

        let head = Internals.ResponseHead(
            url: "https://127.0.0.1",
            status: .init(code: 200, reason: "OK"),
            version: .init(minor: .zero, major: 1),
            headers: .init(),
            isKeepAlive: false
        )

        // When
        configuration.head.append(.success(head))

        configuration.upload.close()
        configuration.head.close()
        configuration.download.close()

        let received = try await Array(configuration.response)

        // Then
        #expect(
            received == [
                .download(
                    .init(
                        head: head,
                        bytes: .init(
                            logger: nil,
                            totalSize: .zero,
                            stream: configuration.download
                        )
                    )
                )
            ]
        )
    }

    @Test
    func response_whenHeadWithBytes_shouldReceiveHeadAndBytes() async throws {
        // Given
        let configuration = response()

        let data = await Data.randomData(length: 100_000_000)

        let head = Internals.ResponseHead(
            url: "https://127.0.0.1",
            status: .init(code: 200, reason: "OK"),
            version: .init(minor: .zero, major: 1),
            headers: [.init(name: "Content-Length", value: String(data.count))],
            isKeepAlive: false
        )

        // When
        configuration.head.append(.success(head))
        configuration.download.append(.success(.init(data)))

        configuration.upload.close()
        configuration.head.close()
        configuration.download.close()

        let received = try await Array(configuration.response)

        // Then
        #expect(
            received == [
                .download(
                    .init(
                        head: head,
                        bytes: .init(
                            logger: nil,
                            totalSize: data.count,
                            stream: configuration.download
                        )
                    )
                )
            ]
        )
    }

    /// Pins the contract of iterating one response more than once, which is what 4.5.7 did and
    /// what the upload stream's default (`.unbounded`) policy provides: every iterator replays
    /// the upload steps and the head, and only the body bytes are single use, surfacing
    /// `AlreadyConsumedError` when the second iterator reads them.
    @Test
    func response_whenIteratedTwice_shouldReplayUploadAndHeadAndFailOnlyOnBodyBytes() async throws {
        // Given
        let uploadingBytes = 8
        let parts = 0..<3

        let configuration = response(
            uploadingBytes: uploadingBytes,
            download: .init(bufferingPolicy: .untilFirstIteration)
        )

        let head = Internals.ResponseHead(
            url: "https://127.0.0.1",
            status: .init(code: 200, reason: "OK"),
            version: .init(minor: .zero, major: 1),
            headers: [.init(name: "Content-Length", value: "3")],
            isKeepAlive: false
        )

        for part in parts {
            configuration.upload.append(.success(part))
        }

        configuration.head.append(.success(head))
        configuration.download.append(.success(.init(Data([1, 2, 3]))))

        configuration.upload.close()
        configuration.head.close()
        configuration.download.close()

        func steps() async throws -> (uploads: [Internals.UploadStep], head: Internals.ResponseHead?, bytes: Int) {
            var uploads: [Internals.UploadStep] = []
            var head: Internals.ResponseHead?
            var bytes = 0

            for try await step in configuration.response {
                switch step {
                case .upload(let step):
                    uploads.append(step)
                case .download(let step):
                    head = step.head

                    for try await chunk in step.bytes {
                        bytes += chunk.count
                    }
                }
            }

            return (uploads, head, bytes)
        }

        // When
        let first = try await steps()

        var secondUploads: [Internals.UploadStep] = []
        var secondHead: Internals.ResponseHead?
        var secondError: Error?

        do {
            _ = try await steps()
        } catch {
            secondError = error
        }

        var iterator = configuration.response.makeAsyncIterator()
        while let step = try await iterator.next() {
            switch step {
            case .upload(let step):
                secondUploads.append(step)
            case .download(let step):
                secondHead = step.head
            }
        }

        // Then
        #expect(first.uploads.map(\.chunkSize) == Array(parts))
        #expect(first.head == head)
        #expect(first.bytes == 3)

        #expect(secondError is AlreadyConsumedError)
        #expect(secondUploads.map(\.chunkSize) == Array(parts))
        #expect(secondHead == head)
    }

    // MARK: - One `304`, two readers

    /// Opens once, for whoever waits at it.
    private actor Gate {

        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            isOpen = true
            for waiter in waiters {
                waiter.resume()
            }

            waiters = []
        }

        func wait() async {
            guard !isOpen else {
                return
            }

            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private final class Calls: @unchecked Sendable {

        private let lock = Lock()
        private var _started = 0
        private var _wasCancelledAtTheEnd = false

        var started: Int { lock.withLock { _started } }
        var wasCancelledAtTheEnd: Bool { lock.withLock { _wasCancelledAtTheEnd } }

        func start() { lock.withLock { _started += 1 } }
        func end(cancelled: Bool) { lock.withLock { _wasCancelledAtTheEnd = cancelled } }
    }

    /// Whether `task` ended within `seconds`, whatever the way. Not a task group: a group waits for
    /// its children, and one of them would be waiting for a task that has not ended.
    private func returns(within seconds: Int, _ task: Task<[UInt], any Error>) async -> Bool {
        let ended = Calls()

        Task {
            _ = await task.result
            ended.end(cancelled: true)
        }

        for _ in 0..<(seconds * 100) where !ended.wasCancelledAtTheEnd {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        return ended.wasCancelledAtTheEnd
    }

    private func notModifiedHead() -> Internals.ResponseHead {
        .init(
            url: "https://127.0.0.1",
            status: .init(code: 304, reason: "Not Modified"),
            version: .init(minor: .zero, major: 1),
            headers: .init(),
            isKeepAlive: false
        )
    }

    private func steps(of response: Internals.AsyncResponse) async throws -> [UInt] {
        var codes: [UInt] = []

        for try await step in response {
            if case .download(let step) = step {
                codes.append(step.head.status.code)
            }
        }

        return codes
    }

    /// Two tasks read one response and meet the same `304`. One of them is cancelled while what
    /// stands in for the `304` is still being made: it returns at once, and the other one is still
    /// given the response, which was not cancelled for it.
    @Test
    func notModified_whenOneOfTwoReadersIsCancelled_returnsAtOnceAndKeepsTheWorkForTheOther() async throws {
        // Given
        let gate = Gate()
        let calls = Calls()

        let replacement = response()
        replacement.head.append(
            .success(
                .init(
                    url: "https://127.0.0.1",
                    status: .init(code: 200, reason: "OK"),
                    version: .init(minor: .zero, major: 1),
                    headers: .init(),
                    isKeepAlive: false
                )
            )
        )
        replacement.upload.close()
        replacement.head.close()
        replacement.download.close()

        let original = response()
        original.head.append(.success(notModifiedHead()))
        original.upload.close()
        original.head.close()
        original.download.close()

        let shared = original.response.replacingNotModified { _ in
            calls.start()
            await gate.wait()
            calls.end(cancelled: _Concurrency.Task.isCancelled)
            return replacement.response
        }

        let first = Task { try await steps(of: shared) }
        let second = Task { try await steps(of: shared) }

        // Both are waiting for the one run that started.
        for _ in 0..<200 where calls.started == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(calls.started == 1)

        // When
        second.cancel()

        let returned = await returns(within: 5, second)

        // Then: it returned with the gate still closed.
        #expect(returned)

        await gate.open()

        let codes = try await first.value
        #expect(codes == [200])
        #expect(calls.started == 1)
        #expect(calls.wasCancelledAtTheEnd == false)
    }

    /// The only reader that is left is the one that cancels: the work goes with it.
    @Test
    func notModified_whenTheLastReaderIsCancelled_cancelsTheWork() async throws {
        // Given
        let gate = Gate()
        let calls = Calls()

        let original = response()
        original.head.append(.success(notModifiedHead()))
        original.upload.close()
        original.head.close()
        original.download.close()

        let shared = original.response.replacingNotModified { _ in
            calls.start()
            await gate.wait()
            calls.end(cancelled: _Concurrency.Task.isCancelled)
            throw CancellationError()
        }

        let reader = Task { try await steps(of: shared) }

        for _ in 0..<200 where calls.started == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // When
        reader.cancel()
        let returned = await returns(within: 5, reader)

        await gate.open()

        // Then
        #expect(returned)
        await #expect(throws: CancellationError.self) { try await reader.value }

        for _ in 0..<200 where !calls.wasCancelledAtTheEnd {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(calls.wasCancelledAtTheEnd)
    }
}

extension InternalsAsyncResponseTests {

    fileprivate struct Configuration {
        let uploadingBytes: Int
        let upload: Internals.AsyncStream<Int>
        let head: Internals.AsyncStream<Internals.ResponseHead>
        let download: Internals.AsyncStream<Internals.Chunk>
        let response: Internals.AsyncResponse
    }

    fileprivate func response(
        uploadingBytes: Int = .zero,
        upload: Internals.AsyncStream<Int> = .init(),
        head: Internals.AsyncStream<Internals.ResponseHead> = .init(),
        download: Internals.AsyncStream<Internals.Chunk> = .init()
    ) -> Configuration {
        let response = Internals.AsyncResponse(
            logger: nil,
            uploadingBytes: uploadingBytes,
            upload: upload,
            decompressionDispatch: .skip,
            readingMode: .passthrough,
            head: head,
            download: download
        )

        return .init(
            uploadingBytes: uploadingBytes,
            upload: upload,
            head: head,
            download: download,
            response: response
        )
    }
}
