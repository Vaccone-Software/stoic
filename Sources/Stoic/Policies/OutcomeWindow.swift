struct OutcomeWindow: Sendable {
    static let bucketCount = 10

    struct Totals: Sendable, Equatable {
        var calls = 0
        var failures = 0
        var slowCalls = 0

        func failureRate(atLeast partsPerMillion: Int) -> Bool {
            calls > 0 && Int128(failures) * 1_000_000 >= Int128(partsPerMillion) * Int128(calls)
        }

        func slowCallRate(atLeast partsPerMillion: Int) -> Bool {
            calls > 0 && Int128(slowCalls) * 1_000_000 >= Int128(partsPerMillion) * Int128(calls)
        }

        var failureRate: Double { calls == 0 ? 0 : Double(failures) / Double(calls) }
        var slowCallRate: Double { calls == 0 ? 0 : Double(slowCalls) / Double(calls) }
    }

    private struct Bucket: Sendable {
        var epoch: Int?
        var totals = Totals()
    }

    private enum Kind: Sendable {
        case calls(capacity: Int)
        case time(bucketWidth: Int128)
    }

    private let kind: Kind
    private var outcomes: [UInt8] = []
    private var next = 0
    private var ringTotals = Totals()
    private var buckets: [Bucket] = []

    init(lastCalls capacity: Int) {
        precondition(capacity >= 1)
        kind = .calls(capacity: capacity)
    }

    init(lastSpan span: Duration) {
        let width = span.attoseconds / Int128(Self.bucketCount)
        precondition(width >= 1, "a time window needs a span of at least ten attoseconds")
        kind = .time(bucketWidth: width)
        buckets = Array(repeating: Bucket(), count: Self.bucketCount)
    }

    mutating func clear() {
        switch kind {
        case .calls:
            outcomes.removeAll(keepingCapacity: true)
            next = 0
            ringTotals = Totals()
        case .time:
            for index in buckets.indices { buckets[index] = Bucket() }
        }
    }

    mutating func record(failed: Bool, slow: Bool, at now: AnyClock.Instant) {
        switch kind {
        case .calls(let capacity):
            let packed: UInt8 = (failed ? 1 : 0) | (slow ? 2 : 0)
            if outcomes.count < capacity {
                outcomes.append(packed)
            } else {
                let evicted = outcomes[next]
                ringTotals.calls -= 1
                if evicted & 1 != 0 { ringTotals.failures -= 1 }
                if evicted & 2 != 0 { ringTotals.slowCalls -= 1 }
                outcomes[next] = packed
            }
            next = (next + 1) % capacity
            ringTotals.calls += 1
            if failed { ringTotals.failures += 1 }
            if slow { ringTotals.slowCalls += 1 }
        case .time(let width):
            let epoch = Self.epoch(of: now, width: width)
            let slot = Self.slot(of: epoch, count: buckets.count)
            if let existing = buckets[slot].epoch, existing > epoch {
                return
            }
            if buckets[slot].epoch != epoch {
                buckets[slot] = Bucket(epoch: epoch)
            }
            buckets[slot].totals.calls += 1
            if failed { buckets[slot].totals.failures += 1 }
            if slow { buckets[slot].totals.slowCalls += 1 }
        }
    }

    func totals(at now: AnyClock.Instant) -> Totals {
        switch kind {
        case .calls:
            return ringTotals
        case .time(let width):
            let epoch = Self.epoch(of: now, width: width)
            var total = Totals()
            for bucket in buckets {
                guard let bucketEpoch = bucket.epoch, bucketEpoch > epoch - buckets.count, bucketEpoch <= epoch else { continue }
                total.calls += bucket.totals.calls
                total.failures += bucket.totals.failures
                total.slowCalls += bucket.totals.slowCalls
            }
            return total
        }
    }

    private static func epoch(of instant: AnyClock.Instant, width: Int128) -> Int {
        Int(clamping: instant.offset.attoseconds / width)
    }

    private static func slot(of epoch: Int, count: Int) -> Int {
        ((epoch % count) + count) % count
    }
}
