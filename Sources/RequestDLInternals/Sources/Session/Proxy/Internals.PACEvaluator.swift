//
// See LICENSE for this package's licensing information.
//

#if canImport(Darwin) && canImport(CFNetwork)

import CFNetwork
import SwiftAsyncStream

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import struct Foundation.DispatchTime
import class Foundation.Thread
import struct Foundation.URL
#endif

extension Internals {

    /// Bridges `CFNetworkExecuteProxyAutoConfigurationURL` (a callback/`CFRunLoopSource` API,
    /// not `async`-native) into `async throws`.
    ///
    /// The Swift Concurrency cooperative thread pool never runs a `CFRunLoop` on any of its
    /// threads (nothing calls `CFRunLoopRun()`/`CFRunLoopRunInMode()` there), so simply adding
    /// the source CFNetwork hands back to "the current run loop" from a `Task` would leave it
    /// registered but never pumped: the callback would never fire, and the awaiting
    /// continuation would hang forever.
    ///
    /// This spins one dedicated, short-lived `Thread` per evaluation instead, whose only job is
    /// to add the source to its own run loop and pump that loop (`CFRunLoopRunInMode`) until
    /// either the callback fires or `timeout` elapses.
    ///
    /// One thread per call, not a shared long-lived one: PAC evaluation is a rare, slow
    /// (network-fetch-bound), cached operation (see `Internals.PACProxyCache`), so the cost of
    /// spinning a thread per *uncached* call is negligible next to the fetch itself, and it
    /// avoids the lifecycle/reentrancy bookkeeping a shared pumped run loop would need for
    /// concurrent callers.
    package enum PACEvaluator {

        /// Why `evaluate(scriptURL:targetURL:timeout:)` didn't produce a proxy list.
        package enum Error: Swift.Error, Sendable {
            /// The script's fetch and evaluation didn't finish within `timeout`.
            case timedOut
            /// The script fetched, but failed to parse or evaluate as JavaScript, threw, or the
            /// input was malformed enough that `CFNetworkExecuteProxyAutoConfigurationURL` itself
            /// reported failure through `pacEvaluationCallback`'s `error` rather than by starting
            /// at all.
            case executionFailed(String)
            /// CFNetwork answered `kCFErrorPACFileError` (`Code=308`): it could not make a script
            /// of what it fetched.
            ///
            /// That is what a script that is broken gets, and also, every 39th time a script URL
            /// it had not fetched before is fetched in the process, a script that is fine: it
            /// opens a TLS handshake on the plain HTTP connection to the script, which the server
            /// of the script never answers, and gives up with this. The same URL asked again
            /// straight away works, which is why ``evaluate(scriptURL:targetURL:timeout:)`` asks
            /// once more.
            case pacFileError(String)
        }

        /// Fetches `scriptURL`'s contents, evaluates it as a PAC script against `targetURL`, and
        /// returns the first directly-usable proxy the script resolves to (`nil` for an explicit
        /// direct connection). A script whose answer names nothing this package can use is
        /// ``Error/executionFailed(_:)``, not a direct connection.
        ///
        /// Parsed via `Internals.SystemProxyResolver.scriptAnswer(in:)`, on the same
        /// dictionary-shape parsing the non-PAC path already does, since
        /// `CFNetworkExecuteProxyAutoConfigurationURL`'s result uses the identical shape
        /// `CFNetworkCopyProxiesForURL` does (minus any `kCFProxyTypeAutoConfigurationURL` entry,
        /// CFNetwork's own guarantee that a script cannot chain to another PAC file).
        ///
        /// This parsing happens inside `pacEvaluationCallback`, before the result ever crosses
        /// back into `async` context: the raw `CFArray` of `[String: Any]` dictionaries isn't
        /// `Sendable`, but the parsed `Internals.Proxy?` is.
        package static func evaluate(
            scriptURL: URL,
            targetURL: URL,
            timeout: Double
        ) async throws -> Internals.Proxy? {
            try await evaluating(timeout: timeout) { remaining in
                try await evaluateOnce(scriptURL: scriptURL, targetURL: targetURL, timeout: remaining)
            }
        }

        /// Runs `attempt` with `timeout`, and once more with what is left of it if CFNetwork
        /// answered it with ``Error/pacFileError(_:)``.
        ///
        /// Once, and not until it works: a script that is broken gets the same answer every time,
        /// and asking again then only costs another fetch before the failure is reported, which
        /// `Internals.PACProxyCache` keeps for a while so that the next request does not pay for it.
        /// Every other error is the answer, and so is the second one.
        ///
        /// - Parameter now: The monotonic clock, in nanoseconds. A test replaces it.
        package static func evaluating(
            timeout: Double,
            now: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            _ attempt: (Double) async throws -> Internals.Proxy?
        ) async throws -> Internals.Proxy? {
            let start = now()

            do {
                return try await attempt(timeout)
            } catch let error as Error {
                guard case .pacFileError = error else {
                    throw error
                }

                let remaining = timeout - Double(now() &- start) / 1_000_000_000

                guard remaining > 0 else {
                    throw error
                }

                return try await attempt(remaining)
            }
        }

        private static func evaluateOnce(
            scriptURL: URL,
            targetURL: URL,
            timeout: Double
        ) async throws -> Internals.Proxy? {
            // Neither a bare `withCheckedThrowingContinuation` nor the `Task` awaiting it observe
            // cancellation on their own: without this, a caller cancelled while `timeout` (up to
            // 30s) is still running stays suspended for the rest of it regardless, and the
            // dedicated thread keeps pumping its run loop the whole time too. `state` bridges
            // `onCancel` (which can fire before, during, or after the continuation/box below even
            // exist) to whichever of those is currently true. See `PACCancellationState`.
            let state = PACCancellationState()

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Internals.Proxy?, Swift.Error>) in
                    let box = PACContinuationBox(continuation)

                    guard !state.attach(box) else {
                        // Already cancelled before this closure even ran: answer immediately,
                        // never spinning up the thread at all.
                        box.cancel()
                        return
                    }

                    let thread = Thread {
                        box.run(scriptURL: scriptURL, targetURL: targetURL, timeout: timeout)
                    }
                    thread.name = "RequestDL.PACEvaluator"
                    thread.stackSize = 256 * 1_024
                    thread.start()
                }
            } onCancel: {
                state.cancel()
            }
        }

        /// The error to answer `evaluate(scriptURL:targetURL:timeout:)`'s continuation with when
        /// `CFRunLoopRunInMode` returns `result` without CFNetwork having called back.
        ///
        /// Every outcome maps to *something*. A run loop that returned `.finished` (it ran out of
        /// sources) or `.handledSource` (`returnAfterSourceHandled` is `false`, so it should not
        /// happen, but the type allows it) would otherwise leave the caller suspended on a
        /// continuation nobody would ever answer, and so would any case a future SDK might add.
        ///
        /// `.stopped` gets an error here too, rather than being excluded. It is the success path:
        /// `pacEvaluationCallback` resumes and only then stops the loop, so by the time the loop
        /// returns, the continuation is already answered and the box's idempotent `resume` turns
        /// this into a no-op. It is only ever used if something *other* than that callback
        /// stopped the loop, which is exactly the case that must not hang either.
        package static func fallbackError(forRunLoopResult result: CFRunLoopRunResult) -> Error {
            result == .timedOut
                ? .timedOut
                : .executionFailed(
                    "PAC evaluation ended without a result (CFRunLoopRunInMode returned \(result.rawValue))"
                )
        }
    }
}

/// Bridges `withTaskCancellationHandler`'s `onCancel` (which can run before, during, or after
/// `evaluate(...)`'s `PACContinuationBox` exists, as `onCancel` fires synchronously and
/// immediately if the task is already cancelled by the time the handler is installed) to that
/// box, whichever of those turns out to be true.
private final class PACCancellationState: @unchecked Sendable {

    // MARK: - Private properties

    private let lock = Lock()
    private var box: PACContinuationBox?
    private var isCancelled = false

    // MARK: - Internal methods

    /// Registers `box` as the one to cancel, unless cancellation already happened, in which
    /// case it returns `true` and leaves `box` unregistered, since `evaluate(...)` is about to
    /// cancel it directly instead of ever starting its thread.
    func attach(_ box: PACContinuationBox) -> Bool {
        lock.withLock {
            guard !isCancelled else { return true }
            self.box = box
            return false
        }
    }

    func cancel() {
        let boxToCancel: PACContinuationBox? = lock.withLock {
            isCancelled = true
            return box
        }

        boxToCancel?.cancel()
    }
}

/// Owns exactly one `evaluate(...)` call's continuation, the run loop that pumps it, and the
/// `CFRunLoopSource` CFNetwork hands back: one instance per call, never shared, never reused.
private final class PACContinuationBox: @unchecked Sendable {

    // MARK: - Private properties

    private let lock = Lock()
    private var isResumed = false
    /// Set once `run(...)` starts, from whichever thread that happens to be, so `cancel()`
    /// (called from an arbitrary task's cancellation, on no particular thread) can stop it.
    private var runLoop: CFRunLoop?
    private let continuation: CheckedContinuation<Internals.Proxy?, Swift.Error>

    // MARK: - Inits

    init(_ continuation: CheckedContinuation<Internals.Proxy?, Swift.Error>) {
        self.continuation = continuation
    }

    // MARK: - Internal methods

    /// Runs entirely on the dedicated thread `PACEvaluator.evaluate(...)` spun up for it. It
    /// blocks that thread (and only that thread) until `resume(returning:)`/`resume(throwing:)`
    /// has been called exactly once, one way or another.
    func run(scriptURL: URL, targetURL: URL, timeout: Double) {
        let runLoop = CFRunLoopGetCurrent()

        let alreadyCancelled = lock.withLock {
            self.runLoop = runLoop
            return isResumed
        }

        // `cancel()` won by the time this thread got scheduled: never touch CFNetwork at all.
        guard !alreadyCancelled else { return }

        var context = CFStreamClientContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let source = CFNetworkExecuteProxyAutoConfigurationURL(
            scriptURL as CFURL,
            targetURL as CFURL,
            pacEvaluationCallback,
            &context
        )

        CFRunLoopAddSource(runLoop, source, .defaultMode)
        defer {
            // Invalidated, not only removed, so that the callback cannot arrive once this box is
            // gone. It does not stop the work: the fetch and the script run in CFNetwork's own
            // process, which has no public call to end an evaluation, and a script that loops keeps
            // running there after this returns. How often one is started is what
            // `Internals.PACProxyCache` bounds.
            CFRunLoopSourceInvalidate(source)
            CFRunLoopRemoveSource(runLoop, source, .defaultMode)
        }

        // `false`: only `CFRunLoopStop(_:)` (fired by `pacEvaluationCallback` below, the instant
        // the result is in) or `timeout` elapsing ends this, not merely the first source this
        // run loop happens to service, which need not be the PAC one.
        let result = CFRunLoopRunInMode(.defaultMode, timeout, false)

        // Unconditional, for every outcome rather than only `.timedOut`: this thread is about to
        // go away, and whatever the run loop returned, a continuation left unanswered suspends
        // `evaluate(...)`'s caller for good. `resume` is idempotent, so on the success path
        // (`.stopped`, where `pacEvaluationCallback` has already answered) this is a no-op.
        // See `fallbackError(forRunLoopResult:)`.
        resume(throwing: Internals.PACEvaluator.fallbackError(forRunLoopResult: result))
    }

    func resume(returning proxy: Internals.Proxy?) {
        lock.withLock {
            guard !isResumed else { return }
            isResumed = true
            continuation.resume(returning: proxy)
        }
    }

    func resume(throwing error: Swift.Error) {
        lock.withLock {
            guard !isResumed else { return }
            isResumed = true
            continuation.resume(throwing: error)
        }
    }

    /// Called from whatever task noticed the cancellation, on no particular thread. Stops the
    /// dedicated evaluation thread's run loop immediately (if it's already pumping one; if
    /// `run(...)` hasn't started yet, its own `alreadyCancelled` check catches this instead once
    /// it does) and resumes right away rather than leaving the caller suspended for the rest of
    /// `timeout`.
    func cancel() {
        let runLoopToStop: CFRunLoop? = lock.withLock {
            guard !isResumed else { return nil }
            isResumed = true
            continuation.resume(throwing: CancellationError())
            return runLoop
        }

        if let runLoopToStop {
            CFRunLoopStop(runLoopToStop)
        }
    }
}

/// `@convention(c)`, so it cannot capture anything: `info` (round-tripped through
/// `CFStreamClientContext` unretained, since the box already outlives the call by blocking its
/// own thread in `CFRunLoopRunInMode` for exactly this long) is how `PACContinuationBox.run(...)`
/// hands this its identity back.
private func pacEvaluationCallback(
    _ info: UnsafeMutableRawPointer,
    _ proxyList: CFArray,
    _ error: CFError?
) {
    defer { CFRunLoopStop(CFRunLoopGetCurrent()) }

    let box = Unmanaged<PACContinuationBox>.fromOpaque(info).takeUnretainedValue()

    if let error {
        let isPACFileError =
            CFErrorGetDomain(error) as String == kCFErrorDomainCFNetwork as String
            && CFErrorGetCode(error) == Int(CFNetworkErrors.cfErrorPACFileError.rawValue)

        box.resume(
            throwing: isPACFileError
                ? Internals.PACEvaluator.Error.pacFileError(String(describing: error))
                : Internals.PACEvaluator.Error.executionFailed(String(describing: error))
        )
    } else {
        let proxies = (proxyList as? [[String: Any]]) ?? []

        do {
            box.resume(returning: try Internals.SystemProxyResolver.scriptAnswer(in: proxies))
        } catch {
            box.resume(throwing: error)
        }
    }
}

#endif
