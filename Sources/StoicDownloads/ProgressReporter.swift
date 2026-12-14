#if STOIC_CRYPTO
internal import Stoic
internal import Synchronization

final class ProgressReporter: Sendable {
    private struct State {
        var fileIndex = 0
        var fileCount = 1
        var bytesBefore = 0
        var totalBytes: Int?
        var lastPhase: DownloadProgress.Phase?
        var lastReport: AnyClock.Instant?
    }

    private let callback: (@Sendable (DownloadProgress) -> Void)?
    private let interval: Duration
    private let state = Mutex(State())

    init(interval: Duration, callback: (@Sendable (DownloadProgress) -> Void)?) {
        self.interval = interval
        self.callback = callback
    }

    func beginFile(index: Int, of count: Int, bytesBefore: Int, totalBytes: Int?) {
        state.withLock { state in
            state.fileIndex = index
            state.fileCount = count
            state.bytesBefore = bytesBefore
            state.totalBytes = totalBytes
            state.lastPhase = nil
        }
    }

    func report(_ phase: DownloadProgress.Phase, fileBytes: Int, fileTotal: Int?) {
        guard let callback else { return }
        let now = Ambient.current.clock.now
        let progress = state.withLock { state -> DownloadProgress? in
            if state.lastPhase == phase, let last = state.lastReport, last.advanced(by: interval) > now { return nil }
            state.lastPhase = phase
            state.lastReport = now
            return DownloadProgress(
                phase: phase, fileIndex: state.fileIndex, fileCount: state.fileCount, fileBytes: fileBytes,
                fileTotalBytes: fileTotal, bytesDone: state.bytesBefore + fileBytes,
                totalBytes: state.totalBytes ?? (state.fileCount == 1 ? fileTotal.map { state.bytesBefore + $0 } : nil))
        }
        if let progress { callback(progress) }
    }
}
#endif
