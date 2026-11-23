@testable import Stoic
import StoicTesting
import Testing

@Suite("pollUntil")
struct PollUntilTests {
    enum Failure: Error, Equatable { case unreadable }

    @Test(.failureMode("design/35", "the polled condition comes true partway"))
    func returnsAtTheFirstAskThatHolds() async {
        let time = TestBlockingClock()
        let asks = SendableBox(0)
        let held = await onAThread {
            pollUntil(timeout: .seconds(5), every: .milliseconds(50), clock: time.blockingClock) {
                asks.mutate { $0 += 1; return $0 >= 3 }
            }
        }
        #expect(held)
        #expect(asks.value == 3)
        #expect(time.pauses == [.milliseconds(50), .milliseconds(50)], "asked at 0, 50 and 100 ms; no pause after")
    }

    @Test(.failureMode("design/35", "the polled condition never comes true"))
    func asksAtEveryIntervalAndOnceMoreAtTheEnd() async {
        let time = TestBlockingClock()
        let asks = SendableBox(0)
        let held = await onAThread {
            pollUntil(timeout: .milliseconds(120), every: .milliseconds(50), clock: time.blockingClock) {
                asks.mutate { $0 += 1 }
                return false
            }
        }
        #expect(!held)
        #expect(asks.value == 4, "at 0, 50, 100 and 120 ms")
        #expect(time.pauses == [.milliseconds(50), .milliseconds(50), .milliseconds(20)], "never past the end")
        #expect(time.elapsed == .milliseconds(120))
    }

    @Test(.failureMode("design/35", "the polled condition throws"))
    func anErrorPassesThroughAndEndsTheWait() async {
        let time = TestBlockingClock()
        let asks = SendableBox(0)
        let outcome = await onAThread {
            Result { () throws(Failure) -> Bool in
                try pollUntil(timeout: .seconds(5), every: .milliseconds(50), clock: time.blockingClock) { () throws(Failure) -> Bool in
                    let ask = asks.mutate { $0 += 1; return $0 }
                    if ask == 2 { throw .unreadable }
                    return false
                }
            }
        }
        #expect(outcome == .failure(.unreadable))
        #expect(asks.value == 2)
    }

    @Test(.failureMode("design/35", "the task running pollUntil is cancelled"))
    func aCancelledTaskStopsAskingAndReturnsFalse() async {
        let time = TestBlockingClock()
        let asks = SendableBox(0)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return pollUntil(timeout: .seconds(5), every: .milliseconds(50), clock: time.blockingClock) {
                asks.mutate { $0 += 1 }
                return false
            }
        }
        task.cancel()
        #expect(await task.value == false)
        #expect(asks.value == 1)
        #expect(time.pauses.isEmpty)
    }

    @Test func theRealClockWaitsInRealTime() async {
        let clock = ContinuousClock()
        let start = clock.now
        let held = await onAThread {
            pollUntil(timeout: .milliseconds(60), every: .milliseconds(20)) { false }
        }
        #expect(!held)
        #expect(start.duration(to: clock.now) >= .milliseconds(60))
    }
}
