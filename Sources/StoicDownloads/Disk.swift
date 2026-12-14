#if STOIC_CRYPTO
internal import StoicStore

enum Paths {
    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "." }
        if slash == path.startIndex { return "/" }
        return String(path[..<slash])
    }

    static func name(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func join(_ directory: String, _ name: String) -> String {
        if directory == "." { return name }
        return directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}

struct Disk: Sendable {
    let fileSystem: any FileSystem

    private func run<Value>(_ body: () throws(StoreError) -> Value) throws(Stop) -> Value {
        do throws(StoreError) {
            return try body()
        } catch {
            throw Stop(error)
        }
    }

    func open(_ path: String, _ mode: OpenMode) throws(Stop) -> OpenFile {
        try run { () throws(StoreError) in try fileSystem.open(path, mode: mode) }
    }

    func read(_ file: OpenFile, at offset: Int, count: Int) throws(Stop) -> [UInt8] {
        try run { () throws(StoreError) in try fileSystem.read(file, at: offset, count: count) }
    }

    func write(_ file: OpenFile, _ bytes: [UInt8], at offset: Int) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.write(file, bytes, at: offset) }
    }

    func size(of file: OpenFile) throws(Stop) -> Int {
        try run { () throws(StoreError) in try fileSystem.size(of: file) }
    }

    func truncate(_ file: OpenFile, to size: Int) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.truncate(file, to: size) }
    }

    func fullSync(_ file: OpenFile) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.fullSync(file) }
    }

    func hash(
        _ file: OpenFile, count: Int, into hasher: inout ContentHasher, progress: (Int) -> Void
    ) async throws(Stop) -> Bool {
        var position = 0
        var blocks = 0
        while position < count {
            if Task.isCancelled { throw Stop.cancellation }
            let block = try read(file, at: position, count: min(1 << 20, count - position))
            guard !block.isEmpty else { return false }
            hasher.update(block)
            position += block.count
            blocks += 1
            progress(position)
            if blocks % 16 == 0 { await Task.yield() }
        }
        return true
    }

    func close(_ file: OpenFile) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.close(file) }
    }

    func close(_ file: OpenFile, after failure: Stop?) throws(Stop) {
        do throws(Stop) {
            try close(file)
        } catch {
            throw failure ?? error
        }
        if let failure { throw failure }
    }

    func size(ofFileAt path: String) throws(Stop) -> Int? {
        guard try exists(path) else { return nil }
        let file = try open(path, .read)
        var size = 0
        var failure: Stop?
        do throws(Stop) {
            size = try self.size(of: file)
        } catch {
            failure = error
        }
        try close(file, after: failure)
        return size
    }

    func setPermissions(_ file: OpenFile, to mode: UInt16) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.setPermissions(file, to: mode) }
    }

    func exists(_ path: String) throws(Stop) -> Bool {
        try run { () throws(StoreError) in try fileSystem.exists(path) }
    }

    func rename(from source: String, to destination: String) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.rename(from: source, to: destination) }
    }

    func createDirectory(_ path: String) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.createDirectory(path) }
    }

    func syncDirectory(_ directory: String) throws(Stop) {
        try run { () throws(StoreError) in try fileSystem.syncDirectory(directory) }
    }

    func freeSpace(at directory: String) -> UInt64? {
        do throws(StoreError) {
            return try fileSystem.freeSpace(at: directory)
        } catch {
            return nil
        }
    }

    func removeIfPresent(_ path: String) throws(Stop) {
        try run { () throws(StoreError) in
            if try fileSystem.exists(path) { try fileSystem.removeTree(path) }
        }
    }

    func entries(of path: String) throws(Stop) -> [String]? {
        do throws(StoreError) {
            return try fileSystem.list(directory: path)
        } catch where error.kind == .notFound {
            return nil
        } catch {
            throw Stop(error)
        }
    }

    enum Record {
        case missing
        case found([UInt8])
        case corrupt
    }

    private var records: AtomicFile {
        AtomicFile(fileSystem: fileSystem, options: .init(envelope: true, keepPrevious: false, checksFreeSpace: false, newFileMode: 0o600))
    }

    func readRecord(_ path: String) throws(Stop) -> Record {
        do throws(StoreError) {
            guard let contents = try records.read(path) else { return .missing }
            return .found(contents.bytes)
        } catch where error.kind == .corrupt {
            return .corrupt
        } catch {
            throw Stop(error)
        }
    }

    func writeRecord(_ bytes: [UInt8], to path: String) throws(Stop) -> Bool {
        do throws(StoreError) {
            try records.write(bytes, to: path)
            return true
        } catch where error.kind == .durabilityUnknown {
            return false
        } catch {
            throw Stop(error)
        }
    }

    func replaceItem(at destination: String, withItemAt staged: String) throws(Stop) -> Bool {
        do throws(StoreError) {
            try AtomicFile(fileSystem: fileSystem).replaceItem(at: destination, withItemAt: staged)
            return true
        } catch where error.kind == .durabilityUnknown {
            return false
        } catch {
            throw Stop(error)
        }
    }
}
#endif
