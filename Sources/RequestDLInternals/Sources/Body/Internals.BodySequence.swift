//
// See LICENSE for this package's licensing information.
//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.URL
#endif

#if canImport(NIOCore)
import NIOCore
#endif

extension Internals {

    /// A part of a request body could not be read when the body was being sent.
    package struct RequestBodyPartUnreadableError: Swift.Error, Sendable, CustomStringConvertible {

        /// How many bytes the part had said it could still give.
        package let expectedBytes: Int

        package var description: String {
            """
            A part of the request body could not be read while it was being sent: it reported \
            \(expectedBytes) readable bytes and gave none. A file that backs the body was likely \
            removed or changed after the body was assembled.
            """
        }

        package init(expectedBytes: Int) {
            self.expectedBytes = expectedBytes
        }
    }

    /// Cuts a list of buffers into fixed size chunks for the request body writer.
    package struct BodySequence: Sendable, AsyncSequence {

        package struct AsyncIterator: Sendable, AsyncIteratorProtocol {

            // MARK: - Internal properties

            package let chunkSize: Int
            package let totalSize: Int

            // MARK: - Private properties

            /// The still-unconsumed suffix starts at `bufferIndex`, not index zero: a body
            /// assembled from many small parts (e.g. a multipart form with thousands of fields)
            /// would otherwise drop its front element with `removeFirst()` on every exhausted
            /// buffer, which is O(*n*) per call and O(*n*²) over the whole body. An index cursor
            /// makes advancing past an exhausted buffer O(1) instead, since `buffers` keeps its
            /// value semantics and in-place element updates (`buffers[bufferIndex] = buffer`) don't
            /// shift anything either.
            private var buffers: [Internals.AnyBuffer]
            private var bufferIndex = Int.zero

            private var bytes: Internals.Bytes

            // MARK: - Inits

            package init(
                chunkSize: Int,
                totalSize: Int,
                buffers: [Internals.AnyBuffer]
            ) {
                self.chunkSize = chunkSize
                self.totalSize = totalSize
                self.buffers = buffers
                // Sized for a whole chunk up front, so filling one never grows the storage.
                // Each emitted chunk is a snapshot that shares this storage, so the first write
                // after it has been handed out copies into fresh storage of the same capacity:
                // one allocation per chunk, which an independent chunk needs anyway, and no
                // bytes are copied by that step (the cursors are rewound by then). `ByteBuffer`-
                // backed when NIOCore is available, so every chunk this iterator emits stays on
                // the zero-copy path through `asByteBuffer()` instead of paying a conversion on
                // the NIO writer side.
                #if canImport(NIOCore)
                self.bytes = Internals.Bytes(NIOCore.ByteBuffer(repeating: .zero, count: chunkSize))
                #else
                self.bytes = .init(repeating: .zero, count: chunkSize)
                #endif
                bytes.moveReaderIndex(to: .zero)
                bytes.moveWriterIndex(to: .zero)
            }

            // MARK: - Internal methods

            /// Fills one chunk from the head of `buffers`.
            ///
            /// Iterative on purpose. Recursing once per source buffer meant the stack depth
            /// tracked the number of buffers feeding a single chunk, which a body assembled
            /// from many small parts turns into an overflow.
            ///
            /// - Throws: ``RequestBodyPartUnreadableError`` when a part reported readable bytes and
            ///   could not give them, which a file that was removed or cut short after the body was
            ///   assembled does.
            package mutating func next() async throws -> Internals.Bytes? {
                guard chunkSize > .zero else {
                    return nil
                }

                while bytes.writerIndex < chunkSize {
                    guard bufferIndex < buffers.count else {
                        break
                    }
                    var buffer = buffers[bufferIndex]

                    let availableBytes = chunkSize - bytes.writerIndex
                    let length = Swift.min(buffer.readableBytes, availableBytes)

                    guard length > .zero else {
                        bufferIndex += 1
                        continue
                    }

                    guard let data = await buffer.readData(length) else {
                        // The part advertised readable bytes and then failed to produce them,
                        // typically a file that was removed or cut short after the body was
                        // assembled. Skipping it would send a body shorter than the length
                        // declared for it, and leave the peer waiting for the rest; asserting
                        // would take a debug build down over something outside the program. The
                        // request fails with the reason instead.
                        throw RequestBodyPartUnreadableError(expectedBytes: buffer.readableBytes)
                    }

                    bytes.writeBytes(data)

                    // The cursor advanced on the local copy, so it has to be written back.
                    // This is the one place the value semantics of `Internals.Buffer` are load
                    // bearing in this file: the array element is a distinct copy until it is
                    // reassigned.
                    if buffer.readableBytes == .zero {
                        bufferIndex += 1
                    } else {
                        buffers[bufferIndex] = buffer
                    }
                }

                guard bytes.readableBytes > .zero else {
                    return nil
                }

                // Value semantics, not a copy constructor: `bytes` is a struct, so this is
                // already an independent snapshot before it gets rewound below.
                let chunk = bytes

                bytes.moveReaderIndex(to: .zero)
                bytes.moveWriterIndex(to: .zero)

                return chunk
            }
        }

        // MARK: - Private static properties

        /// How many chunks a body is aimed at, before the bounds below have their say.
        ///
        /// Every chunk is one write, and on the `.nio` executors a write costs about the same
        /// whatever its size: a hop to the event loop, AsyncHTTPClient's bookkeeping and a system
        /// call, some 40 µs on a Mac. Aimed at 10,000 chunks, every body under 160 MB went out in
        /// chunks of 16 KiB, and a 256 MiB upload made 10,000 writes and ran at 570 to 830 MiB/s;
        /// in chunks of 256 KiB it runs at 1,900 to 2,300. Sixty-four keeps a body of up to 1 MiB in
        /// chunks of 16 KiB, as before, and sends anything from 16 MiB up in chunks of 256 KiB.
        private static let targetChunkCount = 64

        package static let minimumChunkSize = 16 * 1_024

        /// The most one chunk holds, whatever `payloadChunkSize(_:)` asked for.
        ///
        /// A chunk is one write to the transport, and the `.nio` executors report a write, to the
        /// progress and to the idle deadline, only once all of it went out. An 8 MiB chunk on a
        /// link of 1 MiB/s left 8 s with nothing reported, and a read timeout of 3 s ended an
        /// upload that was moving. At this size the same link reports four times a second.
        package static let maximumChunkSize = 256 * 1_024

        // MARK: - Internal properties

        package let chunkSize: Int
        package let totalSize: Int

        package var isEmpty: Bool {
            buffers.isEmpty
        }

        /// The file this whole body already lives in, when it's backed by exactly one buffer
        /// that is itself an unread, non-temporary `Internals.FileBuffer`: uploading
        /// straight from that file would produce exactly these bytes, with nothing to drain or
        /// copy first. `nil` for anything else: no buffers, more than one (multipart included),
        /// a `DataBuffer`, or a `FileBuffer` that doesn't qualify. See
        /// `Internals.Buffer.wholeFileURL` for what "qualify" means.
        package var wholeFileURL: URL? {
            guard buffers.count == 1, let fileBuffer = buffers[0] as? Internals.FileBuffer else {
                return nil
            }

            return fileBuffer.wholeFileURL
        }

        /// Whether any buffer is backed by a file rather than by memory.
        package var isBackedByFile: Bool {
            buffers.contains { $0 is Internals.FileBuffer }
        }

        // MARK: - Private properties

        private let buffers: [Internals.AnyBuffer]

        // MARK: - Inits

        package init(
            chunkSize: Int?,
            buffers: [Internals.AnyBuffer]
        ) {
            // `readableBytes`, not `estimatedBytes`. The iterator emits exactly what the
            // cursors can still read, while the estimate is the size of the whole store, so a
            // partially read buffer made this overstate the body and left the declared length
            // larger than what actually goes out. It also drops a stat call per file backed
            // buffer.
            //
            // Added with overflow checked: on a 32-bit platform two files of 1.5 GiB make a body
            // that `Int` cannot count, and a plain sum would trap. The sizes that reach here from a
            // `Form` or a cURL command were checked already (`RequestBody.checked(chunkSize:buffers:)`),
            // so this only keeps a body that was not from being read as a smaller one.
            let totalSize = Self.totalSize(of: buffers.lazy.map(\.readableBytes)) ?? .max

            // A non-positive explicit `chunkSize` (`payloadChunkSize(0)`, or a caller-computed
            // value that can evaluate to `0`/negative) is treated the same as `nil`, mirroring how
            // a non-positive `maximumConcurrentConnections` means "no limit". Taken as-is, it would
            // bypass `defaultChunkSize`'s clamping, `AsyncIterator.next()` would yield no chunks at
            // all (`guard chunkSize > .zero`), and the body would be sent empty while `totalSize`/
            // `RequestBody.knownWireSize` still declare the real length, surfacing as an opaque
            // body/length-mismatch error.
            //
            // A positive one is bounded by the body and by `maximumChunkSize`. The iterator
            // allocates a whole chunk up front: `payloadChunkSize(1 << 30)` took 2 GiB for a body of
            // ten bytes, and `payloadChunkSize(.max)` trapped in `ByteBuffer`.
            if let chunkSize, chunkSize > .zero {
                self.chunkSize = Swift.min(chunkSize, Self.maximumChunkSize, totalSize)
            } else {
                self.chunkSize = Self.defaultChunkSize(totalSize: totalSize)
            }
            self.totalSize = totalSize
            self.buffers = buffers
        }

        // MARK: - Package static methods

        /// The sum of `sizes`, or `nil` when it is more than an `Int` can count.
        package static func totalSize<Sizes: Sequence>(of sizes: Sizes) -> Int? where Sizes.Element == Int {
            var total = Int.zero

            for size in sizes {
                let (sum, overflow) = total.addingReportingOverflow(size)

                guard !overflow else {
                    return nil
                }

                total = sum
            }

            return total
        }

        // MARK: - Private static methods

        /// The chunk size of a body of `totalSize` bytes when `payloadChunkSize(_:)` was not set:
        /// the body over ``targetChunkCount``, between ``minimumChunkSize`` and
        /// ``maximumChunkSize``, and never more than the body.
        package static func defaultChunkSize(totalSize: Int) -> Int {
            guard totalSize > .zero else {
                return .zero
            }

            // Unclamped, the division produced one byte chunks for a small body: a hundred byte
            // request body became a hundred writes, each with its own future and its own progress
            // event.
            let target = Swift.max(totalSize / targetChunkCount, minimumChunkSize)
            return Swift.min(target, maximumChunkSize, totalSize)
        }

        // MARK: - Internal methods

        /// The same body without its first `count` bytes: what is left to send after that many
        /// have already been delivered.
        ///
        /// Only the cursors move, never the stores behind them, so nothing is read or copied and
        /// the receiver stays whole (a buffer is a value over a shared store). A `count` past the
        /// end leaves an empty body.
        ///
        /// - Precondition: `count` is not negative.
        package func dropping(first count: Int) -> BodySequence {
            precondition(count >= .zero, "Cannot drop \(count) bytes")

            var remaining = count
            var kept: [Internals.AnyBuffer] = []

            for var buffer in buffers {
                let readable = buffer.readableBytes

                if remaining >= readable {
                    remaining -= readable
                    continue
                }

                if remaining > .zero {
                    buffer.moveReaderIndex(to: buffer.readerIndex + remaining)
                    remaining = .zero
                }

                kept.append(buffer)
            }

            return BodySequence(chunkSize: chunkSize, buffers: kept)
        }

        package func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(
                chunkSize: chunkSize,
                totalSize: totalSize,
                buffers: buffers
            )
        }
    }
}
