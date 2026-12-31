//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals
import SwiftAsyncStream

#if canImport(FoundationEssentials)
import struct FoundationEssentials.Data
#else
import struct Foundation.Data
#endif

/// One resumable upload, from its creation to the response of the application: the part of the
/// work that is the same for every protocol and every executor.
///
/// It is what the executors already are for a download that reconnects (`NIODownloadReconnection`,
/// `URLSessionClient.resumeDownload`), on the sending side, and written once for all of them:
/// every request goes through the executor the caller chose, so an upload behaves the same on
/// `.nio`, `.nioTransportServices` and `.urlSession`.
///
/// ## What it does
///
/// 1. Creates the upload, with the request the dialect builds from the one the caller wrote.
/// 2. Sends the body to the upload, from the offset the server holds.
/// 3. If the connection is lost, or the server answers "not now" (a `408`, `425`, `429` or a
///    `5xx`, to the `PATCH` as much as to the query for the offset): waits while suspended, waits
///    ``ResumableUploadSetup/delay``, asks the server how much of the upload it holds, and sends
///    the rest from there. The count of attempts that end with the server holding nothing new
///    starts over whenever it does. When the count runs out, the upload fails with the failure
///    of the last attempt: ``UploadResumptionError/Reason/serverUnavailable(status:)`` for a
///    server that kept answering "not now", ``UploadResumptionError/Reason/conflictingOffsets``
///    for one that kept answering the query but moving nothing.
/// 4. Hands the response to the `PATCH` that completes the upload to the caller, as the response
///    of the request they wrote, and nothing else: not what answered the creation, an offset
///    query, or a `PATCH` that had to be sent again. An answer that says the upload is complete
///    (IETF, `Upload-Complete: ?1`) is that response at once, whatever its status. A `PATCH`
///    answered "not now" by the tus server that holds the upload (`Tus-Resumable`) is kept, up to
///    `retainedBodyLimit` bytes, while the server is asked what it holds, and is that response if
///    the server says it holds the whole body. Any other answer of that kind is not what the
///    server said, and what the server says about the upload takes its place.
///
/// The one exception is a creation that is answered with something that is not a success: that
/// response is the response of the upload, since it is what the server has to say about the
/// request the caller wrote (a `401`, say), which is what they would have got without any of this.
/// A `PATCH` answered with any other `4xx` than the "not now" ones is the response of the upload
/// too; retrying it would be asking again for what the server has already refused.
///
/// ## What it reports
///
/// Upload progress is what crosses the network, over every attempt, so the bytes sent again after
/// a loss count again.
final class ResumableUploadExecution: @unchecked Sendable {

    // MARK: - Private types

    /// An exchange that has produced its head.
    private struct Exchange {
        let head: Internals.ResponseHead
        let bytes: Internals.AsyncBytes
        let seed: Internals.TaskSeed
        let relay: ResumableUploadExchangeRelay?

        /// Not the response of the upload: nobody wants what is left of it.
        func discard() {
            relay?.discard()
            seed()
        }
    }

    /// The answer of the server to a `PATCH` it said "not now" to, kept whole in memory while the
    /// server is asked what it holds, because that answer is what the caller is owed when the
    /// server says it holds all of it.
    ///
    /// Read to its end before anything else is sent, and not left unread: an exchange that nobody
    /// reads holds the slot it was given (`maximumConcurrentConnections`), and the offset query
    /// that follows would wait for it for ever.
    private struct RetainedAnswer {
        let head: Internals.ResponseHead
        let body: [Data]
        let seed: Internals.TaskSeed
        let relay: ResumableUploadExchangeRelay?

        /// Not the response of the upload after all: the server did not have all of it.
        func discard() {
            relay?.discard()
            seed()
        }
    }

    private struct Budget {
        var withoutProgress = 0
        var attempts = 0

        /// Where the server last said it was, which is where the next attempt starts from.
        var knownOffset: Int64 = 0

        /// The furthest the server has ever said it was. Progress is getting past this, not past
        /// `knownOffset`: a server that answers from replicas that hold different amounts of the
        /// upload says 10, then 5, then 10, and every one of those would otherwise be "more than
        /// the last".
        var highestOffset: Int64 = 0
    }

    // MARK: - Internal properties

    let response: Internals.AsyncResponse

    /// What cancels the upload, and what goes away with the response that was given out, which
    /// cancels it too.
    ///
    /// Made for whoever holds the response, and not kept here: the execution holding its own seed
    /// would be a cycle, and a response that was dropped would never be noticed.
    func makeSeed() -> Internals.TaskSeed {
        Internals.TaskSeed(
            cancel: { [self] in cancel() },
            release: { [self] in cancel() }
        )
    }

    // MARK: - Private static properties

    /// The most of the body of a failed `PATCH` that is kept to be handed over later. A body that
    /// is longer is not the sort of thing an application answers an upload with, and the upload
    /// then ends as it would have had the answer been lost.
    private static let retainedBodyLimit = 1_048_576

    // MARK: - Private properties

    private let client: any RequestExecutingClient
    private let setup: ResumableUploadSetup
    private let request: RequestConfiguration
    private let source: ResumableUploadSource
    private let decompression: Internals.Decompression
    private let logger: Internals.TaskLogger?
    private let control: Internals.TransferControl?

    private let upload: Internals.AsyncStream<Int>
    private let head: Internals.AsyncStream<Internals.ResponseHead>
    private let download: Internals.DownloadBuffer
    private let window: Internals.FlowControlWindow

    private let lock = Lock()

    // MARK: - Unsafe properties

    private var _task: Task<Void, Never>?
    private var _current: Internals.TaskSeed?
    private var _isCancelled = false
    private var _isOver = false
    private var _resource: UploadResource?
    private var _isComplete = false

    // MARK: - Inits

    init(
        client: any RequestExecutingClient,
        setup: ResumableUploadSetup,
        request: RequestConfiguration,
        source: ResumableUploadSource,
        decompression: Internals.Decompression,
        logger: Internals.TaskLogger?,
        control: Internals.TransferControl?,
        redirectHiddenHeaders: Internals.RedirectHiddenHeaders = .init()
    ) async {
        self.client = client
        self.setup = setup
        var request = request
        request.forwardsCredentialsToOtherOrigins = setup.forwardsCredentialsToOtherOrigins
        request.headersHiddenAtOtherOrigins =
            redirectHiddenHeaders.otherOrigins.union(redirectHiddenHeaders.anyRedirect)

        self.request = request
        self.source = source
        self.decompression = decompression
        self.logger = logger
        self.control = control

        // Left `.unbounded` on purpose: the response replays its upload steps to every iterator, which is
        // part of what `AsyncResponse` has always done (see `InternalsAsyncResponseTests`). Retaining one
        // small entry per uploaded part does not justify changing that contract.
        let upload = Internals.AsyncStream<Int>()
        let head = Internals.AsyncStream<Internals.ResponseHead>()
        let window = Internals.FlowControlWindow()
        let download = await Internals.DownloadBuffer(
            readingMode: request.readingMode,
            flowControl: window,
            observer: nil
        )

        self.upload = upload
        self.head = head
        self.window = window
        self.download = download

        self.response = Internals.AsyncResponse(
            logger: logger,
            uploadingBytes: Int(clamping: source.length),
            upload: upload,
            // What the exchange that is the response hands over is already decoded.
            decompressionDispatch: .skip,
            readingMode: request.readingMode,
            head: head,
            download: download.stream
        )
    }

    // MARK: - Internal methods

    func start() {
        // Once the upload is over this task is the last thing holding the execution, which is
        // what lets a response that was dropped be cancelled: the seed only reaches it through
        // `cancel()`, never the other way around.
        let task = Task { [self] in
            await run()
        }

        let isCancelled = lock.withLock { () -> Bool in
            _task = task
            return _isCancelled
        }

        if isCancelled {
            task.cancel()
        }
    }

    /// Ends the upload: the exchange in flight is cancelled and the suspension, if any, lifted so
    /// that nothing keeps waiting. If there is an upload on the server that isn't complete, and
    /// the setup says so, the server is told it is abandoned, in the background.
    func cancel() {
        let (task, current, abandoned) = lock.withLock {
            () -> (Task<Void, Never>?, Internals.TaskSeed?, UploadResource?) in
            // Once is all it takes: the server is told once, however many of the handles that end
            // the upload (the seed, the response that was dropped) get to it.
            guard !_isOver, !_isCancelled else {
                return (nil, nil, nil)
            }

            _isCancelled = true

            let isAbandoned = setup.cancellation == .terminate && !_isComplete
            return (_task, _current, isAbandoned ? _resource : nil)
        }

        control?.release()

        // What keeps the execution parked in front of a reader that never makes room for the body
        // of a response: it is not cancellable on its own, so it is opened, and what follows is the
        // exchange, which is cancelled below, failing.
        window.release()

        task?.cancel()
        current?()

        if let abandoned {
            terminate(abandoned)
        }
    }

    // MARK: - Private methods

    private func run() async {
        do {
            try await perform()
            finishQuietly()
        } catch {
            let abandoned = abandonedResource(after: error)
            fail(error)

            // After the failure is handed over: nothing waits for it.
            if let abandoned {
                terminate(abandoned)
            }
        }
    }

    /// The upload that is left on the server when `error` ends this one, if the server is to be told
    /// (draft section 11: after the retries are given up "cancel the upload if it can still reach
    /// the upload resource"). Not for a cancellation, which tells it on its own, nor for an upload
    /// the server says it no longer has, nor for a failure of the connection: the server was not
    /// reachable, and the request would only wait to time out.
    private func abandonedResource(after error: Error) -> UploadResource? {
        guard let error = error as? UploadResumptionError else {
            return nil
        }

        switch error.reason {
        case .uploadLost, .notSupported, .contentEncodingNotSupported, .completedWithoutResponse:
            return nil
        case .offsetRejected, .offsetBeyondLength, .lengthMismatch, .conflictingOffsets, .serverUnavailable:
            break
        }

        return lock.withLock {
            guard !_isCancelled, !_isComplete, setup.cancellation == .terminate else {
                return nil
            }

            return _resource
        }
    }

    private func perform() async throws {
        control?.observer?.expectUpload(Int(clamping: source.length))

        // 1. The upload is created.
        let creation = setup.dialect.creation(for: request, length: source.length)
        let created = try await exchange(creation)
        let createdHead = ResponseHead(created.head)

        guard (200..<300).contains(createdHead.status.code) else {
            try await forward(created)
            return
        }

        let resource: UploadResource

        do {
            resource = try setup.dialect.resource(from: createdHead, createdFor: request)
            created.discard()
        } catch {
            created.discard()
            throw UploadResumptionError(.notSupported)
        }

        lock.withLock { _resource = resource }

        // 2. Its body is sent, and sent again from wherever the server says it is.
        var budget = Budget()

        // What the server answered the last `PATCH` with when it said "not now": handed over if the
        // server turns out to hold the whole body, thrown away if it does not.
        var answered: RetainedAnswer?
        defer { answered?.discard() }

        while true {
            try checkNotCancelled()
            await control?.waitUntilResumed()
            try checkNotCancelled()

            // The first attempt isn't counted: it is the others, the ones that follow a loss or a
            // disagreement, that are allowed to go without moving anything only so many times.
            guard budget.withoutProgress <= setup.maximumAttemptsWithoutProgress else {
                throw UploadResumptionError(.conflictingOffsets)
            }

            var append = setup.dialect.append(to: resource, from: budget.knownOffset, like: request)
            append.body = source.remaining(from: budget.knownOffset)

            let failure: Error

            do {
                let sent = try await exchange(append)

                switch setup.dialect.outcome(
                    of: ResponseHead(sent.head),
                    offset: budget.knownOffset,
                    length: source.length
                ) {
                case .finished, .other:
                    try await forward(sent)
                    return

                case .partial(let held):
                    // An answer that holds no more than was already known moved nothing, and
                    // must spend the budget like any other attempt that did not.
                    sent.discard()

                    // What this attempt sent from: bytes the server took past it are progress of
                    // this attempt even when the server held more before it lost some.
                    let sentFrom = budget.knownOffset

                    if try advance(&budget, to: held, countsAsAttempt: true, acceptedFrom: sentFrom) {
                        try await pauseUnlessGivingUp(budget)
                    }

                    continue

                case .conflict(let held):
                    sent.discard()
                    budget.attempts += 1

                    let adopted: Int64

                    if let held {
                        adopted = held
                    } else {
                        adopted = try await queryOffset(resource).report.offset
                    }

                    if try advance(&budget, to: adopted, countsAsAttempt: true) {
                        try await pauseUnlessGivingUp(budget)
                    }

                    continue

                case .transient:
                    // Not what the caller is owed yet: what the server holds is asked for, as
                    // after a lost connection, since a `PATCH` it failed may have kept some of the
                    // body or none. If it kept all of it, though, this was the answer to the
                    // request that completed the upload, and it is the caller's: so it is kept.
                    //
                    // Only an answer of the server that holds the upload, and not a success that did
                    // not say what it holds or a page of a gateway: those are not what the server
                    // said, and what the offset query says takes their place.
                    let answer = ResponseHead(sent.head)

                    if !(200..<300).contains(answer.status.code), setup.dialect.isFromUploadServer(answer) {
                        answered = try await retain(sent)
                    } else {
                        sent.discard()
                    }

                    throw ResumableUploadTransientResponse(status: UInt(answer.status.code), headers: answer.headers)

                case .gone:
                    sent.discard()
                    throw UploadResumptionError(.uploadLost(status: UInt(sent.head.status.code)))
                }
            } catch {
                guard Self.isTransient(error) else {
                    throw error
                }

                failure = error
            }

            // 3. The attempt failed, in a way that another one may not.
            if let completed = try await recover(resource, after: failure, budget: &budget) {
                if let answer = answered {
                    answered = nil
                    try await forward(answer)
                } else {
                    try await forwardCompletion(completed)
                }

                return
            }

            answered?.discard()
            answered = nil
        }
    }

    /// Asks the server where the upload stands, until it says, and moves the budget there.
    ///
    /// - Returns: The response to the offset query, if it says the upload is complete: the
    ///   `PATCH` that completed it got its answer lost.
    private func recover(
        _ resource: UploadResource,
        after failure: Error,
        budget: inout Budget
    ) async throws -> ResponseHead? {
        var failure = failure

        while true {
            guard budget.withoutProgress < setup.maximumAttemptsWithoutProgress else {
                throw Self.surfaced(failure)
            }

            budget.attempts += 1
            control?.observer?.didChange(.reconnecting(attempt: budget.attempts))

            try await pause(retryAfter: (failure as? ResumableUploadTransientResponse)?.retryAfter)
            await control?.waitUntilResumed()
            try checkNotCancelled()

            do {
                let (report, head) = try await queryOffset(resource)
                try advance(&budget, to: report.offset, countsAsAttempt: true)

                if setup.dialect.isComplete(report, bodyLength: source.length) {
                    return head
                }

                return nil
            } catch {
                guard Self.isTransient(error) else {
                    throw error
                }

                budget.withoutProgress += 1
                failure = error
            }
        }
    }

    private func queryOffset(
        _ resource: UploadResource
    ) async throws -> (report: UploadOffsetReport, head: ResponseHead) {
        let query = setup.dialect.offsetQuery(for: resource, like: request)
        let exchange = try await exchange(query)
        let head = ResponseHead(exchange.head)

        exchange.discard()

        if setup.dialect.isUploadGone(status: head.status.code) {
            throw UploadResumptionError(.uploadLost(status: head.status.code))
        }

        if setup.dialect.isTransient(status: head.status.code) {
            throw ResumableUploadTransientResponse(status: head.status.code, headers: head.headers)
        }

        let report: UploadOffsetReport

        do {
            report = try setup.dialect.report(from: head)
        } catch {
            throw UploadResumptionError(.offsetRejected(status: head.status.code))
        }

        // The server's word about how long the upload is can't be trusted over what is known: an
        // answer of "10 of 10" for a body of 1,000 bytes would end the upload as a success.
        if let declared = report.length, declared != source.length {
            throw UploadResumptionError(.lengthMismatch(declared: declared, length: source.length))
        }

        return (report, head)
    }

    /// The longest that a `Retry-After` is obeyed. A server that asks for more is asked again
    /// after this, and the budget decides how often.
    private static let maximumRetryAfter: UInt64 = 60_000_000_000

    /// Waits ``ResumableUploadSetup/delay``, which is what keeps a server that does not make up its
    /// mind from being asked again as fast as it answers. A server that said how long it wants to
    /// be left alone is given that, up to `maximumRetryAfter`; a ``ResumableUploadSetup/delay`` that
    /// is longer than that is the caller's choice and stays.
    private func pause(retryAfter: UInt64? = nil) async throws {
        let ceiling = max(setup.delay, Self.maximumRetryAfter)
        let wait = min(max(setup.delay, retryAfter ?? .zero), ceiling)

        if wait > .zero {
            try await setup.sleep(wait)
        }

        try checkNotCancelled()
    }

    /// ``pause()``, unless the budget is spent and the next thing that happens is the failure: it
    /// would only arrive late.
    private func pauseUnlessGivingUp(_ budget: Budget) async throws {
        guard budget.withoutProgress <= setup.maximumAttemptsWithoutProgress else {
            return
        }

        try await pause()
    }

    /// Moves what is known of the server to `offset`.
    ///
    /// - Parameter start: Where the attempt this answers began, when the answer says how much the
    ///   server kept of it: an offset past it, though not past the furthest the server ever held,
    ///   is neither progress nor a stall.
    /// - Returns: Whether to wait before asking again: this attempt got nowhere past the furthest
    ///   the server was ever said to be. That spends the budget when it moved nothing at all; when
    ///   it took bytes, but not past that furthest, it waits without spending it.
    @discardableResult
    private func advance(
        _ budget: inout Budget,
        to offset: Int64,
        countsAsAttempt: Bool = false,
        acceptedFrom start: Int64? = nil
    ) throws -> Bool {
        guard offset <= source.length else {
            throw UploadResumptionError(.offsetBeyondLength(offset: offset, length: source.length))
        }

        var isStalled = false

        if offset > budget.highestOffset {
            budget.withoutProgress = .zero
            budget.highestOffset = offset
        } else if let start, offset > start {
            // The server took bytes of this attempt: it moved, only not past where it once was, so
            // the budget is not charged. It still waits: how many of these there can be depends on
            // the size of the upload, and not on the budget, so without a wait a server that keeps
            // one byte of each attempt would be asked again, with the rest of the body, as fast as
            // it answers.
            isStalled = true
        } else if countsAsAttempt {
            budget.withoutProgress += 1
            isStalled = true
        }

        budget.knownOffset = offset
        return isStalled
    }

    // MARK: - Private methods, exchanges

    private func exchange(_ configuration: RequestConfiguration) async throws -> Exchange {
        try checkNotCancelled()

        let relay = control.map { ResumableUploadExchangeRelay(parent: $0) }

        let task: SessionTask

        do {
            task = try await client.execute(
                configuration: configuration,
                decompression: decompression,
                cache: nil,
                logger: logger,
                transferControl: relay?.control
            )
        } catch {
            relay?.discard()
            throw error
        }

        let isCancelled = lock.withLock { () -> Bool in
            _current = task.seed
            return _isCancelled
        }

        if isCancelled {
            task.seed()
        }

        var iterator = task.response.makeAsyncIterator()

        do {
            while let step = try await iterator.next() {
                switch step {
                case .upload(let step):
                    upload.append(.success(step.chunkSize))

                case .download(let step):
                    return Exchange(head: step.head, bytes: step.bytes, seed: task.seed, relay: relay)
                }
            }

            throw RequestFailureError()
        } catch {
            relay?.discard()
            task.seed()
            throw error
        }
    }

    /// The exchange is the response of the upload: what it says, and its body, are handed over.
    private func forward(_ exchange: Exchange) async throws {
        begin(head: exchange.head, relay: exchange.relay)

        do {
            for try await data in exchange.bytes {
                try await deliver(data)
            }
        } catch {
            exchange.seed()
            throw error
        }

        try end()
    }

    /// The answer to a `PATCH` that was kept is the response of the upload: the server holds the
    /// whole body, and what it answered the request that completed it is all there is to hand over.
    private func forward(_ answer: RetainedAnswer) async throws {
        begin(head: answer.head, relay: answer.relay)

        for data in answer.body {
            try await deliver(data)
        }

        try end()
    }

    /// Reads the answer of the server to a `PATCH` it said "not now" to, to its end, and keeps it.
    ///
    /// - Returns: `nil` when the answer cannot be kept: it is longer than `retainedBodyLimit`, or
    ///   it broke before its end. The server is then asked what it holds, and the upload ends as it
    ///   would have if the answer had been lost.
    private func retain(_ sent: Exchange) async throws -> RetainedAnswer? {
        var body: [Data] = []
        var size = 0

        do {
            for try await data in sent.bytes {
                size += data.count

                guard size <= Self.retainedBodyLimit else {
                    sent.discard()
                    return nil
                }

                body.append(data)
            }
        } catch {
            sent.discard()

            // A cancellation is the end of the upload; anything else is a body that broke, which
            // is a reason not to keep it and not one to stop.
            try checkNotCancelled()
            return nil
        }

        return RetainedAnswer(head: sent.head, body: body, seed: sent.seed, relay: sent.relay)
    }

    private func begin(head responseHead: Internals.ResponseHead, relay: ResumableUploadExchangeRelay?) {
        // Past this point the upload is whole on the server, if it was ever created.
        lock.withLock { _isComplete = true }
        relay?.decide(final: responseHead)

        upload.close()
        head.append(.success(responseHead))
        head.close()
    }

    private func deliver(_ data: Data) async throws {
        await window.waitUntilWritable()

        // Opened by a cancellation as much as by a reader that made room: only the first
        // goes on.
        try checkNotCancelled()

        // A value that is already in memory: `Internals.DataBuffer` would put each chunk
        // behind a lock and a handle, for nothing that is read from it.
        download.append(Internals.Chunk(data))
    }

    private func end() throws {
        // An exchange that was cancelled may simply end: that is not a body that is whole.
        try checkNotCancelled()

        download.close()
    }

    /// The upload is complete on the server but its response was lost, and the protocol says the
    /// answer to the query for the offset is as good: that is what is handed over, with no body.
    private func forwardCompletion(_ queried: ResponseHead) async throws {
        lock.withLock { _isComplete = true }

        guard let completion = setup.dialect.completionResponse(from: queried) else {
            throw UploadResumptionError(.completedWithoutResponse)
        }

        upload.close()
        head.append(.success(completion.internalHead))
        head.close()
        download.close()

        control?.observer?.didReceiveHead(completion.internalHead)
        control?.observer?.didChange(.finished)
    }

    // MARK: - Private methods, cancellation

    /// How long the server is given to answer that an upload was abandoned.
    private static let terminationTimeout: Int64 = 5_000_000_000

    /// Tells the server the upload is abandoned, if the protocol has a way to, and doesn't wait for
    /// the answer: whoever cancelled has moved on, and a server that doesn't answer is not a reason
    /// to keep anything alive. Not sent through this execution's control, which is released.
    private func terminate(_ resource: UploadResource) {
        guard let termination = setup.dialect.cancellation(of: resource, like: request) else {
            return
        }

        let client = client
        let decompression = decompression
        let logger = logger

        Task.detached(priority: .utility) {
            // One budget for the whole of it, from the moment this was asked: what waits here (for
            // a free slot of `maximumConcurrentConnections`, say, which a session full of long
            // requests never gives) must not hold the client and the request's configuration for
            // longer than the answer is worth waiting for.
            let deadline = Internals.ResourceDeadline(nanoseconds: Self.terminationTimeout)

            guard
                let task = try? await deadline.race({
                    try await client.execute(
                        configuration: termination,
                        decompression: decompression,
                        cache: nil,
                        logger: logger,
                        transferControl: nil
                    )
                })
            else {
                return
            }

            // Until the head: that it was heard is all there is to know, and the seed is what lets
            // go of the exchange whether it answered or not.
            _ = try? await deadline.race(seed: task.seed) {
                var iterator = task.response.makeAsyncIterator()

                while let step = try await iterator.next() {
                    if case .download = step {
                        break
                    }
                }
            }

            task.seed()
        }
    }

    // MARK: - Private methods, ending

    private func finishQuietly() {
        lock.withLock { _isOver = true }
        control?.release()
    }

    private func fail(_ error: Error) {
        lock.withLock { _isOver = true }

        upload.append(.failure(error))
        head.append(.failure(error))
        download.failed(error)

        control?.observer?.didChange(.failed(error))
        control?.release()
    }

    private func checkNotCancelled() throws {
        if lock.withLock({ _isCancelled }) || Task.isCancelled {
            throw CancellationError()
        }
    }

    /// The error to hand over for the failure that ended the last attempt: a "not now" from the
    /// server is a public error of its own, and a failure of the connection is thrown as it is.
    private static func surfaced(_ failure: Error) -> Error {
        guard let response = failure as? ResumableUploadTransientResponse else {
            return failure
        }

        // A success that never said what the server holds is the server refusing to say.
        if (200..<300).contains(response.status) {
            return UploadResumptionError(.offsetRejected(status: response.status))
        }

        return UploadResumptionError(.serverUnavailable(status: response.status))
    }

    /// Whether `error` means "try again" rather than "no".
    private static func isTransient(_ error: Error) -> Bool {
        if error is ResumableUploadTransientResponse {
            return true
        }

        #if canImport(NIOCore)
        if Internals.NIODownloadReconnection.isTransientTransportFailure(error) {
            return true
        }
        #endif

        #if canImport(Darwin)
        if Internals.URLSessionClient.isTransientTransportFailure(error) {
            return true
        }
        #endif

        return false
    }
}

extension ResponseHead {

    /// The transport layer's form of this head, for handing it over as a response.
    fileprivate var internalHead: Internals.ResponseHead {
        Internals.ResponseHead(
            url: url?.absoluteString ?? "",
            status: .init(code: status.code, reason: status.reason),
            version: .init(minor: version.minor, major: version.major),
            headers: headers.map { .init(name: $0.name, value: $0.value) },
            isKeepAlive: isKeepAlive
        )
    }
}
