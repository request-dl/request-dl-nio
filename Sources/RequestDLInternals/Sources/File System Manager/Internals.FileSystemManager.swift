//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)
import NIOCore
import NIOFileSystem
import NIOPosix
#else
import Foundation
import SwiftAsyncStream
#endif

extension Internals {

    /// Owns the thread pool `Internals.fileSystem` runs blocking file work on.
    ///
    /// ## Why not `NIOFileSystem.FileSystem.shared`
    ///
    /// `.shared` runs on `NIOSingletons.posixBlockingThreadPool`, a thread pool shared by the
    /// whole process and sized to `System.coreCount` by default (the same size class as Swift
    /// Concurrency's cooperative pool). Under `swift-testing`'s parallel execution, with many
    /// suites each opening their own cache/buffer file at once, that pool saturates the same way
    /// the cooperative pool did before `Internals.FileStreamBuffer` moved off it: not because any
    /// single read or write is slow, but because `Internals.Buffer.Storage` budgets 5s for the
    /// whole open-seek-transfer sequence, and several individually-fast calls each queuing for a
    /// turn on an undersized shared pool can add up past that in aggregate.
    ///
    /// A pool sized for this package's own usage, rather than the process-wide default, fixes
    /// that without reaching for `NIOSingletons.blockingPoolThreadCountSuggestion`, which is a
    /// one-shot, process-global setting a library has no business imposing on whatever else the
    /// host application uses NIO's shared pool for.
    package enum FileSystemManager {

        #if canImport(NIOCore)

        // MARK: - Private static properties

        private static let threadPool: NIOThreadPool = {
            let threadPool = NIOThreadPool(numberOfThreads: Swift.max(16, System.coreCount * 4))
            threadPool.start()
            return threadPool
        }()

        // MARK: - Internal static properties

        package static let shared: NIOFileSystem.FileSystem = {
            NIOFileSystem.FileSystem(threadPool: threadPool)
        }()

        // MARK: - Internal static methods

        /// Runs a blocking, non-`NIOFileSystem` file operation on the same pool every other
        /// blocking file operation in `Internals` uses, rather than whichever Swift Concurrency
        /// cooperative thread happens to call in here. See `FileStreamBuffer`'s doc for why that
        /// distinction matters under `swift-testing`'s parallel execution.
        ///
        /// - Note: Exists for platform-specific calls `NIOFileSystem` has no notion of (Darwin's
        /// file protection attributes) that still touch the same files this pool already owns.
        package static func run<T: Sendable>(
            _ body: @escaping @Sendable () throws -> T
        ) async throws -> T {
            try await threadPool.runIfActive(body)
        }

        #else

        // MARK: - Private static properties

        private static let threadPool = PortableBlockingPool(
            threadCount: Swift.max(64, ProcessInfo.processInfo.activeProcessorCount * 16)
        )

        // MARK: - Internal static methods

        /// Same contract as the `NIOThreadPool`-backed overload above, ported to a build without
        /// NIO: still never runs a blocking file syscall on whichever Swift Concurrency
        /// cooperative thread happens to call in here, since that is what the watchdog-false-
        /// positive problem this type exists to solve actually turns on, not `NIOThreadPool`
        /// specifically.
        ///
        /// `DispatchQueue.global()` isn't used because that queue is shared by everything else in
        /// the process, and under `swift-testing`'s parallel execution (a sudden burst of hundreds
        /// of suites each opening their own file at once) its ramp-up lag was observed adding up
        /// past `Internals.Buffer.Storage`'s per-operation budget in aggregate on CI macOS runners.
        /// `PortableBlockingPool` below is the same dedicated-pool fix as the NIOCore side: real OS
        /// threads that never return to GCD's shared pool for anything else.
        ///
        /// Sized more generously than the NIOCore side's `max(16, coreCount * 4)` (`max(64,
        /// coreCount * 16)` instead): these are plain blocking-I/O threads, cheap to keep idle on
        /// any platform this trait targets, and CI's constrained core count would otherwise size
        /// the pool too small for a single suite's own concurrency burst (one test alone fires 64
        /// tasks at once) on top of everything else the portable test run has in flight.
        ///
        /// That figure is a ceiling, not a count: threads start as work needs them (see
        /// `PortableBlockingPool`), so a process that only reads a file now and then does not hold
        /// 96 to 160 of them, each with a 1 MiB stack.
        package static func run<T: Sendable>(
            _ body: @escaping @Sendable () throws -> T
        ) async throws -> T {
            try await threadPool.run(body)
        }

        #endif
    }

    /// The file system every blocking file operation in `Internals` goes through.
    #if canImport(NIOCore)
    package static var fileSystem: NIOFileSystem.FileSystem {
        FileSystemManager.shared
    }
    #else
    package static var fileSystem: PortableFileSystem.Type {
        PortableFileSystem.self
    }
    #endif
}

#if !canImport(NIOCore)

/// A fixed-size pool of dedicated OS threads for blocking file work, ported without NIO. See
/// `Internals.FileSystemManager.run`'s doc comment for why this exists instead of
/// `DispatchQueue.global()`: threads started here only ever run work handed to this pool, so
/// they cannot be starved by unrelated `.utility`-queue work elsewhere in the process the way a
/// shared GCD queue's own worker ramp-up was observed to under heavy concurrent test load.
final class PortableBlockingPool: @unchecked Sendable {

    // MARK: - Private properties

    private let condition = NSCondition()
    // `FIFOQueue`, not `Array`: a plain array's `removeFirst()` shifts every remaining item on
    // every dequeue, so a queue depth of N costs O(N) per dequeue (O(N²) to drain a burst) while
    // every competing thread holds `condition`'s lock doing that shifting. `FIFOQueue` dequeues
    // in amortized O(1) instead.
    private var workItems = FIFOQueue<() -> Void>()

    private let maximumThreadCount: Int
    private var queuedCount = 0
    private var idleCount = 0

    /// Threads started so far, exposed for tests. Guarded by `condition`.
    private var _startedThreadCount = 0

    // MARK: - Internal properties

    var startedThreadCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return _startedThreadCount
    }

    // MARK: - Inits

    /// - Parameter threadCount: The most threads this pool ever starts. None are started here:
    ///   a thread starts when work is queued and no waiting thread is free to take it, so the
    ///   limit stays reachable by a burst (the reason it is high) without a process that only
    ///   reads a file now and then paying for every one of them.
    init(threadCount: Int) {
        maximumThreadCount = threadCount
    }

    // MARK: - Internal methods

    /// Runs `body` on this pool and suspends the calling task until it completes.
    func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            condition.lock()
            workItems.append {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            queuedCount += 1

            // More queued than there are waiting threads to take it: one more is needed, if the
            // limit allows. A waiting thread that was signalled but has not woken yet still
            // counts as waiting, which is why this compares against everything queued.
            if queuedCount > idleCount, _startedThreadCount < maximumThreadCount {
                _startThread()
            }

            condition.signal()
            condition.unlock()
        }
    }

    // MARK: - Private methods

    /// Starts one worker. Called with `condition` locked.
    private func _startThread() {
        let thread = Thread { [self] in
            _runLoop()
        }
        thread.name = "com.requestdl.portable-blocking-pool.\(_startedThreadCount)"
        // Matches the default main thread stack size. The work run here is plain,
        // non-recursive file I/O, so the platform default has never been a constraint; this
        // just avoids inheriting whatever (possibly much smaller) stack size the thread that
        // happens to start it was given.
        thread.stackSize = 1 << 20
        _startedThreadCount += 1
        thread.start()
    }

    /// Body of every thread this pool starts. Never returns, matching every other fixed-size
    /// thread pool: the thread exists for exactly as long as the process does.
    private func _runLoop() {
        while true {
            condition.lock()

            while workItems.isEmpty {
                idleCount += 1
                condition.wait()
                idleCount -= 1
            }

            // `isEmpty` was just checked under this same lock, with no unlock in between, so this
            // always has an element. `popFirst()` returning `nil` is a checkable condition anyway,
            // so there's no reason to trap on it instead of just looping back to wait again like a
            // spurious wakeup would.
            guard let workItem = workItems.popFirst() else {
                condition.unlock()
                continue
            }
            queuedCount -= 1
            condition.unlock()

            workItem()
        }
    }
}

#endif
