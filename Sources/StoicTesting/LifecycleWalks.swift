public import Stoic

private enum WalkStep {
    case event(Int)
    case wait
}

public func randomWalks<L: Lifecycle>(
    _ lifecycle: L.Type,
    from initial: L.State,
    by: L.Principal,
    events: [L.Event],
    walks: Int = 1_000,
    length: Int = 40,
    seed: UInt64 = 0,
    invariant: (L.State, [L.Entry]) -> String?
) -> InvariantViolation<L.State, L.Event>? {
    precondition(!events.isEmpty, "random walks need at least one event")
    var generator = RandomSource.seeded(seed).generator()
    let start = Moment(sinceEpoch: .seconds(1_767_225_600))
    let key = IdempotencyKey(rawValue: "random-walk-\(seed)")

    func run(_ choices: [WalkStep]) -> (violation: InvariantViolation<L.State, L.Event>?, steps: [WalkStep]) {
        var record = L.Record.new(in: initial, by: by, because: "a random walk", at: start, key: key)
        var now = start
        var entries: [L.Entry] = []
        var happened: [L.Event] = []
        var taken: [WalkStep] = []
        func violation(_ message: String, in state: L.State) -> InvariantViolation<L.State, L.Event> {
            InvariantViolation(events: happened, state: state, message: message)
        }
        for choice in choices {
            taken.append(choice)
            let change: L.Change?
            do throws(L.Refusal) {
                switch choice {
                case .event(let index):
                    happened.append(events[index])
                    change = try record.applying(events[index], by: by, because: "a random walk", at: now)
                case .wait:
                    let reading = record.read(at: now)
                    guard let due = reading.nextDue, due > now else { continue }
                    now = due
                    change = try record.settling(at: now)
                    if change == nil, let event = record.read(at: now).refusedTimeout {
                        return (violation("the state's own timeout (\(event)) does not move it", in: record.written.state), taken)
                    }
                    happened.append(contentsOf: change?.entries.map(\.event) ?? [])
                }
            } catch {
                switch error {
                case .refused, .ignored:
                    change = nil
                case .invalid(let state, _, let reason):
                    return (violation("invalid transition: \(reason)", in: state), taken)
                case .chainTooLong(let state, let steps):
                    return (violation("timed steps stopped at their cap of \(steps)", in: state), taken)
                case .newerDefinition(let written, let current):
                    return (violation("written by version \(written), read by \(current)", in: record.state(at: now)), taken)
                }
            }
            if let change {
                if let event = change.refusedTimeout {
                    return (violation("the state's own timeout (\(event)) does not move it", in: change.record.written.state), taken)
                }
                record = change.record
                entries.append(contentsOf: change.entries)
            }
            let state = record.state(at: now)
            if let message = invariant(state, entries) {
                return (violation(message, in: state), taken)
            }
        }
        return (nil, taken)
    }

    for _ in 0..<walks {
        let choices = (0..<length).map { _ -> WalkStep in
            let pick = Int.random(in: 0...events.count, using: &generator)
            return pick == events.count ? .wait : .event(pick)
        }
        let first = run(choices)
        guard var best = first.violation else { continue }
        var steps = first.steps
        var improved = true
        while improved {
            improved = false
            for index in steps.indices {
                var candidate = steps
                candidate.remove(at: index)
                let attempt = run(candidate)
                if let smaller = attempt.violation, attempt.steps.count < steps.count {
                    best = smaller
                    steps = attempt.steps
                    improved = true
                    break
                }
            }
        }
        return best
    }
    return nil
}
