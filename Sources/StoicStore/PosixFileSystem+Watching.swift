internal import Dispatch
internal import Synchronization

#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#else
#error("StoicStore needs Darwin or Glibc")
#endif

extension PosixFileSystem {
    /// Watches the file's directory: kqueue (`DispatchSource` on an
    /// `O_EVTONLY` descriptor) on Apple platforms, inotify on Linux.
    ///
    /// - **Apple.** A directory descriptor reports that an entry was created,
    ///   removed or renamed, but not which, and not that a file was written
    ///   in place (a text editor that saves by truncating and writing, a
    ///   shell redirection). So the watch holds a second descriptor on the
    ///   file itself while it exists, and opens it again whenever the
    ///   directory or the file says the file may have been replaced. The
    ///   handler is called for any of it, including changes to other entries
    ///   of the directory: the caller reads the file and finds nothing
    ///   changed.
    /// - **Linux.** inotify names the entry, so changes to other files in the
    ///   directory are not reported; the directory itself going away is.
    ///   `fs.inotify.max_user_watches` bounds how many watches a user can
    ///   hold, and a volume inotify does not cover (some network and FUSE
    ///   mounts) reports nothing: nothing here polls.
    public func watchFile(at path: String, handler: @escaping @Sendable () -> Void) throws(StoreError) -> FileWatch {
        let resolved = try AtomicFile(fileSystem: self).resolvingLinks(path)
        #if canImport(Darwin)
        return try VnodeWatch.start(path: resolved, handler: handler)
        #else
        return try InotifyWatch.start(path: resolved, handler: handler)
        #endif
    }
}

#if canImport(Darwin)

private final class VnodeWatch: Sendable {
    private enum Sources {
        case starting
        case watching(directory: any DispatchSourceFileSystemObject, file: (any DispatchSourceFileSystemObject)?)
        case stopped
    }

    private let directory: String
    private let path: String
    private let handler: @Sendable () -> Void
    private let queue = DispatchQueue(label: "stoic.store.watch")
    private let sources = Mutex(Sources.starting)

    private init(path: String, handler: @escaping @Sendable () -> Void) {
        self.path = path
        self.directory = StorePath.directory(of: path)
        self.handler = handler
    }

    static func start(path: String, handler: @escaping @Sendable () -> Void) throws(StoreError) -> FileWatch {
        let watch = VnodeWatch(path: path, handler: handler)
        try watch.watchDirectory()
        watch.watchFile()
        return FileWatch { watch.stop() }
    }

    private func watchDirectory() throws(StoreError) {
        let descriptor = CWatch.openForEvents(directory)
        guard descriptor >= 0 else { throw StoreError(errno: errno, operation: "open", path: directory) }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .link, .attrib, .revoke], queue: queue)
        source.setEventHandler { [self] in
            watchFile()
            handler()
        }
        source.setCancelHandler { _ = CWatch.close(descriptor) }
        sources.withLock { $0 = .watching(directory: source, file: nil) }
        source.resume()
    }

    private func watchFile() {
        let descriptor = CWatch.openForEvents(path)
        sources.withLock { sources in
            switch sources {
            case .watching(let directory, let previous):
                previous?.cancel()
                guard descriptor >= 0 else {
                    sources = .watching(directory: directory, file: nil)
                    return
                }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .attrib, .revoke], queue: queue)
                source.setEventHandler { [self, source] in
                    let replaced = !source.data.isDisjoint(with: [.delete, .rename, .revoke])
                    if replaced { watchFile() }
                    handler()
                }
                source.setCancelHandler { _ = CWatch.close(descriptor) }
                sources = .watching(directory: directory, file: source)
                source.resume()
            case .starting, .stopped:
                if descriptor >= 0 { _ = CWatch.close(descriptor) }
            }
        }
    }

    private func stop() {
        sources.withLock { sources in
            if case .watching(let directory, let file) = sources {
                directory.cancel()
                file?.cancel()
            }
            sources = .stopped
        }
    }
}

private enum CWatch {
    static func openForEvents(_ path: String) -> Int32 {
        unsafe open(path, O_EVTONLY | O_CLOEXEC)
    }

    static func close(_ descriptor: Int32) -> Int32 {
        Darwin.close(descriptor)
    }
}

#else

private enum InotifyWatch {
    static func start(path: String, handler: @escaping @Sendable () -> Void) throws(StoreError) -> FileWatch {
        let directory = StorePath.directory(of: path)
        let name = StorePath.name(of: path)
        let events = CWatch.initialize()
        guard events >= 0 else { throw StoreError(errno: errno, operation: "inotify_init1", path: directory) }
        guard CWatch.watch(events, directory: directory) >= 0 else {
            let failure = errno
            _ = CWatch.close(events)
            throw StoreError(errno: failure, operation: "inotify_add_watch", path: directory)
        }
        guard let (wakeRead, wakeWrite) = CWatch.makePipe() else {
            let failure = errno
            _ = CWatch.close(events)
            throw StoreError(errno: failure, operation: "pipe", path: directory)
        }
        DispatchQueue(label: "stoic.store.watch").async {
            while CWatch.waitForEvent(on: events, orWakeOn: wakeRead) {
                if CWatch.names(readFrom: events).contains(where: { $0.isEmpty || $0 == name }) { handler() }
            }
            _ = CWatch.close(events)
            _ = CWatch.close(wakeRead)
        }
        return FileWatch {
            CWatch.wake(wakeWrite)
            _ = CWatch.close(wakeWrite)
        }
    }
}

private enum CWatch {
    static func initialize() -> Int32 {
        inotify_init1(Int32(IN_CLOEXEC | IN_NONBLOCK))
    }

    static func watch(_ descriptor: Int32, directory: String) -> Int32 {
        let events = IN_CREATE | IN_MODIFY | IN_CLOSE_WRITE | IN_MOVED_TO | IN_MOVED_FROM | IN_DELETE | IN_ATTRIB
            | IN_DELETE_SELF | IN_MOVE_SELF
        return unsafe inotify_add_watch(descriptor, directory, UInt32(events))
    }

    static func close(_ descriptor: Int32) -> Int32 {
        Glibc.close(descriptor)
    }

    static func makePipe() -> (Int32, Int32)? {
        var ends: [Int32] = [-1, -1]
        guard ends.withUnsafeMutableBufferPointer({ unsafe pipe($0.baseAddress) }) == 0 else { return nil }
        for end in ends {
            guard fcntl(end, F_SETFD, FD_CLOEXEC) == 0, fcntl(end, F_SETFL, O_NONBLOCK) == 0 else {
                let failure = errno
                _ = close(ends[0])
                _ = close(ends[1])
                errno = failure
                return nil
            }
        }
        return (ends[0], ends[1])
    }

    static func wake(_ descriptor: Int32) {
        var byte: UInt8 = 1
        _ = unsafe write(descriptor, &byte, 1)
    }

    static func waitForEvent(on events: Int32, orWakeOn wake: Int32) -> Bool {
        var waiting = [
            pollfd(fd: events, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wake, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let ready = waiting.withUnsafeMutableBufferPointer { unsafe poll($0.baseAddress, 2, -1) }
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if waiting[1].revents != 0 { return false }
            if waiting[0].revents != 0 { return true }
        }
    }

    static func names(readFrom descriptor: Int32) -> [String] {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBytes { raw in
            unsafe read(descriptor, raw.baseAddress, raw.count)
        }
        guard count > 0 else { return [] }
        let header = 16
        var names: [String] = []
        var offset = 0
        while offset + header <= count {
            let length = buffer.withUnsafeBytes { raw in
                Int(unsafe raw.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
            }
            let start = offset + header
            let end = min(count, start + length)
            names.append(String(decoding: buffer[start..<end].prefix { $0 != 0 }, as: UTF8.self))
            offset = start + length
        }
        return names
    }
}

#endif
