//
// See LICENSE for this package's licensing information.
//

#if canImport(NIOCore)

import Dispatch

/// A point a ``ScriptedServer`` answer waits at until the test lets it go on, so what a test does is
/// ordered by what it saw happen and not by how long something took.
///
/// The wait has a limit only so a test that fails does not hang the process. It is long enough for a
/// runner that is stalled for minutes: a gate that gave up early would let the answer out before the
/// test had done what it was waiting for, and what follows would be tested against the wrong state.
final class ServerGate: @unchecked Sendable {

    private let semaphore = DispatchSemaphore(value: 0)

    /// Lets the one that waits go on.
    func open() {
        semaphore.signal()
    }

    /// Called from the answer of the server: it must not be called on any other thread of a test.
    func wait() {
        _ = semaphore.wait(timeout: .now() + 240)
    }
}

#endif
