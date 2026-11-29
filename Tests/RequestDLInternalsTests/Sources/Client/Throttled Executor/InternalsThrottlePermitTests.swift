//
// See LICENSE for this package's licensing information.
//

import SwiftAsyncStream
import Testing

@testable import RequestDLInternals
@testable import RequestDLTestSupport

struct InternalsThrottlePermitTests {

    private final class Counter: @unchecked Sendable {

        private let lock = Lock()
        private var _value = 0

        var value: Int {
            lock.withLock { _value }
        }

        func increment() {
            lock.withLock { _value += 1 }
        }
    }

    @Test
    func give_givesTheSlotBackOnce() {
        // Given
        let counter = Counter()
        let permit = Internals.ThrottlePermit { counter.increment() }

        // When
        permit.give()
        permit.give()

        // Then
        #expect(counter.value == 1)
    }

    /// A request whose event loop was shut down is never told it is over: what is left of it is
    /// dropped, and the slot has to go with it.
    @Test
    func aPermitThatIsDropped_givesTheSlotBack() {
        // Given
        let counter = Counter()
        var permit: Internals.ThrottlePermit? = Internals.ThrottlePermit { counter.increment() }

        // When
        permit = nil
        _ = permit

        // Then
        #expect(counter.value == 1)
    }

    @Test
    func aPermitThatWasGivenBack_doesNotGiveTheSlotBackAgainWhenItIsDropped() {
        // Given
        let counter = Counter()
        var permit: Internals.ThrottlePermit? = Internals.ThrottlePermit { counter.increment() }

        // When
        permit?.give()
        permit = nil
        _ = permit

        // Then
        #expect(counter.value == 1)
    }

    /// The slot of a session that has a limit of one is what the next request waits for: dropping
    /// the permit of the one that never finished lets it go on.
    @Test
    func aDroppedPermit_letsTheNextRequestOfALimitedSessionIn() async throws {
        // Given
        let throttle = Internals.ThrottledExecutor(maximumConcurrentConnections: 1)
        var permit: Internals.ThrottlePermit? = Internals.ThrottlePermit(try await throttle.acquire())

        // When
        permit = nil
        _ = permit

        // Then: this would wait for ever with the slot still taken.
        let release = try await throttle.acquire()
        release()
    }
}
