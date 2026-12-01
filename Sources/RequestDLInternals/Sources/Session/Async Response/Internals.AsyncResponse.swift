//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream

extension Internals {

    package struct AsyncResponse: Sendable, AsyncSequence {

        package struct Iterator: Sendable, AsyncIteratorProtocol {

            // MARK: - Internal properties

            package let logger: Internals.TaskLogger?
            package let uploadingBytes: Int
            package let upload: AsyncStream<Int>.AsyncIterator?
            package let decompressionDispatch: Internals.ManualDecompressionDispatch
            package let readingMode: Internals.DownloadStep.ReadingMode
            package let download:
                (
                    head: Internals.AsyncStream<Internals.ResponseHead>,
                    bytes: Internals.AsyncStream<Internals.Chunk>
                )?
            package let notModified: NotModified?
            package let headReceived: HeadReceived?

            // MARK: - Internal methods

            package mutating func next() async throws -> Element? {
                if var upload = upload, let chunkSize = try await upload.next() {
                    self = .init(
                        logger: logger,
                        uploadingBytes: uploadingBytes,
                        upload: upload,
                        decompressionDispatch: decompressionDispatch,
                        readingMode: readingMode,
                        download: download,
                        notModified: notModified,
                        headReceived: headReceived
                    )

                    return .upload(
                        .init(
                            chunkSize: chunkSize,
                            totalSize: uploadingBytes
                        )
                    )
                }

                guard let (heads, data) = download else {
                    return nil
                }

                var lastHead: Internals.ResponseHead?

                for try await head in heads {
                    lastHead = head
                }

                var bytes = data
                var dispatch = decompressionDispatch

                if let headReceived, let head = lastHead {
                    await headReceived(head)
                }

                // The answer to a conditional request that says the response the caller already
                // has is the one to use: the caller is given that one, which is whole, and not an
                // answer with no body.
                if let notModified, let head = lastHead, head.status.code == 304 {
                    let replacement = try await notModified(head)
                    var replacementHead: Internals.ResponseHead?

                    for try await head in replacement.head {
                        replacementHead = head
                    }

                    lastHead = replacementHead
                    bytes = replacement.download
                    dispatch = replacement.decompressionDispatch
                }

                self = .init(
                    logger: logger,
                    uploadingBytes: uploadingBytes,
                    upload: nil,
                    decompressionDispatch: decompressionDispatch,
                    readingMode: readingMode,
                    download: nil,
                    notModified: nil,
                    headReceived: nil
                )

                return try lastHead.map { head in
                    // `Content-Length` counts the encoded bytes, which are not the ones the reader
                    // gets once the body is decoded (by the system, the transport, or here). Not
                    // reported then, as for a chunked body: the rule `ExecutionObserver` applies.
                    let isEncoded = head.headerValues(named: "Content-Encoding")
                        .lazy
                        .flatMap { $0.split(separator: ",") }
                        .map { $0.trimming(where: \.isWhitespace).lowercased() }
                        .contains { !$0.isEmpty && $0 != "identity" }

                    let totalSize =
                        isEncoded
                        ? nil
                        : head.headerValues(named: "Content-Length")
                            .lazy
                            .flatMap { $0.split(separator: ",") }
                            .map { $0.trimming(where: \.isWhitespace) }
                            .compactMap { Int($0) }
                            .max()

                    let resolvedStream = try dispatch.resolvedStream(
                        for: head,
                        source: bytes,
                        readingMode: readingMode
                    )

                    return .download(
                        DownloadStep(
                            head: head,
                            bytes: AsyncBytes(
                                logger: logger,
                                totalSize: totalSize ?? .zero,
                                stream: resolvedStream
                            )
                        )
                    )
                }
            }
        }

        package typealias Element = ResponseStep

        /// Runs what stands in for a `304` the first time it is asked, and gives that one's outcome
        /// to every asker after it.
        ///
        /// What is run is cancelled when no asker is left that still waits for it: one reader that
        /// is cancelled leaves it to the others. That reader does not wait for it either: it
        /// returns as soon as it is cancelled, with a `CancellationError`, while the others go on.
        private final class Once: @unchecked Sendable {

            /// One asker. It leaves once it was cancelled or given the outcome, and the wait is
            /// settled once, by whichever of those comes first.
            private final class Asker: @unchecked Sendable {

                private let lock = Lock()
                private var continuation: CheckedContinuation<AsyncResponse, any Error>?
                private var settled: Result<AsyncResponse, any Error>?
                private var isSettled = false
                var hasLeft = false

                /// Starts the wait, or ends it at once if it was already settled.
                func install(_ continuation: CheckedContinuation<AsyncResponse, any Error>) {
                    let ready = lock.withLock { () -> Result<AsyncResponse, any Error>? in
                        if let settled {
                            return settled
                        }

                        self.continuation = continuation
                        return nil
                    }

                    if let ready {
                        continuation.resume(with: ready)
                    }
                }

                /// Settles the wait with `result`, unless it is settled already.
                func settle(_ result: Result<AsyncResponse, any Error>) {
                    let continuation = lock.withLock { () -> CheckedContinuation<AsyncResponse, any Error>? in
                        guard !isSettled else {
                            return nil
                        }

                        isSettled = true
                        settled = result

                        defer { self.continuation = nil }
                        return self.continuation
                    }

                    continuation?.resume(with: result)
                }
            }

            private let lock = Lock()
            private let make: NotModified
            private var task: Task<AsyncResponse, any Error>?
            private var waiting = 0

            init(_ make: @escaping NotModified) {
                self.make = make
            }

            func value(for head: Internals.ResponseHead) async throws -> AsyncResponse {
                let asker = Asker()

                let task = lock.withLock { () -> Task<AsyncResponse, any Error> in
                    waiting += 1

                    if let task = self.task {
                        return task
                    }

                    let task = Task { [make] in try await make(head) }
                    self.task = task
                    return task
                }

                // What was asked for is cancelled with the ones who asked: a reader that is cancelled
                // while the request made again waits for a connection does not wait for it, unless
                // another reader still does. Awaiting the task's value would not return when this
                // reader is cancelled, only when the task ends, so the wait is one that the
                // cancellation settles itself.
                return try await withTaskCancellationHandler {
                    defer { leave(asker) }

                    return try await withCheckedThrowingContinuation { continuation in
                        asker.install(continuation)

                        Task {
                            asker.settle(await task.result)
                        }
                    }
                } onCancel: {
                    asker.settle(.failure(CancellationError()))

                    if leave(asker) {
                        task.cancel()
                    }
                }
            }

            /// - Returns: Whether this was the last asker waiting.
            @discardableResult
            private func leave(_ asker: Asker) -> Bool {
                lock.withLock {
                    guard !asker.hasLeft else {
                        return false
                    }

                    asker.hasLeft = true
                    waiting -= 1
                    return waiting == 0
                }
            }
        }

        /// What stands in for a `304` that answers a conditional request: the response that was
        /// held back to be used when the origin confirmed it.
        ///
        /// Called with the `304`'s head, once, when the head arrives. The response it returns is the
        /// one the caller gets, whatever it is: the stored one, or the answer to the request made
        /// again when the stored one could not be given. What it throws is what the caller gets
        /// instead of a response.
        package typealias NotModified = @Sendable (Internals.ResponseHead) async throws -> AsyncResponse

        /// Called with the head, before the caller is given it. For what has to be settled by then
        /// and not after: the response of an unsafe method that removes the stored response of its
        /// URL, so a request made once this one returned does not find it.
        package typealias HeadReceived = @Sendable (Internals.ResponseHead) async -> Void

        // MARK: - Internal properties

        package let logger: Internals.TaskLogger?

        // MARK: - Private properties

        private let uploadingBytes: Int
        private let upload: Internals.AsyncStream<Int>
        private let decompressionDispatch: Internals.ManualDecompressionDispatch
        private let readingMode: Internals.DownloadStep.ReadingMode
        private let head: Internals.AsyncStream<Internals.ResponseHead>
        private let download: Internals.AsyncStream<Internals.Chunk>
        private let notModified: NotModified?
        private let headReceived: HeadReceived?

        // MARK: - Inits

        package init(
            logger: Internals.TaskLogger?,
            uploadingBytes: Int,
            upload: Internals.AsyncStream<Int>,
            decompressionDispatch: Internals.ManualDecompressionDispatch,
            readingMode: Internals.DownloadStep.ReadingMode,
            head: Internals.AsyncStream<Internals.ResponseHead>,
            download: Internals.AsyncStream<Internals.Chunk>,
            notModified: NotModified? = nil,
            headReceived: HeadReceived? = nil
        ) {
            self.notModified = notModified
            self.headReceived = headReceived
            self.logger = logger
            self.uploadingBytes = uploadingBytes
            self.upload = upload
            self.decompressionDispatch = decompressionDispatch
            self.readingMode = readingMode
            self.head = head
            self.download = download
        }

        // MARK: - Internal methods

        /// This response, with `notModified` standing in for it when the origin answers `304`.
        ///
        /// `notModified` runs once, however many times the response is iterated: what it made is
        /// given to every iterator that meets the `304` after the first, whose body has been taken,
        /// as with a response that was not replaced. Running it again would make the request again.
        package func replacingNotModified(with notModified: @escaping NotModified) -> AsyncResponse {
            let once = Once(notModified)
            let notModified: NotModified = { head in try await once.value(for: head) }

            return AsyncResponse(
                logger: logger,
                uploadingBytes: uploadingBytes,
                upload: upload,
                decompressionDispatch: decompressionDispatch,
                readingMode: readingMode,
                head: head,
                download: download,
                notModified: notModified,
                headReceived: headReceived
            )
        }

        /// This response, with `headReceived` run when its head arrives, before the head is given
        /// to the reader. It runs once for each reader.
        package func observingHead(_ headReceived: @escaping HeadReceived) -> AsyncResponse {
            AsyncResponse(
                logger: logger,
                uploadingBytes: uploadingBytes,
                upload: upload,
                decompressionDispatch: decompressionDispatch,
                readingMode: readingMode,
                head: head,
                download: download,
                notModified: notModified,
                headReceived: headReceived
            )
        }

        package func makeAsyncIterator() -> Iterator {
            Iterator(
                logger: logger,
                uploadingBytes: uploadingBytes,
                upload: upload.makeAsyncIterator(),
                decompressionDispatch: decompressionDispatch,
                readingMode: readingMode,
                download: (head, download),
                notModified: notModified,
                headReceived: headReceived
            )
        }
    }
}
