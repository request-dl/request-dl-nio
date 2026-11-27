//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream

extension Internals {

    /// A slot of a ``ThrottledExecutor``, given back once, by whoever gets there first: the request
    /// that ends, or nothing at all.
    ///
    /// A request that is over gives its slot back through ``give()``. One that is never told it is
    /// over, because the event loop that would have told it was shut down and dropped what it had
    /// queued, gives it back when the last thing that referred to it goes away. Without that, the
    /// slot would stay taken for the rest of the session, which every client of it shares, and after
    /// as many of them as the limit allows, later requests would wait for ever.
    package final class ThrottlePermit: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()

        // MARK: - Unsafe properties

        private var _release: (@Sendable () -> Void)?

        // MARK: - Inits

        /// - Parameter release: What gives the slot back, the closure ``ThrottledExecutor/acquire(pausing:)``
        ///   hands out. It is called once at most.
        package init(_ release: @escaping @Sendable () -> Void) {
            _release = release
        }

        deinit {
            give()
        }

        // MARK: - Package methods

        /// Gives the slot back. Only the first call does anything.
        package func give() {
            let release = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { _release = nil }
                return _release
            }

            release?()
        }
    }
}
