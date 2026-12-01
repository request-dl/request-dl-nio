//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

#if canImport(NIOCore)
import AsyncHTTPClient
import NIOCore
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
import struct Foundation.URL
#endif

/// A structure representing the body of an HTTP request.
/// This type encapsulates the data and settings for the request body,
/// such as its size and chunking strategy.
public struct RequestBody: Sendable {

    /// Which known list of buffers backs this body, versus which one is compressed on the fly as
    /// the transport pulls from it. Kept as an enum on `RequestBody` itself, not a wrapper type,
    /// so every existing `RequestBody`-typed call site (`RequestConfiguration.body`, `Payload`/
    /// `Form` construction) keeps working unchanged regardless of which backing a given instance
    /// actually has.
    private enum Backing: Sendable {
        case fixed(Internals.BodySequence)
        case compressing(Internals.CompressingByteSequence<Internals.BodySequence>)
    }

    // MARK: - Public properties

    /// The size of each chunk used for streaming the body data. `.zero` for a compressing body,
    /// since chunking is the compressor's own business there, not a fixed size decided upfront.
    public var chunkSize: Int {
        switch backing {
        case .fixed(let body):
            return body.chunkSize
        case .compressing:
            return .zero
        }
    }

    /// The total size of the body data in bytes.
    ///
    /// - Important: For a compressing body, this reports the *original*, pre-compression size:
    /// a best-effort upper-bound progress estimate, not the actual wire size, which isn't known
    /// until the whole body has streamed through. A progress reader dividing by this value sees
    /// its percentage approach completion a little before the upload actually finishes, rather
    /// than dividing by an unknown value or a stale zero.
    public var totalSize: Int {
        switch backing {
        case .fixed(let body):
            return body.totalSize
        case .compressing(let sequence):
            return sequence.source.totalSize
        }
    }

    /// The file this body already lives in, when nothing but reading it directly would be
    /// needed to reproduce it exactly (see `Internals.BodySequence.wholeFileURL`). Not public:
    /// this exists for `Internals.URLSessionClient+RequestExecutingClient.swift` to skip a
    /// redundant copy for a `Payload(url:)`-only body, not as API surface for callers of
    /// `RequestBody` itself.
    ///
    /// Always `nil` for a compressing body: uploading straight from the original file would skip
    /// compression entirely, which defeats the point of configuring it.
    var wholeFileURL: URL? {
        switch backing {
        case .fixed(let body):
            return body.wholeFileURL
        case .compressing:
            return nil
        }
    }

    /// The size to declare on the wire. `nil` switches both executors to unknown-length,
    /// chunked-transfer upload. Distinct from the public ``totalSize``, which for a compressing
    /// body reports the *original* size as a progress estimate, never the (not-yet-known) wire
    /// size a `Content-Length`/declared-length upload would need to be exactly right.
    var knownWireSize: Int? {
        switch backing {
        case .fixed(let body):
            return body.totalSize
        case .compressing:
            return nil
        }
    }

    // MARK: - Private properties

    private let backing: Backing

    // MARK: - Inits

    init(
        chunkSize: Int? = nil,
        buffers: [Internals.AnyBuffer]
    ) {
        backing = .fixed(
            Internals.BodySequence(
                chunkSize: chunkSize,
                buffers: buffers
            )
        )
    }

    /// A body of `buffers`, refused when they add up to more than an `Int` can count.
    ///
    /// For a body that is put together from parts that were each checked alone (a `Form`, a cURL
    /// command's `-F` fields): on a 32-bit platform two files of 1.5 GiB are each fine and make a
    /// body that cannot be counted.
    ///
    /// - Throws: ``RequestBodyTooLargeError``.
    static func checked(chunkSize: Int? = nil, buffers: [Internals.AnyBuffer]) throws -> RequestBody {
        guard Internals.BodySequence.totalSize(of: buffers.lazy.map(\.readableBytes)) != nil else {
            throw RequestBodyTooLargeError()
        }

        return RequestBody(chunkSize: chunkSize, buffers: buffers)
    }

    private init(backing: Backing) {
        self.backing = backing
    }

    // MARK: - Internal methods

    /// Wraps this body so each chunk is compressed as it's pulled by the transport. See
    /// `Internals.CompressingByteSequence`'s own doc comment for why that's worth doing over
    /// draining the whole body into memory before compression starts.
    func compressed(with algorithm: any Internals.CompressionAlgorithm) -> RequestBody {
        switch backing {
        case .fixed(let body):
            return RequestBody(backing: .compressing(.init(source: body, algorithm: algorithm)))
        case .compressing:
            // `RequestConfiguration.applyCompression()` only ever calls this once, on a freshly
            // assembled body; this case is reached only if some future caller compresses twice.
            return self
        }
    }

    /// The same body without its first `count` bytes: what is left to send once that many have
    /// been delivered. `nil` for a compressing body, whose bytes don't exist until it is pulled,
    /// so there is nothing to skip over (see ``materialized(memoryLimit:)``).
    func dropping(first count: Int) -> RequestBody? {
        guard case .fixed(let body) = backing else {
            return nil
        }

        return RequestBody(backing: .fixed(body.dropping(first: count)))
    }

    /// This body as bytes that exist, so that any part of it can be read again: itself, when it
    /// already is, and otherwise a compressing body drained, once, into a buffer.
    ///
    /// Whatever the compressor produces is what every later read sees, so a body that is read
    /// again from an offset is the very bytes the first read started with, which a second pass of
    /// the compressor would not promise.
    ///
    /// - Parameter memoryLimit: How many bytes are kept in memory. A body that outgrows it is
    /// moved to a temporary file, which goes away with the last copy of the result.
    /// - Throws: Whatever the compressor throws, and ``ResumableUploadBodyError`` if what was
    /// produced could not all be stored.
    func materialized(memoryLimit: Int) async throws -> RequestBody {
        guard case .compressing(let sequence) = backing else {
            return self
        }

        var memory = await Internals.DataBuffer()
        var file: Internals.FileBuffer?
        var total = Int.zero

        for try await var chunk in sequence {
            let data = chunk.asData(byteTransferStrategy: .noCopy)

            if file == nil, total + data.count > memoryLimit {
                var spilled = await Internals.FileBuffer()
                await spilled.writeBuffer(&memory)
                file = spilled
            }

            if file != nil {
                await file?.writeData(data)
            } else {
                await memory.writeData(data)
            }

            total += data.count
        }

        // Writing never reports a failure, so the only way to know is to look at what is stored.
        let stored: Int
        let buffer: Internals.AnyBuffer

        if let file {
            stored = await file.estimatedBytes
            buffer = file
        } else {
            stored = await memory.estimatedBytes
            buffer = memory
        }

        guard stored == total else {
            throw ResumableUploadBodyError.couldNotStoreBody(expected: total, stored: stored)
        }

        return RequestBody(buffers: [buffer])
    }

    /// Whether this body is backed by a file: the one a ``materialized(memoryLimit:)`` body is
    /// moved to once it outgrows memory.
    var isBackedByFile: Bool {
        guard case .fixed(let body) = backing else {
            return false
        }

        return body.isBackedByFile
    }

    #if canImport(NIOCore)
    /// - Parameter eventLoop: Hosts the task that streams the body, when there is one. See
    /// ``connect(writer:body:eventLoop:gate:exchange:)``.
    /// - Parameter gate: Pauses the upload between chunks while shut: an
    /// `Internals.TransferControl`'s `gate`. `nil` never pauses.
    /// - Parameter exchange: Ends the task that streams the body once the exchange it streams it
    /// on is over, whether or not its last write completed. `nil` waits on each write alone.
    func build(
        eventLoop: EventLoop,
        gate: Internals.FlowControlWindow? = nil,
        exchange: Internals.UploadExchange? = nil
    ) -> HTTPClient.Body {
        .stream(length: knownWireSize) {
            Self.connect(
                writer: $0,
                body: self,
                eventLoop: eventLoop,
                gate: gate,
                exchange: exchange
            )
        }
    }
    #endif

    // MARK: - Private static methods

    #if canImport(NIOCore)
    /// Drives the body into `writer`.
    ///
    /// ## Why the loop is passed in
    ///
    /// `HTTPClient.Body.stream` wants an `EventLoopFuture` back synchronously, and driving the
    /// body needs a `Task`, which needs an `EventLoop` to be bridged into a future. Neither of
    /// the two things in scope can supply one: `StreamWriter` exposes only `write(_:)`, and
    /// `RequestBody` is built before any connection exists.
    ///
    /// Two earlier shapes did not work.
    ///
    /// Pulling the first chunk to reach a loop through the future its write returns made the
    /// whole function `async`, which the synchronous closure above cannot call.
    ///
    /// Opening with a zero length write to reach a loop the same way compiled, and was a no op
    /// on the wire, but it was **not** invisible: `HTTPClientResponseDelegate` reports every
    /// part that goes out, so every upload grew a leading progress event of zero bytes. A
    /// 1023 byte body produced two `UploadStep`s instead of one.
    ///
    /// Both call sites already hold a group, so the loop is simply handed over.
    ///
    /// ## Why each write is awaited through `exchange`
    ///
    /// The future a write returns is pending while the connection is not writable, and
    /// AsyncHTTPClient 1.42.5 drops it without completing it when the exchange fails, is
    /// cancelled or is redirected meanwhile. Awaited alone, it kept this task, and the body it
    /// holds, alive for the life of the process. `exchange` ends the wait when the hop the body
    /// started on is over. The hop is read here, when AsyncHTTPClient asks for the body, so a body
    /// sent again after a `307` or `308` is not stopped by the hop before it.
    ///
    /// - Note: An empty body produces no iterations, so it needs no special case.
    private static func connect(
        writer: HTTPClient.Body.StreamWriter,
        body: RequestBody,
        eventLoop: EventLoop,
        gate: Internals.FlowControlWindow?,
        exchange: Internals.UploadExchange?
    ) -> EventLoopFuture<Void> {
        let hop = exchange?.currentHop()

        return eventLoop.makeFutureWithTask {
            var iterator = Internals.StreamWriterSequence(
                writer: writer,
                body: body.bytesSequence,
                gate: gate
            ).makeAsyncIterator()

            while let next = try await iterator.next() {
                if let exchange, let hop {
                    try await exchange.wait(for: next, hop: hop)
                } else {
                    try await next.get()
                }
            }
        }
    }
    #endif
}

extension RequestBody: AsyncSequence {

    ///
    /// An iterator for traversing the `RequestBody`'s underlying buffer sequence.
    /// This allows the body to be treated as a sequence of `Data` chunks.
    ///
    public struct AsyncIterator: AsyncIteratorProtocol {

        fileprivate enum Backing {
            case fixed(Internals.BodySequence.AsyncIterator)
            case compressing(Internals.CompressingByteSequence<Internals.BodySequence>.AsyncIterator)
        }

        fileprivate var backing: Backing

        ///
        /// Advances to the next element in the sequence of buffer chunks.
        ///
        /// - Returns: The next `Data` chunk in the sequence, or `nil` if there are no more elements.
        /// - Throws: Whatever a configured ``Compressor``'s ``CompressorStream`` throws, for a
        /// compressing body, and for either kind of body the error for a part that cannot be read
        /// while it is being sent (a file behind the body that was removed or cut short).
        ///
        /// - Note: `.noCopy`, not the default `.automatic`: `asData(byteTransferStrategy:)`'s
        /// `.automatic` heuristic (`NIOCore.ByteBuffer.getData`'s own) copies any chunk at or
        /// under 256 KiB, which is every chunk `Internals.BodySequence`/`CompressingByteSequence`
        /// ever produce in practice (`BodySequence`'s own chunk size tops out at 1 MiB only for
        /// bodies large enough that `.automatic` would already skip the copy anyway). Each chunk
        /// here is already its own right-sized buffer, not a slice of a larger one `.noCopy`
        /// would keep needlessly resident, so there is no downside to sharing it as is: the
        /// underlying `ByteBuffer`'s own copy-on-write still protects correctness the moment
        /// `BodySequence`'s reused buffer is next written into while this call's `Data` is still
        /// alive, exactly as it already does for two `Internals.Bytes` values sharing storage
        /// anywhere else in this package.
        public mutating func next() async throws -> Data? {
            var bytesIterator = BytesIterator(backing: backing)
            var element = try await bytesIterator.next()
            backing = bytesIterator.backing
            return element?.asData(byteTransferStrategy: .noCopy)
        }
    }

    /// Yields the same chunks as ``AsyncIterator`` but as `Internals.Bytes`, not yet downgraded
    /// to `Data`. Not public: exists only so `connect(writer:body:eventLoop:)` can feed
    /// `Internals.StreamWriterSequence` a chunk that may still be `NIOCore.ByteBuffer`-backed
    /// (a file read, say) without first forcing it through ``AsyncIterator``'s own `Data`
    /// conversion only to convert it right back for `HTTPClient.Body.StreamWriter`.
    struct BytesIterator: AsyncIteratorProtocol {

        fileprivate var backing: AsyncIterator.Backing

        mutating func next() async throws -> Internals.Bytes? {
            switch backing {
            case .fixed(var iterator):
                let element = try await iterator.next()
                backing = .fixed(iterator)
                return element

            case .compressing(var iterator):
                let element = try await iterator.next()
                backing = .compressing(iterator)
                return element
            }
        }
    }

    /// See ``BytesIterator``'s own doc comment.
    struct BytesSequence: AsyncSequence, Sendable {
        typealias Element = Internals.Bytes

        fileprivate let body: RequestBody

        func makeAsyncIterator() -> BytesIterator {
            BytesIterator(backing: body.makeAsyncIterator().backing)
        }
    }

    /// See ``BytesIterator``'s own doc comment.
    var bytesSequence: BytesSequence {
        BytesSequence(body: self)
    }

    ///
    /// Creates an iterator over the buffer chunks in this request body.
    ///
    /// - Returns: An instance of `RequestBody.Iterator`.
    ///
    public func makeAsyncIterator() -> AsyncIterator {
        switch backing {
        case .fixed(let body):
            return AsyncIterator(backing: .fixed(body.makeAsyncIterator()))
        case .compressing(let sequence):
            return AsyncIterator(backing: .compressing(sequence.makeAsyncIterator()))
        }
    }
}
