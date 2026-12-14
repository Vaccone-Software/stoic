#if os(macOS)
internal import Darwin

struct ProcessIdentity: Sendable, Hashable, CustomStringConvertible {
    let pid: Int32
    let started: Int64

    static func of(_ pid: Int32) -> ProcessIdentity? {
        guard pid > 0, let info = bsdInfo(pid) else { return nil }
        return ProcessIdentity(pid: pid, started: Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec))
    }

    static let own: ProcessIdentity = {
        guard let own = of(getpid()) else { preconditionFailure("StoicProcess: the kernel does not know this process") }
        return own
    }()

    var isAlive: Bool { ProcessIdentity.of(pid) == self }

    @discardableResult
    func signal(_ signal: Int32) -> Bool {
        guard isAlive else { return false }
        return kill(pid, signal) == 0
    }

    var description: String { "\(pid)@\(started)" }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard unsafe proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}

enum ProcessTable {
    static func descendants(of pid: Int32, limit: Int = 4096) -> [ProcessIdentity] {
        var found: [ProcessIdentity] = []
        var pending = children(of: pid)
        var seen = Set<Int32>()
        while let next = pending.popLast(), found.count < limit {
            guard seen.insert(next).inserted, let identity = ProcessIdentity.of(next) else { continue }
            found.append(identity)
            pending += children(of: next)
        }
        return found.reversed()
    }

    static func members(ofGroup group: Int32, startedSince since: Int64) -> [ProcessIdentity] {
        unsafe list(capacity: 1024) { buffer, size in unsafe proc_listpgrppids(group, buffer, size) }
            .compactMap(ProcessIdentity.of)
            .filter { $0.started >= since }
    }

    static func group(ledBy leader: ProcessIdentity) -> [ProcessIdentity] {
        if let holder = ProcessIdentity.of(leader.pid), holder != leader { return [] }
        return members(ofGroup: leader.pid, startedSince: leader.started)
    }

    private static func children(of pid: Int32) -> [Int32] {
        guard pid > 0 else { return [] }
        return unsafe list(capacity: 512) { buffer, size in unsafe proc_listchildpids(pid, buffer, size) }
    }

    private static func list(capacity: Int, _ call: (UnsafeMutableRawPointer, Int32) -> Int32) -> [Int32] {
        var pids = [Int32](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { raw in
            unsafe call(raw.baseAddress!, Int32(raw.count))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(min(Int(count), capacity))).filter { $0 > 0 }
    }
}
#endif
