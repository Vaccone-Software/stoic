package struct Arrivals<Tag: Sendable, Reason: Sendable>: Sendable {
    private enum Status: Sendable {
        case onItsWay(Tag)
        case leftEarly(Reason)
    }

    private var statuses: [UInt64: Status] = [:]

    package private(set) var onTheirWayCount = 0

    package init() {}

    package var onTheirWay: some Sequence<(id: UInt64, tag: Tag)> {
        statuses.lazy.compactMap { id, status in
            guard case .onItsWay(let tag) = status else { return nil }
            return (id: id, tag: tag)
        }
    }

    package mutating func begin(_ id: UInt64, tag: Tag) {
        let previous = statuses.updateValue(.onItsWay(tag), forKey: id)
        precondition(previous == nil, "Arrivals: id \(id) began twice")
        onTheirWayCount += 1
    }

    @discardableResult
    package mutating func leave(_ id: UInt64, because reason: Reason) -> Tag? {
        guard case .onItsWay(let tag)? = statuses[id] else { return nil }
        statuses[id] = .leftEarly(reason)
        onTheirWayCount -= 1
        return tag
    }

    package mutating func arrive(_ id: UInt64) -> Reason? {
        guard case .leftEarly(let reason)? = remove(id) else { return nil }
        return reason
    }

    @discardableResult
    package mutating func forget(_ id: UInt64) -> Tag? {
        guard case .onItsWay(let tag)? = remove(id) else { return nil }
        return tag
    }

    private mutating func remove(_ id: UInt64) -> Status? {
        let status = statuses.removeValue(forKey: id)
        if case .onItsWay? = status { onTheirWayCount -= 1 }
        return status
    }
}

extension Arrivals where Tag == Void {
    package mutating func begin(_ id: UInt64) {
        begin(id, tag: ())
    }
}

extension Arrivals where Reason == Void {
    @discardableResult
    package mutating func leave(_ id: UInt64) -> Tag? {
        leave(id, because: ())
    }
}
