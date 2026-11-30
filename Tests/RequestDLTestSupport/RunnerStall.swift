//
// See LICENSE for this package's licensing information.
//

// `Testing` is not there on every toolchain that builds this target, see `NonFatalWatchdogTrait.swift`.
#if canImport(Testing)
import Dispatch
import Testing

/// What a test does with a failure that a stalled runner can explain.
///
/// A test that gives a server a time to answer in, or a request a time to be made in, is run against
/// wall clock, and the clock goes on while the process is not running. On the CI jobs that run every
/// suite at once, tests that take milliseconds report minutes, so a budget of a few seconds can be
/// spent without the code under test having done anything wrong. ``PoolLagMonitor`` measures that:
/// how late the runner started the work it was handed in the last ``window`` seconds.
///
/// The rule is the one the watchdog reports use (see ``NonFatalWatchdogTrait``): if the runner was
/// more than ``threshold`` seconds late, what failed is a warning that says so, and otherwise it is
/// an error. It is for the failures that a stall alone can cause, an answer that came after its read
/// timeout or a setup that ran out of its budget. An assertion on what the code does (a state that
/// is reported, a request that is not sent, a timeout that does end the request) stays as strict as
/// it was.
package enum RunnerStall {

    /// How late work has to have started, at worst, for a failure to be put down to the runner.
    package static let threshold = 3.0

    /// How far back that lateness is looked for. Longer than the longest wait of a test that uses
    /// this, since the failure is seen after the stall that caused it.
    package static let window = 60.0

    /// Starts measuring, if nothing has. A test calls it before it waits for anything, so a stall
    /// that began before the failure was seen is on record: the monitor only knows what happened
    /// after it was started.
    package static func watch() {
        #if DEBUG
        PoolLagMonitor.shared.start()
        #endif
    }

    /// Runs `body`, which has to hold for the rest of the test to mean anything. If it throws an
    /// error that `isTheStall` accepts and the runner was stalled, a warning is recorded and the
    /// result is `nil`, so the caller ends the test there. Any other error, or the same one on a
    /// runner that was not stalled, is thrown as it is.
    ///
    /// - Parameters:
    ///   - premise: What `body` was to bring about, for the warning to say.
    ///   - isTheStall: Which errors a stall can cause. By default, any but a cancellation.
    ///   - slowAfter: How long `body` can take, in seconds, before it counts as stalled in itself. The
    ///     monitor sees how late work starts, and a machine that starts every step on time but runs
    ///     each of them a hundred times slower shows no lag there. Set it to a time that is an order
    ///     of magnitude over what `body` takes on an idle machine, and below the budget that `body`
    ///     can spend. Without it, only the monitor decides.
    package static func unlessStalled<Value>(
        _ premise: String,
        isTheStall: (any Error) -> Bool = { !($0 is CancellationError) },
        slowAfter: Double? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws -> Value
    ) async throws -> Value? {
        let start = DispatchTime.now().uptimeNanoseconds

        do {
            return try await body()
        } catch {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000

            guard isTheStall(error), let note = currentStall() ?? slowNote(elapsed: elapsed, after: slowAfter) else {
                throw error
            }

            Issue.record(
                Comment(rawValue: "\(premise) did not hold, and nothing was tested: \(error).\(note)"),
                severity: .warning,
                sourceLocation: sourceLocation
            )

            return nil
        }
    }

    /// Checks that something that has ended did so within `bound` seconds, for a test that only
    /// means "it did not hang". Past the bound it records a warning if the runner was stalled and an
    /// error if it was not.
    ///
    /// The bound is not what the code is held to: anything that matters about the outcome (how many
    /// attempts were made, which error came back) is asserted on its own, with no clock. Give the
    /// bound a wide margin, at least ten times what the work takes on an idle machine.
    package static func expect(
        _ elapsed: Double,
        isWithin bound: Double,
        _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard elapsed >= bound else {
            return
        }

        let message = "\(what) took \(Int(elapsed.rounded())) s, over the bound of \(Int(bound)) s."

        guard let note = currentStall() else {
            Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
            return
        }

        Issue.record(Comment(rawValue: message + note), severity: .warning, sourceLocation: sourceLocation)
    }

    #if DEBUG
    /// A warning when the runner was stalled for long enough to explain a failure, an error otherwise.
    package static func severity(under lag: PoolLagMonitor.Lag) -> Issue.Severity {
        isStalled(lag) ? .warning : .error
    }

    /// The sentence that says the runner was stalled, with a leading space, or nothing if it was not.
    package static func note(for lag: PoolLagMonitor.Lag) -> String {
        guard isStalled(lag), let source = lag.source else {
            return ""
        }

        return " This runner was stalled: its \(source.rawValue) was \(Int(lag.seconds.rounded())) s late."
    }

    private static func isStalled(_ lag: PoolLagMonitor.Lag) -> Bool {
        lag.source != nil && lag.seconds > threshold
    }
    #endif

    private static func slowNote(elapsed: Double, after limit: Double?) -> String? {
        guard let limit, elapsed > limit else {
            return nil
        }

        return " This runner was stalled: the step took \(Int(elapsed.rounded())) s, over \(Int(limit)) s."
    }

    /// The note of the current lag, or `nil` if the runner is not stalled.
    private static func currentStall() -> String? {
        #if DEBUG
        let lag = PoolLagMonitor.shared.worstLag(within: window)
        return isStalled(lag) ? note(for: lag) : nil
        #else
        return nil
        #endif
    }
}
#endif
