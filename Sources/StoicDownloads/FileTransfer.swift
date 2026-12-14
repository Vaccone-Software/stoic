#if STOIC_CRYPTO
internal import Foundation
internal import Stoic
internal import StoicHTTP
internal import StoicStore

struct FileTransfer {
    let download: Download
    let client: HTTPClient
    let disk: Disk
    let policy: DownloadPolicy
    let label: String
    let progress: ProgressReporter
    let fields: [Event.Field]
    let recordRemoval: RecordRemoval

    init(
        _ download: Download, client: HTTPClient, disk: Disk, policy: DownloadPolicy, label: String, progress: ProgressReporter,
        recordRemoval: RecordRemoval = .afterDurablePlacement
    ) {
        self.recordRemoval = recordRemoval
        self.download = download
        self.client = client
        self.disk = disk
        self.policy = policy
        self.label = label
        self.progress = progress
        fields = [.init("request", .string(download.request.description), privacy: .public)]
    }

    enum RecordRemoval {
        case afterDurablePlacement
        case always
    }

    private struct State {
        var file: OpenFile?
        var offset = 0
        var flushed = 0
        var synced = 0
        var buffer: [UInt8] = []
        var hasher: ContentHasher?
        var validator: Validator?
        var total: Int?
        var requests = 0
        var verifications = 0
        var resumedFrom = 0
    }

    private enum Outcome {
        case complete
        case restart
        case interrupted(Interruption)
    }

    private struct Interruption {
        var last: HTTPError
        var retryAfter: Duration?
        var reason: String
    }

    private static let oneAttempt = HTTPOverrides(schedule: Schedule.immediate.attempts(1))

    func run() async throws(Stop) -> DownloadResult {
        var state = State()
        state.hasher = makeHasher()
        record(Event("download.started", level: .info, label: label, fields: fields))
        report(.waiting, state)
        do throws(Stop) {
            try disk.createDirectory(Paths.directory(of: download.destination))
            if Paths.directory(of: download.partialPath) != Paths.directory(of: download.destination) {
                try disk.createDirectory(Paths.directory(of: download.partialPath))
            }
            try await resume(&state)
            try preflightSpace(state)
            fetching: while true {
                try await fetch(&state)
                switch try verify(&state) {
                case .verified: break fetching
                case .refetch: continue fetching
                }
            }
            let durable = try place(&state)
            return DownloadResult(
                path: download.destination, bytes: state.offset, verifiedDigest: download.digest,
                resumedFrom: state.resumedFrom, requests: state.requests, isDurable: durable)
        } catch {
            wind(down: error, &state)
            throw error
        }
    }

    private func makeHasher() -> ContentHasher? {
        download.digest.map { ContentHasher($0.algorithm, size: download.expectedSize) }
    }

    private func report(_ phase: DownloadProgress.Phase, _ state: State) {
        progress.report(phase, fileBytes: state.offset, fileTotal: state.total ?? download.expectedSize)
    }

    private func record(_ event: Event) {
        Ambient.current.instrumentation.record(event)
    }

    private func resume(_ state: inout State) async throws(Stop) {
        try Adoption.adopt(download, disk: disk, label: label)
        let partial = download.partialPath
        guard try disk.exists(partial) else {
            try disk.removeIfPresent(download.resumeRecordPath)
            return
        }
        let found = try disk.readRecord(download.resumeRecordPath)
        let record: ResumeRecord
        switch found {
        case .found(let bytes):
            guard let decoded = ResumeRecord(decoding: bytes) else { return try discard(&state, reason: "record_invalid") }
            record = decoded
        case .missing:
            return try discard(&state, reason: "record_missing")
        case .corrupt:
            return try discard(&state, reason: "record_invalid")
        }
        guard record.identity == identity else { return try discard(&state, reason: "different_download") }

        let file = try disk.open(partial, .readWrite)
        state.file = file
        let size = try disk.size(of: file)
        if let expected = download.expectedSize, size > expected { return try discard(&state, reason: "larger_than_expected") }
        if size > download.byteLimit { return try discard(&state, reason: "larger_than_limit") }
        let trusted = min(size, record.synced)
        guard trusted > 0 else { return try discard(&state, reason: "nothing_synced") }
        guard record.validator != nil || download.digest != nil else { return try discard(&state, reason: "nothing_to_resume_by") }
        if size > trusted { try disk.truncate(file, to: trusted) }

        if var hasher = state.hasher {
            report(.verifying, state)
            let total = record.total ?? download.expectedSize
            let readable = try await disk.hash(file, count: trusted, into: &hasher) { hashed in
                progress.report(.verifying, fileBytes: hashed, fileTotal: total)
            }
            guard readable else { return try discard(&state, reason: "unreadable") }
            state.hasher = hasher
        }
        state.offset = trusted
        state.flushed = trusted
        state.synced = trusted
        state.validator = record.validator
        state.total = record.total
        state.resumedFrom = trusted
        self.record(Event("download.resumed", level: .info, label: label, fields: fields + [
            .init("offset", .int(trusted)),
            .init("discarded", .int(size - trusted)),
        ]))
    }

    private func discard(_ state: inout State, reason: String) throws(Stop) {
        let discarded = state.offset
        if let file = state.file {
            state.file = nil
            try disk.close(file)
        }
        try disk.removeIfPresent(download.resumeRecordPath)
        try disk.removeIfPresent(download.partialPath)
        state.offset = 0
        state.flushed = 0
        state.synced = 0
        state.buffer.removeAll(keepingCapacity: true)
        state.hasher = makeHasher()
        state.validator = nil
        state.total = nil
        state.resumedFrom = 0
        record(Event("download.restarted", level: .notice, label: label, fields: fields + [
            .init("reason", .string(reason), privacy: .public),
            .init("discarded", .int(discarded)),
        ]))
    }

    private var identity: String { download.resumeIdentity }

    private func preflightSpace(_ state: State) throws(Stop) {
        let required: UInt64
        if let explicit = download.requiredFreeBytes {
            required = explicit
        } else if let expected = download.expectedSize, expected > state.offset {
            required = UInt64(expected - state.offset) + policy.freeSpaceMargin
        } else {
            return
        }
        guard required > 0, let available = disk.freeSpace(at: Paths.directory(of: download.partialPath)) else { return }
        guard available >= required else { throw Stop(.insufficientSpace(required: required, available: available)) }
    }

    private func fetch(_ state: inout State) async throws(Stop) {
        let clock = Ambient.current.clock
        var stepper = policy.schedule.makeStepper(random: Ambient.current.random.generator())
        var stepperStart = clock.now
        var restartsWithoutBytes = 0
        while true {
            if let expected = download.expectedSize, state.offset > 0, state.offset == expected { return }
            let before = state.offset
            switch try await attempt(&state) {
            case .complete:
                return
            case .restart:
                restartsWithoutBytes += 1
                guard restartsWithoutBytes <= 2 else {
                    throw Stop(.badResponse(status: 206, reason: "the server keeps answering a range request with the wrong range"))
                }
            case .interrupted(let interruption):
                if state.offset > before {
                    stepper = policy.schedule.makeStepper(random: Ambient.current.random.generator())
                    stepperStart = clock.now
                    restartsWithoutBytes = 0
                }
                try checkpoint(&state)
                if let expected = download.expectedSize, state.offset == expected { return }
                guard let delay = stepper.next(elapsed: stepperStart.duration(to: clock.now)) else {
                    throw Stop(.retriesExhausted(attempts: state.requests, last: interruption.last))
                }
                let wait = max(delay, interruption.retryAfter ?? .zero)
                if let deadline = Deadline.current, deadline.remaining < wait { throw Stop(.deadlineExceeded) }
                record(Event("download.retry", level: .info, label: label, fields: fields + [
                    .init("attempt", .int(state.requests + 1)),
                    .init("delay", .duration(wait)),
                    .init("reason", .string(interruption.reason), privacy: .public),
                    .init("bytes", .int(state.offset)),
                ]))
                report(.waiting, state)
                do {
                    try await Ambient.sleep(for: wait)
                } catch {
                    throw Stop.cancellation
                }
            }
        }
    }

    private func attempt(_ state: inout State) async throws(Stop) -> Outcome {
        var request = download.request
        request.headers["Range"] = nil
        request.headers["If-Range"] = nil
        if state.offset > 0 {
            request.headers["Range"] = "bytes=\(state.offset)-"
            if let validator = state.validator { request.headers["If-Range"] = validator.value }
        }
        state.requests += 1
        report(.waiting, state)
        let response: HTTPStreamedResponse
        do {
            response = try await client.stream(request, maxBytes: download.byteLimit, accepting: [416], overrides: Self.oneAttempt)
        } catch {
            return .interrupted(try interruption(for: error, state))
        }

        switch response.status {
        case 416:
            response.body.cancel()
            let known = download.expectedSize ?? ContentRange.unsatisfiedTotal(response.headers["Content-Range"])
            if state.offset > 0, known == state.offset { return .complete }
            guard state.offset > 0 else {
                throw Stop(.badResponse(status: 416, reason: "a request for the whole file is not a range that cannot be satisfied"))
            }
            try discard(&state, reason: "range_not_satisfiable")
            return .restart

        case 206:
            guard state.offset > 0 else {
                response.body.cancel()
                throw Stop(.badResponse(status: 206, reason: "a partial answer to a request for the whole file"))
            }
            guard let range = ContentRange(response.headers["Content-Range"]) else {
                response.body.cancel()
                throw Stop(.badResponse(status: 206, reason: "no readable Content-Range"))
            }
            guard range.start == state.offset else {
                response.body.cancel()
                try discard(&state, reason: "range_mismatch")
                return .restart
            }
            if let held = state.validator, let sent = Validator(response.headers), sent != held {
                response.body.cancel()
                try discard(&state, reason: "validator_changed")
                return .restart
            }
            if let total = range.total { try note(total: total, state: &state, response: response) }
            return try await consume(response.body, &state, declaredEnd: Self.exclusiveEnd(range.end), status: response.status)

        case 200:
            if state.offset > 0 {
                let changed = state.validator.map { held in Validator(response.headers).map { $0 != held } ?? false } ?? false
                try discard(&state, reason: changed ? "validator_changed" : "range_ignored")
            }
            if let length = response.headers["Content-Length"].flatMap({ Int($0) }) {
                try note(total: length, state: &state, response: response)
            }
            try begin(&state, response: response)
            return try await consume(response.body, &state, declaredEnd: state.total, status: response.status)

        default:
            response.body.cancel()
            throw Stop(.badResponse(status: response.status, reason: "a success that is not the file"))
        }
    }

    private static func exclusiveEnd(_ inclusive: Int) -> Int? {
        let (end, overflow) = inclusive.addingReportingOverflow(1)
        return overflow ? nil : end
    }

    private func note(total: Int, state: inout State, response: HTTPStreamedResponse) throws(Stop) {
        if let expected = download.expectedSize, expected != total {
            response.body.cancel()
            throw Stop(.sizeMismatch(expected: expected, reported: total))
        }
        if total > download.byteLimit {
            response.body.cancel()
            throw Stop(.byteLimitExceeded(limit: download.byteLimit))
        }
        state.total = total
    }

    private func begin(_ state: inout State, response: HTTPStreamedResponse) throws(Stop) {
        let file = try openPartial(&state)
        if try disk.size(of: file) > 0 { try disk.truncate(file, to: 0) }
        state.validator = Validator(response.headers)
        state.synced = 0
        try writeRecord(state)
    }

    private func openPartial(_ state: inout State) throws(Stop) -> OpenFile {
        if let file = state.file { return file }
        let existed = try disk.exists(download.partialPath)
        let file = try disk.open(download.partialPath, .readWriteCreate)
        if !existed { try disk.setPermissions(file, to: download.fileMode) }
        state.file = file
        return file
    }

    private func consume(_ body: HTTPBodyStream, _ state: inout State, declaredEnd: Int?, status: Int) async throws(Stop) -> Outcome {
        do {
            for try await chunk in body {
                if Task.isCancelled { throw Stop.cancellation }
                if state.offset + chunk.count > download.byteLimit { throw Stop(.byteLimitExceeded(limit: download.byteLimit)) }
                if let declaredEnd, Self.passes(declaredEnd, adding: chunk.count, at: state.offset) {
                    throw Stop(.badResponse(status: status, reason: "the body is longer than the length the server declared"))
                }
                state.buffer.append(contentsOf: chunk)
                state.hasher?.update(chunk)
                state.offset += chunk.count
                if state.buffer.count >= policy.writeBufferBytes { try flush(&state) }
                if state.flushed - state.synced >= policy.checkpointBytes { try checkpoint(&state) }
                report(.downloading, state)
            }
        } catch let stop as Stop {
            body.cancel()
            throw stop
        } catch {
            body.cancel()
            return .interrupted(try interruption(for: error, state))
        }
        try flush(&state)
        report(.downloading, state)
        if let total = state.total ?? download.expectedSize, state.offset < total {
            return .interrupted(Interruption(
                last: .transport(.networkConnectionLost, attempts: state.requests), retryAfter: nil, reason: "short_body"))
        }
        return .complete
    }

    private static func passes(_ end: Int, adding count: Int, at offset: Int) -> Bool {
        if offset >= end { return count > 0 }
        return count > end - offset
    }

    private func interruption(for error: any Error, _ state: State) throws(Stop) -> Interruption {
        if error is CancellationError { throw Stop.cancellation }
        guard let error = error as? HTTPError else {
            return Interruption(last: .transport(.unknown, attempts: state.requests), retryAfter: nil, reason: "unknown")
        }
        switch error {
        case .responseTooLarge:
            throw Stop(.byteLimitExceeded(limit: download.byteLimit))
        case .rejected(let rejection, _):
            if rejection.reason == .deadlineExceeded { throw Stop(.deadlineExceeded) }
            if rejection.isCancellation { throw Stop.cancelled }
        default:
            break
        }
        let reason = Self.reason(for: error)
        switch error.retryDecision {
        case .retry:
            return Interruption(last: error, retryAfter: nil, reason: reason)
        case .retryAfter(let wait):
            return Interruption(last: error, retryAfter: min(wait, client.policy.maxRetryAfter), reason: reason)
        case .stop:
            throw Stop(.http(error))
        }
    }

    private static func reason(for error: HTTPError) -> String {
        switch error {
        case .status(let code, _, _, _, _): "status_\(code)"
        case .transport(let code, _): "transport_\(code.rawValue)"
        case .timedOut: "timed_out"
        case .rejected(let rejection, _): "rejected_\(rejection.reason)"
        default: "failed"
        }
    }

    private func flush(_ state: inout State) throws(Stop) {
        guard !state.buffer.isEmpty else { return }
        let file = try openPartial(&state)
        try disk.write(file, state.buffer, at: state.flushed)
        state.flushed += state.buffer.count
        state.buffer.removeAll(keepingCapacity: true)
    }

    private func checkpoint(_ state: inout State) throws(Stop) {
        try flush(&state)
        guard let file = state.file, state.flushed > state.synced else { return }
        try disk.fullSync(file)
        state.synced = state.flushed
        try writeRecord(state)
    }

    private func writeRecord(_ state: State) throws(Stop) {
        let record = ResumeRecord(identity: identity, validator: state.validator, synced: state.synced, total: state.total)
        if try !disk.writeRecord(record.encoded(), to: download.resumeRecordPath) {
            self.record(Event("download.durability_unknown", level: .warning, label: label, fields: fields + [
                .init("what", .string("resume_record"), privacy: .public),
            ]))
        }
    }

    private enum Verdict {
        case verified
        case refetch
    }

    private func verify(_ state: inout State) throws(Stop) -> Verdict {
        guard let digest = download.digest, let hasher = state.hasher else { return .verified }
        report(.verifying, state)
        let actual = hasher.hex
        if actual == digest.hex {
            record(Event("download.verified", level: .info, label: label, fields: fields + [
                .init("bytes", .int(state.offset)),
                .init("algorithm", .string(digest.algorithm.rawValue), privacy: .public),
                .init("attempts", .int(state.verifications + 1)),
            ]))
            return .verified
        }
        state.verifications += 1
        record(Event("download.verification_failed", level: .warning, label: label, fields: fields + [
            .init("algorithm", .string(digest.algorithm.rawValue), privacy: .public),
            .init("attempt", .int(state.verifications)),
            .init("expected", .string(digest.hex), privacy: .public),
            .init("actual", .string(actual), privacy: .public),
        ]))
        let attempts = state.verifications
        guard attempts < policy.verificationAttempts else {
            try discardQuietly(&state)
            throw Stop(.digestMismatch(expected: digest, actual: actual, attempts: attempts))
        }
        try discard(&state, reason: "verification_failed")
        return .refetch
    }

    private func place(_ state: inout State) throws(Stop) -> Bool {
        report(.placing, state)
        let file = try openPartial(&state)
        try disk.fullSync(file)
        state.file = nil
        try disk.close(file)
        try disk.rename(from: download.partialPath, to: download.destination)
        let durable: Bool
        do throws(Stop) {
            try disk.syncDirectory(Paths.directory(of: download.destination))
            if Paths.directory(of: download.partialPath) != Paths.directory(of: download.destination) {
                try disk.syncDirectory(Paths.directory(of: download.partialPath))
            }
            durable = true
        } catch {
            durable = false
            record(Event("download.durability_unknown", level: .warning, label: label, fields: fields + [
                .init("what", .string("file"), privacy: .public),
            ]))
        }
        if durable || recordRemoval == .always { removeLeftover(download.resumeRecordPath) }
        record(Event("download.placed", level: .info, label: label, fields: fields + [
            .init("bytes", .int(state.offset)),
            .init("durable", .bool(durable)),
        ]))
        return durable
    }

    private func removeLeftover(_ path: String) {
        do throws(Stop) {
            try disk.removeIfPresent(path)
        } catch {
            record(Event("download.cleanup_failed", level: .warning, label: label, fields: fields + [
                .init("what", .string("leftover"), privacy: .public),
            ]))
        }
    }

    private func wind(down stop: Stop, _ state: inout State) {
        let keeps: Bool
        switch stop {
        case .cancelled: keeps = download.keepsPartialOnCancel
        case .failed(let error): keeps = !error.invalidatesPartial
        }
        do throws(Stop) {
            if keeps {
                try checkpoint(&state)
                if let file = state.file {
                    state.file = nil
                    try disk.close(file)
                }
            } else {
                try discardQuietly(&state)
            }
        } catch {
            record(Event("download.cleanup_failed", level: .warning, label: label, fields: fields + [
                .init("what", .string(keeps ? "checkpoint" : "discard"), privacy: .public),
            ]))
        }
        switch stop {
        case .cancelled:
            record(Event("download.cancelled", level: .info, label: label, fields: fields + [
                .init("bytes", .int(state.offset)),
                .init("kept", .bool(keeps)),
            ]))
        case .failed(let error):
            record(Event("download.failed", level: .warning, label: label, fields: fields + [
                .init("kind", .string(error.kind), privacy: .public),
                .init("error", .string(String(describing: error))),
                .init("bytes", .int(state.offset)),
                .init("kept", .bool(keeps)),
            ]))
        }
    }

    private func discardQuietly(_ state: inout State) throws(Stop) {
        if let file = state.file {
            state.file = nil
            try disk.close(file)
        }
        try disk.removeIfPresent(download.resumeRecordPath)
        try disk.removeIfPresent(download.partialPath)
        state.offset = 0
    }
}
#endif
