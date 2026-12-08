import Foundation
@testable import Stoic
import Testing

@Suite("Doorbell")
struct DoorbellTests {
    /// Whichever of two concurrent waits comes second traps; the timer only
    /// bounds the child if neither does.
    @Test func aSecondConcurrentWaitIsAProgrammingError() async {
        await #expect(processExitsWith: .failure) {
            let bell = Doorbell()
            let clock = AnyClock.continuous
            let bound = clock.now.advanced(by: .seconds(10))
            async let first: Void = bell.wait(until: bound, clock: clock)
            async let second: Void = bell.wait(until: bound, clock: clock)
            do {
                _ = try await (first, second)
            } catch {}
            exit(0)
        }
    }
}
