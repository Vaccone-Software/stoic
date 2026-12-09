#if canImport(DeviceCheck) && canImport(CryptoKit)
internal import CryptoKit
internal import DeviceCheck
internal import Foundation
internal import Stoic
internal import Synchronization
internal import StoicFoundation

/// The App Attest key of one account on this install: generated, attested
/// and enrolled once, kept in a `SecretStore`, replaced when it dies
/// (design/29).
///
///     let attester = AppAttester(account: user.id, secrets: KeychainSecretStore(service: "app.kindora"),
///                                server: .http(enrolmentClient))
///     let key = try await attester.enrolledKey()
///
/// - **One key per account per install.** The key's record lives under
///   `stoic.app-attest.<account>`, written phase by phase (generated,
///   attesting, attested, enrolled) before the next step begins, so a process
///   that dies resumes where it stopped and Apple's rate limit and risk
///   metric are spent once per key however often the network fails.
/// - **One enrolment, however many callers.** The enrolment is the
///   attester's own work, bounded by ``AppAttestPolicy/enrolmentTimeout``,
///   not by whoever started it; it goes on when a caller leaves, and each
///   caller waits within its own deadline and cancellation.
/// - **A dead key is replaced once.** An assertion that finds the device's
///   key gone discards it if it is still the current key, so two requests
///   that find it cause one enrolment.
/// - **Unsupported is decided once**, at init (``availability``): nothing is
///   generated, attested or stored where App Attest cannot run.
///
/// Its `SecretStore` calls are synchronous and may wait on the Keychain, so
/// they run on this actor, never on the main actor. Time is the ambient
/// clock in force when it was made; events go to that ambient context's
/// instrumentation.
public actor AppAttester {
    /// Whether this process can attest, decided at init from the platform
    /// and the service. Never throws.
    public nonisolated let availability: AppAttestAvailability
    /// The account the key belongs to: a label the app chooses, not a secret.
    public nonisolated let account: String

    private let secrets: any SecretStore
    private let server: any AppAttestServer
    private let service: any AppAttestService
    private let policy: AppAttestPolicy
    private let ambient: Ambient
    private let recordKey: String

    private enum Phase {
        case idle(lastFailure: AppAttestError?)
        case enrolling(EnrolmentFlight, work: Task<Void, Never>)
        case enrolled(AppAttestKeyID)
        /// Past `until`, it reads as `idle(lastFailure:)`.
        case heldOff(until: AnyClock.Instant, error: AppAttestError, lastFailure: AppAttestError?)
        /// `generateKey` or `generateAssertion` said `featureUnsupported`.
        case unsupported
    }

    private var phase = Phase.idle(lastFailure: nil)
    private var lastLeftWork: Task<Void, Never>?
    private var reportedUnsupported = false
    /// Keys this process found dead: a record naming one is not trusted.
    private var deadKeys: Set<String> = []
    /// The first request challenge an enrolment returned, for the
    /// authenticator, with when it arrived.
    private var firstRequestChallenge: (challenge: AppAttestChallenge, arrived: AnyClock.Instant)?

    /// - Parameters:
    ///   - account: The app's label for the account (one key each).
    ///   - secrets: Where the key's record is kept: `KeychainSecretStore`.
    ///   - server: The app's server (`.http(client)` in StoicAttestedHTTP).
    ///   - service: Apple's service; tests pass `ScriptedAppAttestService`.
    ///   - policy: Timeouts, backoff and limits.
    public init(
        account: String, secrets: any SecretStore, server: any AppAttestServer,
        service: any AppAttestService = SystemAppAttestService(), policy: AppAttestPolicy = .standard
    ) {
        self.init(account: account, secrets: secrets, server: server, service: service, policy: policy, platform: .current)
    }

    init(
        account: String, secrets: any SecretStore, server: any AppAttestServer,
        service: any AppAttestService, policy: AppAttestPolicy, platform: AppAttestPlatform
    ) {
        self.account = account
        self.secrets = secrets
        self.server = server
        self.service = service
        self.policy = policy
        self.ambient = Ambient.current
        self.recordKey = "stoic.app-attest.\(account)"
        self.availability = Self.availability(isSupported: service.isSupported, platform: platform)
        if case .unsupported(let reason) = availability {
            AppAttestEvents.unsupported(reason, account: account)
            reportedUnsupported = true
        }
    }

    /// The decision ``availability`` records (design/29, Unsupported).
    static func availability(isSupported: Bool, platform: AppAttestPlatform) -> AppAttestAvailability {
        if platform.isSimulator { return .unsupported(.simulator) }
        if platform.isMac, !isSupported { return .unsupported(.mac) }
        if platform.isAppExtension, !platform.isWatch { return .unsupported(.appExtension) }
        return isSupported ? .supported : .unsupported(.device)
    }

    /// Where the attester stands now, in this process.
    public var state: AppAttestState {
        if case .unsupported(let reason) = availability { return .unsupported(reason) }
        switch phase {
        case .idle(let lastFailure): return lastFailure.map(AppAttestState.failed) ?? .notEnrolled
        case .enrolling: return .enrolling
        case .enrolled(let key): return .enrolled(key)
        case .heldOff(let until, let error, let lastFailure):
            if ambient.clock.now < until { return .failed(error) }
            return lastFailure.map(AppAttestState.failed) ?? .notEnrolled
        case .unsupported: return .unsupported(.device)
        }
    }

    /// Returns once the work of the enrolment last left has ended, for tests.
    func leftEnrolmentEnded() async {
        await lastLeftWork?.value
    }

    /// The callers waiting on the enrolment in flight, for tests.
    var enrolmentWaiters: Int {
        if case .enrolling(let flight, _) = phase { flight.waiterCount } else { 0 }
    }

    // MARK: The key

    /// The enrolled key, enrolling one if needed: one enrolment, however many
    /// callers.
    ///
    /// A caller waits within its own deadline (`.timedOut`) and cancellation
    /// (`.cancelled`); the enrolment goes on without it.
    ///
    /// - Throws: ``AppAttestError``.
    public func enrolledKey() async throws(AppAttestError) -> AppAttestKeyID {
        try requireSupport()
        switch phase {
        case .enrolled(let key): return key
        case .heldOff(let until, let error, _) where ambient.clock.now < until: throw error
        case .idle, .enrolling, .heldOff, .unsupported: break
        }
        if Task.isCancelled { throw Self.leaving() }
        let flight = if case .enrolling(let flight, _) = phase { flight } else { beginEnrolment() }
        guard let outcome = await flight.wait() else { throw Self.leaving() }
        return try outcome.get()
    }

    /// An assertion object over a 32-byte client data hash, signed by `key`.
    ///
    /// `key` must be the one enrolled now: a key discarded meanwhile fails
    /// ``AppAttestError/keyInvalidated`` without asking the device. A device
    /// that finds the key gone fails the same, and the key is discarded (if
    /// it is still the current key) so the next ``enrolledKey()`` enrols
    /// another.
    public func assertion(over clientDataHash: [UInt8], with key: AppAttestKeyID) async throws(AppAttestError) -> [UInt8] {
        try requireSupport()
        guard case .enrolled(key) = phase, !deadKeys.contains(key.base64) else { throw .keyInvalidated }
        var systemFailures = 0
        while true {
            if Task.isCancelled { throw Self.leaving() }
            let result: Result<Data, any Error>
            do {
                result = .success(try await service.generateAssertion(key.base64, clientDataHash: Data(clientDataHash)))
            } catch {
                result = .failure(error)
            }
            // The device does not observe cancellation: a caller cancelled
            // during the call leaves when it ends.
            if Task.isCancelled { throw Self.leaving() }
            switch result {
            case .success(let assertion):
                return Array(assertion)
            case .failure(let error):
                switch DeviceCheckFailure(error) {
                case .invalidKey:
                    try invalidate(key)
                    throw .keyInvalidated
                case .systemFailure:
                    systemFailures += 1
                    if systemFailures >= policy.systemFailureAttempts { throw .systemFailure }
                case .unsupported:
                    markUnsupported()
                    throw .unsupported(.device)
                case .invalidInput:
                    AppAttestEvents.invalidInput(operation: "generateAssertion", account: account)
                    throw .invalidInput
                case .serverUnavailable, .other:
                    throw .systemFailure
                }
            }
        }
    }

    /// Forgets `key`: the server does not know it, or the device refused it.
    /// The next ``enrolledKey()`` enrols another. Nothing happens if `key` is
    /// not the current key.
    ///
    /// - Parameters:
    ///   - key: The key to forget.
    ///   - reason: Why, in the app's words (`"unknown_key"`): for the caller's
    ///     own log; no event records it.
    public func discard(_ key: AppAttestKeyID, because reason: String) async throws(AppAttestError) {
        deadKeys.insert(key.base64)
        forgetIfEnrolled(key)
        try deleteRecord(ifItNames: key)
    }

    /// Forgets `key` because the server revoked it, and enrols nothing for
    /// ``AppAttestPolicy/refusedRetryAfter``: each enrolment costs an
    /// attestation, and a revoked device is not one to spend it on. Nothing
    /// is held off if `key` is not the current key: its replacement is kept.
    public func revoked(_ key: AppAttestKeyID) async throws(AppAttestError) {
        var current = try storedRecord()?.key == key.base64
        if case .enrolled(key) = phase { current = true }
        try await discard(key, because: "revoked")
        guard current else { return }
        switch phase {
        case .unsupported:
            break
        case .idle(let lastFailure), .heldOff(_, _, let lastFailure):
            move(to: .heldOff(until: refusalEnds(), error: .enrolmentRefused(code: "revoked"), lastFailure: lastFailure))
        case .enrolling, .enrolled:
            move(to: .heldOff(until: refusalEnds(), error: .enrolmentRefused(code: "revoked"), lastFailure: nil))
        }
        try writeRefusal(code: "revoked")
    }

    /// A request challenge for the authenticator: the one the enrolment
    /// returned, if it is still fresh by the monotonic clock, else a new one
    /// from the server.
    public func requestChallenge() async throws(AppAttestError) -> AppAttestChallenge {
        if let held = firstRequestChallenge {
            firstRequestChallenge = nil
            if ambient.clock.now < held.arrived.advanced(by: held.challenge.lifetime) { return held.challenge }
        }
        do throws(AppAttestServerError) {
            return try await server.challenge(for: .requests)
        } catch {
            switch error {
            case .unreachable(let decision, _): throw .serverUnavailable(decision)
            case .refused: throw .serverUnavailable(.stop)
            }
        }
    }

    // MARK: Enrolment

    private func beginEnrolment() -> EnrolmentFlight {
        let flight = EnrolmentFlight()
        // The task waits for this actor, so it cannot finish before the phase names it.
        let work = Task.owned(in: ambient) { [self] in
            let (outcome, holdOff) = await self.enrol(flight)
            await self.finish(flight, outcome, holdOff: holdOff)
        }
        phase = .enrolling(flight, work: work)
        return flight
    }

    private func finish(_ flight: EnrolmentFlight, _ outcome: EnrolmentFlight.Outcome, holdOff: EnrolmentProgress.HoldOff?) {
        guard left(flight) == nil else { return }
        switch outcome {
        case .success(let key):
            phase = .enrolled(key)
        case .failure(let error):
            phase = holdOff.map { .heldOff(until: $0.until, error: $0.error, lastFailure: $0.error) } ?? .idle(lastFailure: error)
        }
        flight.finish(outcome)
    }

    /// Moves to `next`. An enrolment in flight is left: its work is
    /// cancelled, can no longer touch the record, and its waiters get what
    /// `next` says.
    private func move(to next: Phase) {
        let before = phase
        phase = next
        guard case .enrolling(let flight, let work) = before, let error = left(flight) else { return }
        work.cancel()
        lastLeftWork = work
        flight.finish(.failure(error))
    }

    /// What `flight`'s waiters get once the attester has left it, or `nil`
    /// while it is still the enrolment in flight.
    private func left(_ flight: EnrolmentFlight) -> AppAttestError? {
        switch phase {
        case .enrolling(let current, _) where current === flight: nil
        case .heldOff(_, let error, _): error
        case .unsupported: .unsupported(.device)
        case .idle, .enrolling, .enrolled: .cancelled
        }
    }

    private func stillIn(_ flight: EnrolmentFlight) throws(AppAttestError) {
        if let error = left(flight) { throw error }
    }

    /// One enrolment, from the phase on record, within its timeout, and the
    /// hold-off it ended in, if any.
    private func enrol(_ flight: EnrolmentFlight) async -> (EnrolmentFlight.Outcome, EnrolmentProgress.HoldOff?) {
        let clock = ambient.clock
        let started = clock.now
        let deadline = started.advanced(by: policy.enrolmentTimeout)
        let progress = EnrolmentProgress()
        let outcome = await withTimeout(policy.enrolmentTimeout, clock: clock, label: "app-attest enrolment") {
            () async -> Result<EnrolmentProgress.Enrolled, AppAttestError> in
            do throws(AppAttestError) {
                return .success(try await self.steps(of: flight, until: deadline, progress: progress))
            } catch {
                return .failure(error)
            }
        }
        let holdOff = progress.holdOff
        let reported = left(flight) == nil
        switch outcome {
        case .success(let enrolled):
            if reported {
                AppAttestEvents.enrolled(
                    account: account, took: started.duration(to: clock.now), keys: enrolled.keysTried, replaced: enrolled.replaced)
            }
            return (.success(enrolled.key), nil)
        case .failure(let failure):
            // A refusal is the answer, whatever else ended the steps: phase and waiters agree.
            let error = holdOff?.error ?? failure
            if reported {
                AppAttestEvents.enrolmentFailed(error, account: account, retryIn: holdOff.map { clock.now.duration(to: $0.until) })
            }
            return (.failure(error), holdOff)
        }
    }

    /// The steps of design/29's Enrolment, each written before the next, and
    /// each written only while `flight` is the enrolment in flight.
    private func steps(of flight: EnrolmentFlight, until deadline: AnyClock.Instant, progress: EnrolmentProgress)
        async throws(AppAttestError) -> EnrolmentProgress.Enrolled
    {
        var stage = try readRecord()
        let startingKey = stage?.key
        var keysTried = switch stage {
        case .generated, .attesting, .attested: 1
        case .enrolled, .refused, nil: 0
        }
        var backoff = policy.unavailableBackoff.makeStepper(random: ambient.random.generator())
        let backoffStarted = ambient.clock.now
        var systemFailures = 0
        func done(_ key: String) -> EnrolmentProgress.Enrolled {
            // It replaced one if it is not the key on record when it began,
            // or if this process found a key dead (whose record went with it).
            EnrolmentProgress.Enrolled(
                key: AppAttestKeyID(base64: key), keysTried: max(keysTried, 1),
                replaced: startingKey.map { $0 != key } ?? !deadKeys.isEmpty)
        }
        /// Writes `next`, unless its key was discarded meanwhile: then
        /// nothing is written, and the steps begin again from a new key.
        func save(_ next: AppAttestRecord.Stage) throws(AppAttestError) -> AppAttestRecord.Stage? {
            try stillIn(flight)
            if let key = next.key, deadKeys.contains(key) { return nil }
            try write(next)
            return next
        }
        func erase() throws(AppAttestError) {
            try stillIn(flight)
            try deleteRecord()
        }
        func refuse(_ refusal: AppAttestError, code: String) throws(AppAttestError) {
            try stillIn(flight)
            progress.held(until: refusalEnds(), error: refusal)
            do throws(AppAttestError) {
                try writeRefusal(code: code)
            } catch {
                AppAttestEvents.refusalUnkept(error, refusal: refusal, account: account)
            }
        }
        while true {
            try stillIn(flight)
            if Task.isCancelled { throw progress.timedOut }
            guard let current = stage else {
                guard keysTried < policy.keysPerEnrolment else {
                    AppAttestEvents.keyRefused(account: account)
                    try refuse(.keyRefused, code: "key_refused")
                    throw .keyRefused
                }
                keysTried += 1
                let key = try await generateKey()
                stage = try save(.generated(key: key))
                continue
            }
            switch current {
            case .enrolled(let key):
                return done(key)

            case .refused(let code, let until):
                let now = ambient.wallClock.now
                if now < until, now.duration(to: until) <= policy.refusedRetryAfter {
                    let error: AppAttestError = code == "key_refused" ? .keyRefused : .enrolmentRefused(code: code)
                    progress.held(until: ambient.clock.now.advanced(by: now.duration(to: until)), error: error)
                    throw error
                }
                try erase()
                stage = nil

            case .generated(let key):
                let next = AppAttestRecord.Stage.attesting(key: key, challenge: try await enrolmentChallenge(), at: ambient.wallClock.now)
                stage = try save(next)

            case .attesting(let key, let challenge, let arrived):
                // Measured by the wall clock from the arrival on record: the
                // record outlives the process. A wrong clock costs at worst a
                // server refusal of an expired challenge.
                if arrived.duration(to: ambient.wallClock.now) > challenge.lifetime {
                    let next = AppAttestRecord.Stage.attesting(key: key, challenge: try await enrolmentChallenge(), at: ambient.wallClock.now)
                    stage = try save(next)
                    continue
                }
                let hash = Array(SHA256.hash(data: challenge.bytes))
                let result: Result<Data, any Error>
                do {
                    result = .success(try await service.attestKey(key, clientDataHash: Data(hash)))
                } catch {
                    result = .failure(error)
                }
                switch result {
                case .success(let attestation):
                    progress.reached()
                    let next = AppAttestRecord.Stage.attested(key: key, challenge: challenge, attestation: Array(attestation))
                    stage = try save(next)
                case .failure(let error):
                    switch DeviceCheckFailure(error) {
                    case .invalidKey:
                        // Spent: already attested (a crash after `attestKey`),
                        // or rejected. A new key, within keysPerEnrolment.
                        try erase()
                        stage = nil
                    case .serverUnavailable:
                        progress.unreachable()
                        // The same key and hash, after the backoff, while the
                        // enrolment lasts; past the challenge's lifetime the
                        // loop replaces the challenge and keeps the key.
                        guard let delay = backoff.next(elapsed: backoffStarted.duration(to: ambient.clock.now)),
                              ambient.clock.now.advanced(by: delay) < deadline else { throw .serviceUnavailable }
                        AppAttestEvents.serviceUnavailable(account: account, retryIn: delay)
                        do {
                            try await Ambient.sleep(for: delay)
                        } catch {
                            throw progress.timedOut
                        }
                    case .systemFailure:
                        systemFailures += 1
                        if systemFailures >= policy.systemFailureAttempts { throw .systemFailure }
                    case .unsupported:
                        markUnsupported()
                        throw .unsupported(.device)
                    case .invalidInput:
                        AppAttestEvents.invalidInput(operation: "attestKey", account: account)
                        throw .invalidInput
                    case .other:
                        throw .systemFailure
                    }
                }

            case .attested(let key, let challenge, let attestation):
                let first: AppAttestChallenge?
                do throws(AppAttestServerError) {
                    first = try await server.enrol(AppAttestKeyID(base64: key), attestation: attestation, challenge: challenge)
                } catch {
                    switch error {
                    case .refused(let code) where code == "challenge_expired" || code == "challenge_used":
                        // The attestation names that challenge, and the key
                        // cannot be attested again: a new key.
                        try erase()
                        stage = nil
                        continue
                    case .refused(let code):
                        try refuse(.enrolmentRefused(code: code), code: code)
                        throw .enrolmentRefused(code: code)
                    case .unreachable(let decision, _):
                        throw .serverUnavailable(decision)
                    }
                }
                guard try save(.enrolled(key: key)) != nil else {
                    stage = nil
                    continue
                }
                if let first { firstRequestChallenge = (first, ambient.clock.now) }
                return done(key)
            }
        }
    }

    private func enrolmentChallenge() async throws(AppAttestError) -> AppAttestChallenge {
        do throws(AppAttestServerError) {
            return try await server.challenge(for: .enrolment)
        } catch {
            switch error {
            case .unreachable(let decision, _): throw .serverUnavailable(decision)
            case .refused(let code): throw .enrolmentRefused(code: code)
            }
        }
    }

    private func generateKey() async throws(AppAttestError) -> String {
        var systemFailures = 0
        while true {
            if Task.isCancelled { throw .timedOut }
            do {
                return try await service.generateKey()
            } catch {
                switch DeviceCheckFailure(error) {
                case .systemFailure:
                    systemFailures += 1
                    if systemFailures >= policy.systemFailureAttempts { throw .systemFailure }
                case .unsupported:
                    markUnsupported()
                    throw .unsupported(.device)
                case .invalidInput:
                    AppAttestEvents.invalidInput(operation: "generateKey", account: account)
                    throw .invalidInput
                case .invalidKey, .serverUnavailable, .other:
                    throw .systemFailure
                }
            }
        }
    }

    // MARK: State

    private func requireSupport() throws(AppAttestError) {
        if case .unsupported(let reason) = availability { throw .unsupported(reason) }
        if case .unsupported = phase { throw .unsupported(.device) }
    }

    private func markUnsupported() {
        move(to: .unsupported)
        if !reportedUnsupported {
            reportedUnsupported = true
            AppAttestEvents.unsupported(.device, account: account)
        }
    }

    /// The device's key is gone: forget it if it is still the current key.
    private func invalidate(_ key: AppAttestKeyID) throws(AppAttestError) {
        guard !deadKeys.contains(key.base64) else { return }
        deadKeys.insert(key.base64)
        forgetIfEnrolled(key)
        AppAttestEvents.keyInvalidated(account: account)
        try deleteRecord(ifItNames: key)
    }

    private func forgetIfEnrolled(_ key: AppAttestKeyID) {
        if case .enrolled(key) = phase { phase = .idle(lastFailure: nil) }
    }

    /// When a refusal made now ends, by the monotonic clock: nothing is
    /// enrolled until ``AppAttestPolicy/refusedRetryAfter`` has passed.
    private func refusalEnds() -> AnyClock.Instant {
        ambient.clock.now.advanced(by: policy.refusedRetryAfter)
    }

    /// Writes a refusal on the record, for the next launch to honour.
    private func writeRefusal(code: String) throws(AppAttestError) {
        try write(.refused(code: code, until: ambient.wallClock.now + policy.refusedRetryAfter))
    }

    // MARK: The record

    /// The record on file, or `nil`: none, one that does not decode or lacks
    /// what its phase needs, or one naming a key this process found dead.
    /// A locked store throws, and is never a reason to generate a key.
    private func readRecord() throws(AppAttestError) -> AppAttestRecord.Stage? {
        guard let stage = try storedRecord() else { return nil }
        if let key = stage.key, deadKeys.contains(key) { return nil }
        return stage
    }

    /// The record as stored, whatever key it names; `nil` as for ``readRecord()``.
    private func storedRecord() throws(AppAttestError) -> AppAttestRecord.Stage? {
        let data: Data?
        do throws(SecretStoreError) {
            data = try secrets.get(recordKey)
        } catch {
            throw .keychain(error)
        }
        guard let data else { return nil }
        // A record that does not decode is no record: its key cannot be used
        // without the rest, and the next write replaces it.
        let decoded: AppAttestRecord
        do {
            decoded = try JSONDecoder().decode(AppAttestRecord.self, from: data)
        } catch {
            return nil
        }
        return decoded.stage
    }

    /// Deletes the record if it is `key`'s: a record another enrolment wrote
    /// since is not this key's to delete.
    private func deleteRecord(ifItNames key: AppAttestKeyID) throws(AppAttestError) {
        if try storedRecord()?.key == key.base64 { try deleteRecord() }
    }

    private func write(_ stage: AppAttestRecord.Stage) throws(AppAttestError) {
        let data = try AppAttestRecord(stage).encoded()
        do throws(SecretStoreError) {
            try secrets.set(data, for: recordKey)
        } catch {
            throw .keychain(error)
        }
    }

    private func deleteRecord() throws(AppAttestError) {
        do throws(SecretStoreError) {
            try secrets.delete(recordKey)
        } catch {
            throw .keychain(error)
        }
    }

    /// What a caller that leaves gets: its deadline, or its cancellation.
    private static func leaving() -> AppAttestError {
        CancellationCause.current == .deadline || Deadline.current?.hasPassed == true ? .timedOut : .cancelled
    }
}

/// What the steps of one enrolment have learnt, for its timeout to report.
final class EnrolmentProgress: Sendable {
    struct Enrolled: Sendable {
        var key: AppAttestKeyID
        var keysTried: Int
        var replaced: Bool
    }

    /// No enrolment until `until` (monotonic): each call fails with `error`.
    struct HoldOff: Sendable {
        var until: AnyClock.Instant
        var error: AppAttestError
    }

    private struct State {
        /// The last call to Apple's service could not reach it: a timeout
        /// then is Apple's service being unavailable, not the enrolment
        /// being slow.
        var unavailable = false
        var holdOff: HoldOff?
    }

    private let state = Mutex(State())

    func unreachable() { state.withLock { $0.unavailable = true } }
    func reached() { state.withLock { $0.unavailable = false } }
    func held(until: AnyClock.Instant, error: AppAttestError) { state.withLock { $0.holdOff = HoldOff(until: until, error: error) } }

    var holdOff: HoldOff? { state.withLock { $0.holdOff } }
    var timedOut: AppAttestError { state.withLock { $0.unavailable } ? .serviceUnavailable : .timedOut }
}

/// The platform facts ``AppAttester/availability`` is decided from.
struct AppAttestPlatform: Sendable {
    var isSimulator: Bool
    var isMac: Bool
    var isAppExtension: Bool
    var isWatch: Bool

    static var current: AppAttestPlatform {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        #if os(macOS) || targetEnvironment(macCatalyst)
        let mac = true
        #else
        let mac = ProcessInfo.processInfo.isiOSAppOnMac
        #endif
        #if os(watchOS)
        let watch = true
        #else
        let watch = false
        #endif
        return AppAttestPlatform(
            isSimulator: simulator, isMac: mac, isAppExtension: Bundle.main.bundlePath.hasSuffix(".appex"), isWatch: watch)
    }
}

/// How a DeviceCheck call failed, as design/29's table reads it.
enum DeviceCheckFailure {
    case systemFailure, unsupported, invalidInput, invalidKey, serverUnavailable, other

    init(_ error: any Error) {
        if let error = error as? DCError {
            switch error.code {
            case .unknownSystemFailure: self = .systemFailure
            case .featureUnsupported: self = .unsupported
            case .invalidInput: self = .invalidInput
            case .invalidKey: self = .invalidKey
            case .serverUnavailable: self = .serverUnavailable
            @unknown default: self = .other
            }
            return
        }
        // Another domain: Foundation's table (design/05) says whether it is
        // transient; a transient one is retried as a system failure is.
        if let error = error as? URLError {
            self = error.retryDecision == .stop ? .other : .systemFailure
        } else if let error = error as? POSIXError {
            self = error.retryDecision == .stop ? .other : .systemFailure
        } else {
            self = .other
        }
    }
}

/// The attester's events (design/29, Events). Accounts are private; key ids,
/// challenges, attestations and assertions are never recorded.
enum AppAttestEvents {
    static let label = "app-attest"

    static func enrolled(account: String, took: Duration, keys: Int, replaced: Bool) {
        Ambient.record(Event("attest.enrolled", level: .info, label: label, fields: [
            .init("account", .string(account), privacy: .private),
            .init("duration", .duration(took)),
            .init("keys", .int(keys)),
            .init("replaced", .bool(replaced)),
        ]))
    }

    static func enrolmentFailed(_ error: AppAttestError, account: String, retryIn: Duration?) {
        var fields: [Event.Field] = [
            .init("account", .string(account), privacy: .private),
            .init("code", .string(error.code), privacy: .public),
        ]
        if let retryIn { fields.append(.init("retry_in", .duration(retryIn))) }
        Ambient.record(Event("attest.enrolment_failed", level: .warning, label: label, fields: fields))
    }

    static func serviceUnavailable(account: String, retryIn: Duration) {
        Ambient.record(Event("attest.service_unavailable", level: .notice, label: label, fields: [
            .init("account", .string(account), privacy: .private),
            .init("retry_in", .duration(retryIn)),
        ]))
    }

    static func keyInvalidated(account: String) {
        Ambient.record(Event("attest.key_invalidated", level: .notice, label: label, fields: [
            .init("account", .string(account), privacy: .private),
        ]))
    }

    static func refusalUnkept(_ failure: AppAttestError, refusal: AppAttestError, account: String) {
        let keychain = if case .keychain(let error) = failure { error.description } else { failure.code }
        Ambient.record(Event("attest.refusal_unkept", level: .warning, label: label, fields: [
            .init("account", .string(account), privacy: .private),
            .init("code", .string(refusal.code), privacy: .public),
            .init("keychain", .string(keychain), privacy: .public),
        ]))
    }

    static func keyRefused(account: String) {
        Ambient.record(Event("attest.key_refused", level: .error, label: label, fields: [
            .init("account", .string(account), privacy: .private),
        ]))
    }

    static func unsupported(_ reason: AppAttestUnsupported, account: String) {
        Ambient.record(Event("attest.unsupported", level: .notice, label: label, fields: [
            .init("account", .string(account), privacy: .private),
            .init("reason", .string(reason.rawValue), privacy: .public),
        ]))
    }

    static func invalidInput(operation: String, account: String) {
        Ambient.record(Event("attest.invalid_input", level: .error, label: label, fields: [
            .init("account", .string(account), privacy: .private),
            .init("operation", .string(operation), privacy: .public),
        ]))
    }
}
#endif
