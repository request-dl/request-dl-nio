//
// See LICENSE for this package's licensing information.
//

import RequestDLInternals

/// A structure that represents an asynchronous response.
public struct AsyncResponse: Sendable, AsyncSequence {

    ///
    /// A structure that defines an async iterator for the asynchronous response.
    ///
    public struct Iterator: Sendable, AsyncIteratorProtocol {

        fileprivate let seed: Internals.TaskSeed
        fileprivate var iterator: Internals.AsyncResponse.Iterator
        fileprivate let onResponseHead: (@Sendable (Result<Internals.ResponseHead, Error>) -> Void)?
        fileprivate let validateHead: (@Sendable (Internals.ResponseHead) throws -> Void)?
        fileprivate let deadline: Internals.ResourceDeadline

        ///
        /// Returns the next element in the sequence, or nil if there are no more elements.
        ///
        /// - Returns: The next element in the sequence.
        ///
        mutating public func next() async throws -> Element? {
            do {
                // `deadline.race(_:)` may run this closure as a real task-group child task, so it
                // captures `iterator`'s *current value* immutably and owns a private mutable copy
                // of it entirely within its own execution, rather than mutating the `var` this
                // method itself owns from what could be a different task.
                let startIterator = iterator
                let (step, updatedIterator) = try await deadline.race(seed: seed) {
                    var iterator = startIterator
                    let step = try await iterator.next()
                    return (step, iterator)
                }
                iterator = updatedIterator

                switch step {
                case .upload(let step):
                    return .upload(
                        UploadStep(
                            chunkSize: step.chunkSize,
                            totalSize: step.totalSize
                        )
                    )
                case .download(let step):
                    // Before anything of the response is handed on: a head that isn't the one a
                    // continuation has to be fails here, with no byte of its body delivered.
                    try validateHead?(step.head)

                    // Fires at most once: the underlying iterator only ever produces a single
                    // `.download` case, after which it's exhausted (see
                    // `Internals.AsyncResponse.Iterator.next()`), so there's no later call this
                    // could re-fire from.
                    onResponseHead?(.success(step.head))

                    return .download(
                        DownloadStep(
                            head: .init(step.head),
                            bytes: AsyncBytes(
                                seed: seed,
                                bytes: step.bytes,
                                deadline: deadline
                            )
                        )
                    )
                case .none:
                    return nil
                }
            } catch is Internals.ResourceTimeoutError {
                let error = ResourceTimeoutError()
                onResponseHead?(.failure(error))
                throw error
            } catch is Internals.ReadTimeoutError {
                let error = ReadTimeoutError()
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.RedirectError {
                let error = RedirectError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.SOCKSAuthenticationRejectedError {
                let error = ProxyAuthorizationError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.RequestBodyPartUnreadableError {
                let error = RequestBodyUnreadableError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.InvalidHeaderError {
                let error = InvalidHeaderError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.InvalidMethodError {
                let error = InvalidMethodError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.UnsupportedContentEncodingError {
                let error = UnsupportedContentEncodingError(value: error.value)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.DecompressionError {
                let error = DecompressionError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch let error as Internals.DownloadResumptionMismatchError {
                let error = DownloadResumptionError(error)
                onResponseHead?(.failure(error))
                throw error
            } catch {
                onResponseHead?(.failure(error))
                throw error
            }
        }
    }

    public typealias Element = ResponseStep

    // MARK: - Internal properties

    var logger: Internals.TaskLogger? {
        response.logger
    }

    /// Where the executor reports what each exchange on the wire measured, read by the `TaskResult`
    /// this response is collected into. `nil` for a response that never touched the wire.
    let metrics: Internals.RequestMetricsCollector?

    // MARK: - Private properties

    private let seed: Internals.TaskSeed
    private let response: Internals.AsyncResponse
    private let onResponseHead: (@Sendable (Result<Internals.ResponseHead, Error>) -> Void)?
    private let validateHead: (@Sendable (Internals.ResponseHead) throws -> Void)?
    private let deadline: Internals.ResourceDeadline

    // MARK: - Inits

    init(
        seed: Internals.TaskSeed,
        response: Internals.AsyncResponse,
        onResponseHead: (@Sendable (Result<Internals.ResponseHead, Error>) -> Void)? = nil,
        validateHead: (@Sendable (Internals.ResponseHead) throws -> Void)? = nil,
        deadline: Internals.ResourceDeadline = .init(nanoseconds: nil),
        metrics: Internals.RequestMetricsCollector? = nil
    ) {
        self.seed = seed
        self.response = response
        self.onResponseHead = onResponseHead
        self.validateHead = validateHead
        self.deadline = deadline
        self.metrics = metrics
    }

    // MARK: - Public methods

    ///
    /// Returns an async iterator over the elements of the sequence.
    ///
    /// - Returns: An async iterator for the asynchronous response.
    ///
    public func makeAsyncIterator() -> Iterator {
        Iterator(
            seed: seed,
            iterator: response.makeAsyncIterator(),
            onResponseHead: onResponseHead,
            validateHead: validateHead,
            deadline: deadline
        )
    }
}
