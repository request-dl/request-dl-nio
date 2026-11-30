//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream

extension Internals {

    /// Accumulates the transactions one request went through, as the transport reports them.
    ///
    /// A request that follows redirects, or resumes a download, runs several exchanges on the wire, and
    /// each one is reported by the transport when it ends, on whatever thread that transport uses. The
    /// collector is the one place those reports meet, so the task that reads them back later does not
    /// need to know which transport produced them or on which thread they arrived.
    ///
    /// Reading is a snapshot. A transaction that has not ended yet is not in it, which is why the
    /// metrics of a body that is still streaming are incomplete until it has been drained.
    package final class RequestMetricsCollector: @unchecked Sendable {

        // MARK: - Private properties

        private let lock = Lock()

        // MARK: - Unsafe properties

        private var _transactions: [TransactionMetrics] = []

        /// What happened before the transport started this request, which is not the transport's to
        /// record: a conditional revalidation that did not settle the matter. Kept apart from
        /// `_transactions` so the indices ``append(_:)`` hands out stay what they were.
        private var _prefix: [TransactionMetrics] = []

        /// Collectors of requests made again as part of this one.
        private var _followed: [RequestMetricsCollector] = []

        // MARK: - Inits

        package init() {}

        // MARK: - Internal methods

        /// Records a transaction that has ended, after the ones that came before it.
        ///
        /// - Returns: Where it was recorded, for ``setError(_:at:)``.
        @discardableResult
        package func append(_ transaction: TransactionMetrics) -> Int {
            lock.withLock {
                _transactions.append(transaction)
                return _transactions.count - 1
            }
        }

        /// Sets the error that ended a transaction already recorded, for transports that only learn
        /// it after the transaction's metrics were reported. Leaves a transaction that already has
        /// an error alone.
        package func setError(_ error: any Error, at index: Int) {
            lock.withLock {
                guard _transactions.indices.contains(index), _transactions[index].error == nil else {
                    return
                }

                _transactions[index].error = error
            }
        }

        /// Puts transactions in front of every one the transport records, in the order given.
        ///
        /// They are not recorded through ``append(_:)``: what the transport already recorded keeps its
        /// indices, so ``setError(_:at:)`` still finds the transaction it was meant for.
        package func prepend(_ transactions: [TransactionMetrics]) {
            lock.withLock {
                _prefix = transactions + _prefix
            }
        }

        /// Reads what `other` records after what this one does, whenever the transactions are
        /// asked for: a request made again as part of this one is not over when it starts.
        package func follow(_ other: RequestMetricsCollector) {
            lock.withLock { _followed.append(other) }
        }

        /// The transactions that have ended so far, in the order they ended.
        package func transactions() -> [TransactionMetrics] {
            let (own, followed) = lock.withLock { (_prefix + _transactions, _followed) }
            return own + followed.flatMap { $0.transactions() }
        }
    }
}
