//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.Data
#endif

/// A structure that represents asynchronous bytes.
public struct AsyncBytes: Sendable, AsyncSequence, Hashable {

    ///
    /// A structure that defines an async iterator for the asynchronous bytes.
    ///
    public struct AsyncIterator: AsyncIteratorProtocol {

        fileprivate let seed: Internals.TaskSeed
        fileprivate var iterator: Internals.AsyncBytes.AsyncIterator
        fileprivate let deadline: Internals.ResourceDeadline

        ///
        /// Returns the next element in the sequence, or nil if there are no more elements.
        ///
        /// - Returns: The next element in the sequence.
        ///
        public mutating func next() async throws -> Data? {
            // See `AsyncResponse.Iterator.next()` for why `iterator` is captured immutably here
            // and re-assigned afterward, rather than mutated directly inside the raced closure.
            let startIterator = iterator
            do {
                let (element, updatedIterator) = try await deadline.race(seed: seed) {
                    var iterator = startIterator
                    let element = try await iterator.next()
                    return (element, iterator)
                }
                iterator = updatedIterator
                return element
            } catch is Internals.ResourceTimeoutError {
                throw ResourceTimeoutError()
            } catch is Internals.ReadTimeoutError {
                throw ReadTimeoutError()
            } catch is AsyncBytesReadError {
                throw ResponseBodyUnreadableError()
            } catch let error as Internals.DecompressionError {
                throw DecompressionError(error)
            } catch let error as Internals.DownloadResumptionMismatchError {
                throw DownloadResumptionError(error)
            } catch let error as Internals.ReadingModeItemTooLargeError {
                // The rest of the response is not read, so there is no reason to keep receiving
                // it for as long as the caller holds these bytes.
                seed()
                throw ReadingModeItemTooLargeError(error)
            }
        }
    }

    public typealias Element = Data

    // MARK: - Public properties

    ///
    /// The total size of the response body.
    ///
    /// Internally, the value is known when the client receives the response head which contains the
    /// `Content-Length` header.
    ///
    /// It is `0` when the size is not known: a chunked body, and any response that names a
    /// `Content-Encoding`. `Content-Length` counts the bytes as they were sent, and a body that is
    /// decoded (by the system, by the transport or by a ``Decompressor``) is longer than that.
    ///
    public var totalSize: Int {
        bytes.totalSize
    }

    // MARK: - Internal properties

    var logger: Internals.TaskLogger? {
        bytes.logger
    }

    // MARK: - Private properties

    private let seed: Internals.TaskSeed
    fileprivate let bytes: Internals.AsyncBytes
    private let deadline: Internals.ResourceDeadline

    // MARK: - Inits

    init(
        seed: Internals.TaskSeed,
        bytes: Internals.AsyncBytes,
        deadline: Internals.ResourceDeadline = .init(nanoseconds: nil)
    ) {
        self.seed = seed
        self.bytes = bytes
        self.deadline = deadline
    }

    // MARK: - Internal methods

    /// Ends the transfer now instead of when the last reference to these bytes goes away, which
    /// is what dropping them does anyway. For a reader that has decided to read nothing more
    /// while its caller still holds the bytes.
    func cancelTransfer() {
        seed()
    }

    // MARK: - Public methods

    ///
    /// Returns an async iterator over the elements of the sequence.
    ///
    /// - Returns: An async iterator for the asynchronous bytes.
    ///
    public func makeAsyncIterator() -> AsyncIterator {
        .init(
            seed: seed,
            iterator: bytes.makeAsyncIterator(),
            deadline: deadline
        )
    }
}

// MARK: - Equatable, Hashable

extension AsyncBytes {

    // `deadline` deliberately left out: it's incidental race metadata, not part of what
    // identifies one `AsyncBytes` stream, the same way it was identified by `seed`/`bytes` alone
    // before `.resource` timeouts existed.
    /// Returns whether both values refer to the same stream of bytes.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.seed == rhs.seed && lhs.bytes == rhs.bytes
    }

    /// Hashes the identity of the stream of bytes.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(seed)
        hasher.combine(bytes)
    }
}
