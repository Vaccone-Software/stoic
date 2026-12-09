import Foundation
@testable import Stoic
import StoicTesting
import Testing

@Suite("RevocableLock")
struct RevocableLockTests {
    enum Failure: Error, Equatable { case boom }

    /// Holds a waiter between deciding to wait and queueing, for a second of
    /// the ambient clock.
    struct StallArrival: FaultPolicy {
        func action(at site: String) -> FaultAction {
            site == "lease.arriving" ? .delay(.seconds(1)) : .proceed
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFreeLockIsTakenAtOnceAndSaysWhoHoldsIt() async throws {
        let liveness = TestClock()
        let lock = RevocableLock(label: "gpu", livenessClock: liveness.erased)
        #expect(lock.holding == nil)
        let lease = try await lock.acquire(as: "ear")
        #expect(lock.holds(lease))
        await liveness.advance(by: .seconds(3))
        #expect(lock.holding?.holder == "ear")
        #expect(lock.holding?.heldFor == .seconds(3))
        #expect(lock.description.contains("held by ear"))
        lock.release(lease)
        #expect(lock.holding == nil)
        #expect(!lock.holds(lease))
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "async and blocking lease waiters queue together"))
    func asyncAndBlockingWaitersShareOneLine() async throws {
        let lock = RevocableLock(label: "fifo")
        let order = OrderLog()
        let first = try await lock.acquire(as: "holder")
        let a = Task { try await lock.withLease(as: "a") { _ in order.append("a") } }
        #expect(await eventually { lock.waiterCount == 1 })
        let b = Task {
            await onAThread {
                Result { () throws(Rejection) -> Void in
                    let lease = try lock.acquireBlocking(as: "b", timeout: .seconds(30))
                    order.append("b")
                    lock.release(lease)
                }
            }
        }
        #expect(await eventually { lock.waiterCount == 2 })
        let c = Task { try await lock.withLease(as: "c") { _ in order.append("c") } }
        #expect(await eventually { lock.waiterCount == 3 })
        lock.release(first)
        try await a.value
        try await b.value.get()
        try await c.value
        #expect(order.values == ["a", "b", "c"])
        #expect(lock.holding == nil)
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a lease holder is stuck and its supervisor revokes it"),
          .failureMode("design/03", "a revoked lease holder releases late"))
    func aRevokedHolderGivesWayAtOnceAndItsLateReleaseDoesNothing() async throws {
        let events = RecordingInstrumentation()
        try await withAmbient({ $0.instrumentation = events }) { () async throws in
            let lock = RevocableLock(label: "gpu")
            let stuck = try await lock.acquire(as: "editor")
            let next = Task { try await lock.acquire(as: "ear") }
            #expect(await eventually { lock.waiterCount == 1 })

            #expect(lock.revoke(stuck, because: "generation abandoned"))
            let ears = try await next.value
            #expect(lock.holds(ears))
            #expect(!lock.holds(stuck))
            #expect(!lock.revoke(stuck, because: "again"), "it no longer holds")
            let revoked = events.events(named: "lease.revoked")
            #expect(revoked.count == 1)
            #expect(revoked.first?.fields.contains { $0.description == "next=ear" } == true)

            lock.release(stuck)   // the stuck holder, finally
            #expect(lock.holds(ears), "a late release never frees the lock from its new holder")
            let stale = events.events(named: "lease.stale_release")
            #expect(stale.count == 1)
            #expect(stale.first?.fields.contains { $0.description == "revoked=true" } == true)
            lock.release(ears)
            #expect(lock.holding == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "revoked lease holders never release"))
    func revokedHoldersThatNeverReleaseAreNotKeptForEver() async throws {
        let events = RecordingInstrumentation()
        try await withAmbient({ $0.instrumentation = events }) { () async throws in
            let lock = RevocableLock(label: "gpu")
            var stuck: [RevocableLock.Lease] = []
            for index in 0..<1_000 {
                let lease = try await lock.acquire(as: "stuck \(index)")
                #expect(lock.revoke(lease, because: "abandoned"))
                stuck.append(lease)
            }
            #expect(lock.revocationsRemembered == 64)

            lock.release(stuck[0])      // the first of them, finally
            lock.release(stuck[999])    // and the latest
            let stale = events.events(named: "lease.stale_release")
            #expect(stale.count == 2)
            #expect(stale.allSatisfy { $0.fields.contains { $0.description == "revoked=true" } })
            #expect(stale.allSatisfy { $0.level == .notice })
            #expect(lock.revocationsRemembered == 63)
            #expect(lock.holding == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a lease is released twice"))
    func aSecondReleaseDoesNothing() async throws {
        let events = RecordingInstrumentation()
        try await withAmbient({ $0.instrumentation = events }) { () async throws in
            let lock = RevocableLock(label: "twice")
            let first = try await lock.acquire(as: "one")
            lock.release(first)
            let second = try await lock.acquire(as: "two")
            lock.release(first)
            #expect(lock.holds(second))
            #expect(events.events(named: "lease.stale_release").first?.fields.contains { $0.description == "revoked=false" } == true)
            lock.release(second)
        }
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a lease waiter is cancelled while queued"))
    func aCancelledWaiterNeverHoldsTheLease() async throws {
        let events = RecordingInstrumentation()
        try await withAmbient({ $0.instrumentation = events }) { () async throws in
            let lock = RevocableLock(label: "cancel")
            let holder = try await lock.acquire(as: "holder")
            let waiter = Task { try await lock.acquire(as: "waiter") }
            #expect(await eventually { lock.waiterCount == 1 })
            waiter.cancel()
            let result = await waiter.result
            guard case .failure(let error) = result, let rejection = error as? Rejection else {
                Issue.record("expected a rejection")
                return
            }
            #expect(rejection.isCancellation)
            #expect(lock.waiterCount == 0)
            lock.release(holder)
            #expect(lock.holding == nil, "nobody is handed the lock")
            #expect(events.events(named: "lease.rejected").count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a lease waiter's timeout passes while queued"))
    func aWaiterWhoseTimeoutPassesLeaves() async throws {
        let clock = TestClock()
        let lock = RevocableLock(label: "timeout")
        let holder = try await lock.acquire(as: "holder")
        let waiter = Task {
            try await withAmbient({ $0.clock = clock.erased }) { () async throws(Rejection) -> RevocableLock.Lease in
                try await lock.acquire(as: "waiter", timeout: .seconds(1))
            }
        }
        await clock.waitForSleepers(count: 1)
        let behind = Task { try await lock.acquire(as: "behind") }
        #expect(await eventually { lock.waiterCount == 2 })
        await clock.advance(by: .seconds(1))
        let result = await waiter.result
        guard case .failure(let error) = result, let rejection = error as? Rejection else {
            Issue.record("expected a rejection")
            return
        }
        #expect(rejection.reason == .deadlineExceeded)
        lock.release(holder)
        let next = try await behind.value
        #expect(next.holder == "behind")
        lock.release(next)
    }

    @Test(.stoic(seed: 351), .timeLimit(.minutes(1)), .failureMode("design/03", "a lease frees while a waiter is on its way to the queue"))
    func aNewcomerNeverOvertakesAWaiterOnItsWay() async throws {
        let lock = RevocableLock(label: "arriving")
        let clock = TestClock()
        let order = OrderLog()
        let holder = try await lock.acquire(as: "holder")
        FaultPoint.install()
        defer { FaultPoint.uninstall() }
        let first = Task {
            try await withAmbient({ $0.clock = clock.erased; $0.faultPolicy = StallArrival() }) { () async throws(PolicyError<Never>) in
                try await lock.withLease(as: "first") { _ in order.append("first") }
            }
        }
        await clock.waitForSleepers(count: 1)   // found the lock held, not queued yet
        #expect(lock.waiterCount == 1, "on its way counts as waiting")
        lock.release(holder)
        #expect(lock.holding == nil, "kept for the waiter on its way")
        let second = Task { try await lock.withLease(as: "second") { _ in order.append("second") } }
        #expect(await eventually { lock.waiterCount == 2 })
        #expect(order.values.isEmpty)
        await clock.advance(by: .seconds(1))
        try await first.value
        try await second.value
        #expect(order.values == ["first", "second"])
        #expect(lock.holding == nil)
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/03", "a blocking lease waiter's timeout passes"))
    func aBlockingWaiterOutOfTimeLeavesTheLine() async throws {
        let events = RecordingInstrumentation()
        let lock = RevocableLock(label: "blocking")
        let time = TestBlockingClock()
        let holder = try await lock.acquire(as: "holder")
        let outcome = await onAThread {
            withAmbient({ $0.instrumentation = events }) {
                Result { () throws(Rejection) -> RevocableLock.Lease in
                    try lock.acquireBlocking(as: "ear", timeout: .seconds(2), clock: time.blockingClock)
                }
            }
        }
        guard case .failure(let rejection) = outcome else {
            Issue.record("expected the wait to run out")
            return
        }
        #expect(rejection.reason == .deadlineExceeded)
        #expect(time.elapsed == .seconds(2))
        #expect(lock.waiterCount == 0)
        #expect(events.events(named: "lease.rejected").count == 1)
        lock.release(holder)
        #expect(lock.holding == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aBlockingWaiterIsHandedTheLockWhenItFrees() async throws {
        let lock = RevocableLock(label: "handed")
        let holder = try await lock.acquire(as: "holder")
        let waiter = Task {
            await onAThread {
                Result { () throws(Rejection) -> RevocableLock.Lease in
                    try lock.acquireBlocking(as: "ear", timeout: .seconds(30))
                }
            }
        }
        #expect(await eventually { lock.waiterCount == 1 })
        lock.release(holder)
        let lease = try await waiter.value.get()
        #expect(lease.holder == "ear")
        #expect(lock.holds(lease))
        lock.release(lease)
    }

    @Test(.timeLimit(.minutes(1)), .failureMode("design/35", "a blocking call is made from a task already cancelled"))
    func aCancelledTaskDoesNotTakeEvenAFreeLock() async {
        let lock = RevocableLock(label: "cancelled")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return Result { () throws(Rejection) in try lock.acquireBlocking(as: "late", timeout: .seconds(5)) }
        }
        task.cancel()
        guard case .failure(let rejection) = await task.value else {
            Issue.record("expected a refusal")
            return
        }
        #expect(rejection.isCancellation)
        #expect(lock.holding == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func withLeaseReleasesHoweverTheBodyEnds() async throws {
        let lock = RevocableLock(label: "scoped")
        await #expect(throws: PolicyError<Failure>.self) {
            try await lock.withLease(as: "fails") { _ throws(Failure) in throw .boom }
        }
        #expect(lock.holding == nil)
        let value = try await lock.withLease(as: "returns") { lease in
            #expect(lock.holds(lease))
            return 5
        }
        #expect(value == 5)
        #expect(lock.holding == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTimeoutOfZeroTakesOnlyAFreeLock() async throws {
        let lock = RevocableLock(label: "try")
        let lease = try await lock.acquire(as: "first", timeout: .zero)
        do throws(Rejection) {
            _ = try await lock.acquire(as: "second", timeout: .zero)
            Issue.record("the lock was held")
        } catch {
            #expect(error.reason == .deadlineExceeded)
        }
        #expect(lock.waiterCount == 0)
        lock.release(lease)
    }

    /// The wait is counted from arrival, so a waiter slow to reach the queue
    /// has not been given longer, and lets those behind it through.
    @Test(.stoic(seed: 352), .timeLimit(.minutes(1)))
    func aTimeoutThatPassesOnTheWayToTheQueueLetsTheOthersThrough() async throws {
        let lock = RevocableLock(label: "late")
        let clock = TestClock()
        let holder = try await lock.acquire(as: "holder")
        FaultPoint.install()
        defer { FaultPoint.uninstall() }
        let first = Task {
            try await withAmbient({ $0.clock = clock.erased; $0.faultPolicy = StallArrival() }) { () async throws(Rejection) in
                try await lock.acquire(as: "first", timeout: .milliseconds(500))
            }
        }
        await clock.waitForSleepers(count: 1)
        let second = Task { try await lock.acquire(as: "second") }
        #expect(await eventually { lock.waiterCount == 2 })
        lock.release(holder)
        #expect(lock.holding == nil)
        await clock.advance(by: .seconds(1))
        #expect(lock.holds(try await second.value))
        await #expect(throws: Rejection(.deadlineExceeded, label: "late")) { try await first.value }
    }

    /// A waiter cancelled by an enclosing deadline reports the deadline.
    @Test(.timeLimit(.minutes(1)))
    func anEnclosingDeadlinesCancellationIsADeadline() async throws {
        let lock = RevocableLock(label: "enclosing")
        let clock = TestClock()
        _ = try await lock.acquire(as: "holder")
        let waiter = Task {
            try await withTimeout(.seconds(1), clock: clock.erased) { try await lock.acquire(as: "waiter") }
        }
        #expect(await eventually { lock.waiterCount == 1 })
        await clock.waitForSleepers(count: 1)
        await clock.advance(by: .seconds(1))
        await #expect(throws: Rejection(.deadlineExceeded, label: "enclosing")) { try await waiter.value }
    }

    /// The incident this exists for, scoped: abandoned work keeps running
    /// inside `withLease`, its supervisor takes the lock back, and the late
    /// end of the body frees nothing.
    @Test(.timeLimit(.minutes(1)))
    func aBodyThatOutlivesItsLeaseFreesNothing() async throws {
        let events = RecordingInstrumentation()
        let lock = RevocableLock(label: "gpu")
        let stuck = TestGate()
        let saw = SendableBox<Bool?>(nil)
        let generation = Task {
            try await withAmbient({ $0.instrumentation = events }) { () async throws(PolicyError<Never>) in
                try await lock.withLease(as: "editor") { lease in
                    await stuck.wait()   // ignores cancellation
                    saw.mutate { $0 = lock.holds(lease) }
                }
            }
        }
        #expect(await eventually { lock.holding?.holder == "editor" })
        let holding = try #require(lock.holding)
        lock.revoke(holding.lease, because: "generation abandoned at its deadline")
        let ear = try await lock.acquire(as: "ear", timeout: .zero)
        stuck.open()
        try await generation.value
        #expect(saw.value == false, "the late body can ask before it commits")
        #expect(lock.holds(ear))
        #expect(events.events(named: "lease.stale_release").count == 1)
        lock.release(ear)
    }

    #if DEBUG
    @Test func aHolderAskingAgainIsReported() async throws {
        let events = RecordingInstrumentation()
        let lock = RevocableLock(label: "reentrant")
        try await withTestAmbient(clock: ImmediateClock(), events: events) { () async throws in
            try await lock.withLease(as: "outer") { _ in
                _ = try? await lock.acquire(as: "inner", timeout: .zero)
            }
        }
        #expect(events.names == ["lease.reentrant", "lease.rejected"])
    }
    #endif
}

/// `RevocableLock` against a reference model: async and blocking waiters in
/// one line, random cancellations, timeouts, releases, revocations and stale
/// releases, compared at every step.
@Suite("RevocableLock: reference model")
struct RevocableLockModelTests {
    struct Model {
        var holder: Int?
        var queue: [Int] = []

        mutating func arrive(_ id: Int) {
            if holder == nil { holder = id } else { queue.append(id) }
        }

        /// A release and a revocation do the same to the line.
        mutating func free() {
            holder = queue.isEmpty ? nil : queue.removeFirst()
        }

        mutating func leave(_ id: Int) { queue.removeAll { $0 == id } }
    }

    struct Client {
        let task: Task<Void, Never>
        let outcome: SendableBox<Result<RevocableLock.Lease, Rejection>?>
        let blocking: Bool
        let expires: Duration?
    }

    @Test(.stoic(seed: 353), .timeLimit(.minutes(1)), arguments: Array(0..<8))
    func randomOperationsMatchTheReferenceModel(round: Int) async {
        var generator = Ambient.current.random.generator(discriminator: UInt64(round))
        let lock = RevocableLock(label: "model-\(round)")
        let clock = TestClock()
        // The blocked threads' time, moved with the clock; a pause costs a
        // real half millisecond, so the thread looks again soon.
        let threadTime = TestBlockingClock()
        let blockingClock = BlockingClock(now: { threadTime.elapsed }, pause: { _ in usleep(500) })
        var model = Model()
        var clients: [Client] = []
        var past: [RevocableLock.Lease] = []
        var now = Duration.zero
        var trace: [String] = []

        func lease(of id: Int) -> RevocableLock.Lease? { try? clients[id].outcome.value?.get() }
        func settle() async -> Bool {
            let settled = await eventually {
                lock.waiterCount == model.queue.count
                    && lock.holding?.holder == model.holder.map(String.init)
                    && model.holder.map { lease(of: $0) != nil } ?? true
            }
            if !settled {
                Issue.record("round \(round): \(lock) is not holder \(String(describing: model.holder)) queue \(model.queue); \(trace.joined(separator: ", "))")
            }
            return settled
        }

        for _ in 0..<(60 * testScale) {
            switch Int.random(in: 0..<12, using: &generator) {
            case 0..<5:
                let id = clients.count
                let outcome = SendableBox<Result<RevocableLock.Lease, Rejection>?>(nil)
                let blocking = Bool.random(using: &generator)
                let timeout: Duration? = blocking || Bool.random(using: &generator)
                    ? .seconds(Int.random(in: 1...20, using: &generator)) : nil
                trace.append("\(blocking ? "block" : "arrive") \(id)\(timeout.map { " for \($0)" } ?? "")")
                let task = Task {
                    let result: Result<RevocableLock.Lease, Rejection>
                    if blocking {
                        result = await onAThread {
                            Result { () throws(Rejection) in
                                try lock.acquireBlocking(as: "\(id)", timeout: timeout!, clock: blockingClock)
                            }
                        }
                    } else {
                        do throws(Rejection) {
                            result = .success(try await withAmbient({ $0.clock = clock.erased }) { () async throws(Rejection) in
                                try await lock.acquire(as: "\(id)", timeout: timeout)
                            })
                        } catch { result = .failure(error) }
                    }
                    outcome.mutate { $0 = result }
                }
                clients.append(Client(task: task, outcome: outcome, blocking: blocking, expires: timeout.map { now + $0 }))
                model.arrive(id)
                // An async waiter counts as waiting from arrival: its timer
                // must be asleep before the clock moves.
                if !blocking, timeout != nil, model.queue.contains(id) {
                    let timers = model.queue.filter { !clients[$0].blocking && clients[$0].expires != nil }.count
                    await clock.waitForSleepers(count: timers)
                }
            case 5..<7:
                guard let id = model.holder, let lease = lease(of: id) else { continue }
                trace.append("release \(id)")
                lock.release(lease)
                past.append(lease)
                model.free()
            case 7:
                guard let id = model.holder, let lease = lease(of: id) else { continue }
                trace.append("revoke \(id)")
                #expect(lock.revoke(lease, because: "model"))
                past.append(lease)
                model.free()
            case 8:
                guard let lease = past.randomElement(using: &generator) else { continue }
                trace.append("stale \(lease)")
                lock.release(lease)
                #expect(!lock.revoke(lease, because: "stale"))
                #expect(!lock.holds(lease))
            case 9:
                guard let id = model.queue.filter({ !clients[$0].blocking }).randomElement(using: &generator) else { continue }
                trace.append("cancel \(id)")
                clients[id].task.cancel()
                model.leave(id)
            default:
                let step = Duration.seconds(Int.random(in: 1...6, using: &generator))
                now += step
                trace.append("advance to \(now)")
                threadTime.advance(by: step)
                await clock.advance(by: step)
                for id in model.queue where clients[id].expires.map({ $0 <= now }) ?? false { model.leave(id) }
            }
            guard await settle() else { break }
        }
        // Whoever is left is served in turn; nothing is left behind.
        while let id = model.holder, let lease = lease(of: id) {
            lock.release(lease)
            model.free()
            guard await settle() else { break }
        }
        for client in clients { client.task.cancel(); threadTime.advance(by: .seconds(60)) }
        for client in clients { await client.task.value }
        #expect(lock.waiterCount == 0)
        #expect(lock.holding == nil)
    }

    /// No settling: tasks and threads, cancellations and revocations race.
    /// At most one lease holds at any moment, and no wake-up is lost.
    @Test(.timeLimit(.minutes(1)), arguments: Array(0..<4))
    func tasksAndThreadsRacingNeverLoseAWakeUp(round: Int) async {
        let lock = RevocableLock(label: "chaos-\(round)")
        let served = SendableBox(0)
        let inside = SendableBox((now: 0, peak: 0))
        @Sendable func hold() {
            inside.mutate { $0.now += 1; $0.peak = max($0.peak, $0.now) }
            inside.mutate { $0.now -= 1 }
            served.mutate { $0 += 1 }
        }
        var tasks: [Task<Void, Never>] = []
        for index in 0..<120 {
            if index % 4 == 0 {
                tasks.append(Task {
                    await onAThread {
                        guard let lease = try? lock.acquireBlocking(as: "thread", timeout: .seconds(40)) else { return }
                        hold()
                        lock.release(lease)
                    }
                })
            } else {
                tasks.append(Task {
                    _ = try? await lock.withLease(as: "task", timeout: .seconds(40)) { _ in
                        hold()
                        await Task.yield()
                    }
                })
                if index % 7 == 0 { tasks.last?.cancel() }
            }
        }
        for task in tasks { await task.value }
        #expect(inside.value.peak == 1)
        let cancelled = (0..<120).filter { $0 % 4 != 0 && $0 % 7 == 0 }.count
        #expect(served.value >= 120 - cancelled)
        #expect(lock.holding == nil)
        #expect(lock.waiterCount == 0)
    }
}
