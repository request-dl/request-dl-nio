//
// See LICENSE for this package's licensing information.
//

// Waits on HTTPClient.Body.StreamWriter's futures: entirely .nio/.nioTransportServices-only.
#if canImport(NIOCore)

import AsyncHTTPClient
import NIOCore
import SwiftAsyncStream

extension Internals {

    /// Tells the task that sends a `.nio` request body when the exchange it sends it on is over,
    /// so it never waits on a write for longer than that exchange lasts.
    ///
    /// The task awaits the future of each write, which is AsyncHTTPClient's back-pressure: it is
    /// left pending while the connection is not writable. When the exchange fails, is cancelled or
    /// is redirected at that moment, AsyncHTTPClient 1.42.5 replaces its state without completing
    /// that future. Awaited on its own, it kept the task suspended for the life of the process,
    /// and with it the body: an open file, or the whole `Data` of a memory body.
    ///
    /// The response receiver ends the exchange from every callback that ends one
    /// (`didFinishRequest`, `didReceiveError`, `failIfNotStarted`), and ends a hop from
    /// `willFollowRedirect`, which AsyncHTTPClient calls before it starts the next hop. A task
    /// remembers the hop it started on and stops waiting once that hop is over, so a `307` or `308`
    /// that sends the body again is not stopped by the hop before it.
    ///
    /// One instance per request execution, shared by every hop of it.
    package final class UploadExchange: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()

        // MARK: - Unsafe properties

        private var _hop = 0
        private var _isOver = false
        private var _nextWaiter = 0
        private var _waiters: [Int: @Sendable () -> Void] = [:]

        // MARK: - Inits

        package init() {}

        // MARK: - Internal methods

        /// The hop a body task that starts now sends its body on. Read when AsyncHTTPClient asks
        /// for the body, not later from the task.
        package func currentHop() -> Int {
            lock.withLock { _hop }
        }

        /// Awaits `write`, unless the hop `hop` ends first.
        ///
        /// - Throws: What `write` fails with, or `HTTPClientError.cancelled` once the hop or the
        ///   exchange is over. AsyncHTTPClient ignores a body that fails after the request is
        ///   finished or redirected, which is the only time this error is thrown.
        package func wait(for write: EventLoopFuture<Void>, hop: Int) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumption = Resumption(continuation)

                let waiter: Int? = lock.withLock {
                    guard !_isOver, _hop == hop else {
                        return nil
                    }

                    let waiter = _nextWaiter
                    _nextWaiter += 1
                    _waiters[waiter] = { resumption.resume(with: .failure(HTTPClientError.cancelled)) }
                    return waiter
                }

                guard let waiter else {
                    resumption.resume(with: .failure(HTTPClientError.cancelled))
                    return
                }

                write.whenComplete { result in
                    _ = self.lock.withLock { self._waiters.removeValue(forKey: waiter) }
                    resumption.resume(with: result)
                }
            }
        }

        /// The hop is over: AsyncHTTPClient follows a redirect, and a body it sends again is
        /// sent by a new task.
        package func endHop() {
            end { $0._hop += 1 }
        }

        /// The exchange is over, every hop of it.
        package func end() {
            end { $0._isOver = true }
        }

        // MARK: - Private methods

        private func end(_ change: (UploadExchange) -> Void) {
            let waiters = lock.withLock {
                change(self)

                let waiters = _waiters.values
                _waiters.removeAll()
                return Array(waiters)
            }

            for waiter in waiters {
                waiter()
            }
        }
    }
}

extension Internals.UploadExchange {

    /// Resumes a continuation once, whichever of the write and the end of the hop comes first.
    fileprivate final class Resumption: @unchecked Sendable {

        private let lock = Lock()
        private var _continuation: CheckedContinuation<Void, Error>?

        init(_ continuation: CheckedContinuation<Void, Error>) {
            _continuation = continuation
        }

        func resume(with result: Result<Void, Error>) {
            let continuation = lock.withLock {
                defer { _continuation = nil }
                return _continuation
            }

            continuation?.resume(with: result)
        }
    }
}

#endif
