#if canImport(DeviceCheck) && canImport(CryptoKit)
internal import Foundation
internal import Stoic
internal import Synchronization

struct AppAttestRecord: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case generated, attesting, attested, enrolled, refused
    }

    enum Stage: Equatable, Sendable {
        case generated(key: String)
        case attesting(key: String, challenge: AppAttestChallenge, at: Moment)
        case attested(key: String, challenge: AppAttestChallenge, attestation: [UInt8])
        case enrolled(key: String)
        case refused(code: String, until: Moment)

        var key: String? {
            switch self {
            case .generated(let key), .attesting(let key, _, _), .attested(let key, _, _), .enrolled(let key): key
            case .refused: nil
            }
        }
    }

    var v = 1
    var phase: Phase
    var key: String?
    var challenge: String?
    var lifetime: Int64?
    var challengeAt: Moment?
    var attestation: String?
    var until: Moment?
    var code: String?

    var stage: Stage? {
        guard v == 1 else { return nil }
        switch phase {
        case .generated:
            return key.map { .generated(key: $0) }
        case .attesting:
            guard let key, let challenge = heldChallenge, let challengeAt else { return nil }
            return .attesting(key: key, challenge: challenge, at: challengeAt)
        case .attested:
            guard let key, let challenge = heldChallenge, let attestation = heldAttestation else { return nil }
            return .attested(key: key, challenge: challenge, attestation: attestation)
        case .enrolled:
            return key.map { .enrolled(key: $0) }
        case .refused:
            guard let code, let until else { return nil }
            return .refused(code: code, until: until)
        }
    }

    private var heldChallenge: AppAttestChallenge? {
        guard let challenge, let bytes = Data(base64Encoded: challenge), let lifetime else { return nil }
        return AppAttestChallenge(bytes: Array(bytes), lifetime: .seconds(lifetime))
    }

    private var heldAttestation: [UInt8]? {
        attestation.flatMap { Data(base64Encoded: $0) }.map(Array.init)
    }

    func encoded() throws(AppAttestError) -> Data {
        do {
            return try JSONEncoder().encode(self)
        } catch {
            throw .keychain(.invalidValue)
        }
    }
}

extension AppAttestRecord {
    init(_ stage: Stage) {
        switch stage {
        case .generated(let key):
            self.init(phase: .generated, key: key)
        case .attesting(let key, let challenge, let moment):
            self.init(phase: .attesting, key: key, challenge: Data(challenge.bytes).base64EncodedString(),
                      lifetime: challenge.lifetime.components.seconds, challengeAt: moment)
        case .attested(let key, let challenge, let attestation):
            self.init(phase: .attested, key: key, challenge: Data(challenge.bytes).base64EncodedString(),
                      lifetime: challenge.lifetime.components.seconds, attestation: Data(attestation).base64EncodedString())
        case .enrolled(let key):
            self.init(phase: .enrolled, key: key)
        case .refused(let code, let until):
            self.init(phase: .refused, until: until, code: code)
        }
    }
}

final class EnrolmentFlight: Sendable {
    typealias Outcome = Result<AppAttestKeyID, AppAttestError>
    private typealias Waiter = CheckedContinuation<Outcome?, Never>

    private enum Progress {
        case flying(waiters: [Int: Waiter], cancelled: Set<Int>)
        case finished(Outcome)
    }

    private struct State {
        var progress = Progress.flying(waiters: [:], cancelled: [])
        var next = 0
    }

    private let state = Mutex(State())

    var waiterCount: Int {
        state.withLock { state in
            if case .flying(let waiters, _) = state.progress { waiters.count } else { 0 }
        }
    }

    func finish(_ outcome: Outcome) {
        let waiters = state.withLock { state -> [Waiter] in
            guard case .flying(let waiters, _) = state.progress else { return [] }
            state.progress = .finished(outcome)
            return Array(waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: outcome) }
    }

    func wait() async -> Outcome? {
        let id = state.withLock { state -> Int in
            defer { state.next += 1 }
            return state.next
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                let now = state.withLock { state -> Outcome?? in
                    switch state.progress {
                    case .finished(let outcome):
                        return .some(outcome)
                    case .flying(var waiters, var cancelled):
                        defer { state.progress = .flying(waiters: waiters, cancelled: cancelled) }
                        if cancelled.remove(id) != nil { return .some(nil) }
                        waiters[id] = continuation
                        return nil
                    }
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard case .flying(var waiters, var cancelled) = state.progress else { return nil }
                defer { state.progress = .flying(waiters: waiters, cancelled: cancelled) }
                if let waiter = waiters.removeValue(forKey: id) { return waiter }
                cancelled.insert(id)
                return nil
            }
            waiter?.resume(returning: nil)
        }
    }
}
#endif
