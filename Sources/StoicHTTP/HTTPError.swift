public import Foundation
public import Stoic
public import StoicSchema
internal import StoicFoundation

/// Why a request failed, as one typed value.
///
/// Each case says how many ``attempts`` were made, which is how a caller (or
/// a test) tells "failed at once" from "failed after retrying": an attempt is
/// one request that reached the transport. A request the breaker, the
/// bulkhead or the deadline turned away before it was ever sent has made
/// none.
///
/// A caller that is cancelled gets `CancellationError`, not an `HTTPError`:
/// cancellation is not a failure of the request, and is never wrapped.
public enum HTTPError: Error, Hashable, Sendable, CustomStringConvertible {
    /// The server answered with a status outside 2xx. `excerpt` is the start
    /// of the body (at most ``HTTPPolicy/errorExcerptBytes`` bytes), where
    /// APIs put their explanation; `retryAfter` is the server's `Retry-After`
    /// as sent, before the policy capped it. `keyed` says the request carried
    /// an `Idempotency-Key`, which is what makes a `409` or `425` "in
    /// progress" rather than a refusal (``retryDecision``). It is `false` for
    /// a `409` when ``HTTPPolicy/keyedConflictIsInProgress`` is off: the
    /// policy has said that this server's `409` is a refusal, and the error
    /// carries that reading to whatever retries around the client.
    case status(Int, excerpt: String, retryAfter: Duration?, keyed: Bool = false, attempts: Int)

    /// The request did not complete: the network failed in the way `code`
    /// names.
    case transport(URLError.Code, attempts: Int)

    /// The last attempt (number `attempt`) did not finish within
    /// ``HTTPPolicy/attemptTimeout``.
    case timedOut(attempt: Int)

    /// The response body was longer than ``HTTPPolicy/maxResponseBytes``; the
    /// transfer was cancelled when it passed `limit`. Never retried.
    case responseTooLarge(limit: Int, attempts: Int)

    /// The body did not match the schema: every issue, with its path. Never
    /// retried, because asking again will not change the server's mind.
    case decoding(ValidationFailure, attempts: Int)

    /// A policy turned the request away: the breaker is open
    /// (`circuit_open`), the bulkhead is full (`bulkhead_full`), the host's
    /// rate limit would make the request wait too long or the queue is full
    /// (`rate_limited`), the retry budget is spent (`budget_exhausted`), or
    /// the deadline passed, or would pass before the next attempt could
    /// finish (`deadline_exceeded`). A rejection that carries a
    /// `Rejection.retryAfter` says when to try again.
    case rejected(Rejection, attempts: Int)

    /// The server answered `401` and the client's reauthentication hook
    /// (``HTTPClient/init(base:policy:transport:headers:label:reauthenticate:)``)
    /// failed, so the request was not replayed. `status` is the 401; the
    /// hook's own error is not kept (it may hold a credential), only its type
    /// is recorded, in the `http.reauthenticate_failed` event. A `401` that
    /// the *replay* got is an ordinary ``status(_:excerpt:retryAfter:keyed:attempts:)``:
    /// the hook runs at most once per request.
    case reauthenticationFailed(status: Int, attempts: Int)

    /// The server redirected the request and the client would not follow
    /// (``RedirectRefusal`` says why). `status` and `location` are the
    /// redirect's, `location` as the server sent it: a caller that wants to
    /// follow it some other way (an OAuth callback on an app's own scheme)
    /// reads it here. It may hold a token, so ``description`` never shows it.
    /// Never retried: the server will redirect the same way again.
    case redirectRefused(RedirectRefusal, status: Int, location: String, attempts: Int)

    /// The client's ``HTTPAuthenticator`` could not authenticate the request
    /// (its `prepare` or `authenticate` threw), or refused the response
    /// (``HTTPAuthenticatorVerdict/refuse(_:)``). It classifies as the
    /// authenticator's error says, and claims ``neverReachedBackend`` when no
    /// request had been sent (`attempts` is 0). The reauthentication hook does
    /// not run for it.
    case authenticationFailed(HTTPAuthenticationError, attempts: Int)

    /// Why the client did not follow a redirect.
    public enum RedirectRefusal: String, Sendable, Hashable {
        /// The request was `https` and the `Location` is `http`: following it
        /// would send the request, and anything in it, in the clear.
        case downgrade
        /// The request had already followed ``HTTPPolicy/maxRedirects``.
        case limit
        /// The `Location` is not an `http` or `https` URL.
        case invalidLocation = "invalid_location"
    }

    /// How many requests reached the transport before this failure.
    public var attempts: Int {
        switch self {
        case .status(_, _, _, _, let attempts), .transport(_, let attempts), .responseTooLarge(_, let attempts),
             .decoding(_, let attempts), .rejected(_, let attempts), .reauthenticationFailed(_, let attempts),
             .redirectRefused(_, _, _, let attempts), .authenticationFailed(_, let attempts):
            attempts
        case .timedOut(let attempt):
            attempt
        }
    }

    /// Whether the client retried before giving up.
    public var wasRetried: Bool { attempts > 1 }

    /// The status code, for ``status(_:excerpt:retryAfter:keyed:attempts:)``.
    public var statusCode: Int? {
        if case .status(let code, _, _, _, _) = self { code } else { nil }
    }

    /// The rejection, for ``rejected(_:attempts:)``.
    public var rejection: Rejection? {
        if case .rejected(let rejection, _) = self { rejection } else { nil }
    }

    /// A summary with no body, URL or issue text: safe for a log.
    public var description: String {
        let tries = attempts == 1 ? "1 attempt" : "\(attempts) attempts"
        switch self {
        case .status(let code, _, _, _, _): return "HTTP \(code) after \(tries)"
        case .transport(let code, _): return "transport error \(code.rawValue) after \(tries)"
        case .timedOut: return "timed out on attempt \(attempts)"
        case .responseTooLarge(let limit, _): return "response larger than \(limit) bytes after \(tries)"
        case .decoding(let failure, _): return "response did not match its schema (\(failure.errors.count) errors) after \(tries)"
        case .rejected(let rejection, _): return "rejected: \(rejection) after \(tries)"
        case .reauthenticationFailed(let status, _): return "HTTP \(status), and reauthenticating failed, after \(tries)"
        case .redirectRefused(let refusal, let status, _, _): return "HTTP \(status) redirect not followed (\(refusal.rawValue)) after \(tries)"
        case .authenticationFailed(let error, _): return "\(error) after \(tries)"
        }
    }
}

extension HTTPError: Retryable {
    public var retryDecision: RetryDecision {
        switch self {
        case .status(let code, _, let retryAfter, let keyed, _):
            if keyed, InProgress.statuses.contains(code) {
                return .retryAfter(max(InProgress.minimumWait, retryAfter ?? .zero))
            }
            guard HTTPPolicy.defaultRetryStatuses.contains(code) else { return .stop }
            return retryAfter.map(RetryDecision.retryAfter) ?? .retry
        case .transport(let code, _):
            return URLError(code).retryDecision
        case .timedOut:
            return .retry
        case .responseTooLarge, .decoding, .reauthenticationFailed, .redirectRefused:
            return .stop
        case .authenticationFailed(let error, _):
            return error.retryDecision
        case .rejected(let rejection, _):
            switch rejection.reason {
            case .circuitOpen, .bulkheadFull, .rateLimited:
                return rejection.retryAfter.map(RetryDecision.retryAfter) ?? .retry
            default:
                return .stop
            }
        }
    }

    public var neverReachedBackend: Bool {
        switch self {
        case .transport(let code, let attempts):
            attempts <= 1 && URLError(code).neverReachedBackend
        case .rejected(_, let attempts), .authenticationFailed(_, let attempts):
            attempts == 0
        case .status, .timedOut, .responseTooLarge, .decoding, .reauthenticationFailed, .redirectRefused:
            false
        }
    }
}

enum InProgress {
    static let statuses: Set<Int> = [409, 425]
    static let minimumWait: Duration = .seconds(1)
}

enum AttemptError: Error, Sendable, CustomStringConvertible {
    case status(code: Int, excerpt: String, retryAfter: Duration?, verdict: RetryDecision?)
    case transport(URLError.Code)
    case timedOut
    case tooLarge(limit: Int)
    case cancelled
    case authentication(AuthenticationStop)

    var countsAgainstHost: Bool {
        switch self {
        case .status(let code, _, _, _):
            return code >= 500
        case .timedOut:
            return true
        case .transport(let code):
            switch code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .cancelled:
                return false
            default:
                return URLError(code).retryDecision != .stop
            }
        case .tooLarge, .cancelled, .authentication:
            return false
        }
    }

    func decision(policy: HTTPPolicy, safeToRepeat: Bool, keyed: Bool) -> RetryDecision {
        guard safeToRepeat else { return .stop }
        switch self {
        case .status(let code, _, let retryAfter, let verdict):
            let inProgress = keyed && InProgress.statuses.contains(code) && (code != 409 || policy.keyedConflictIsInProgress)
            var decision: RetryDecision
            switch verdict {
            case .stop?:
                return .stop
            case .retryAfter(let wait)?:
                decision = .retryAfter(min(wait, policy.maxRetryAfter))
            case .retry?, nil:
                if verdict == nil, !inProgress, !policy.retryStatuses.contains(code) { return .stop }
                decision = retryAfter.map { .retryAfter(min($0, policy.maxRetryAfter)) } ?? .retry
            }
            guard inProgress else { return decision }
            if case .retryAfter(let wait) = decision { return .retryAfter(max(wait, InProgress.minimumWait)) }
            return .retryAfter(InProgress.minimumWait)
        case .transport(let code):
            return URLError(code).retryDecision
        case .timedOut:
            return .retry
        case .tooLarge, .cancelled, .authentication:
            return .stop
        }
    }

    var description: String { reason }

    var reason: String {
        switch self {
        case .status(let code, _, _, _): "status_\(code)"
        case .transport(let code): "transport_\(code.rawValue)"
        case .timedOut: "timed_out"
        case .tooLarge: "too_large"
        case .cancelled: "cancelled"
        case .authentication(.failed): "authentication_failed"
        case .authentication(.refused): "authentication_refused"
        case .authentication(.replay): "authentication_replay"
        }
    }

    init(classifying error: any Error) {
        switch error {
        case let transport as HTTPTransportError:
            switch transport {
            case .responseTooLarge(let limit): self = .tooLarge(limit: limit)
            }
        case is CancellationError:
            self = Task.isCancelled ? .cancelled : .transport(.cancelled)
        case let url as URLError:
            switch url.code {
            case .cancelled: self = Task.isCancelled ? .cancelled : .transport(.cancelled)
            case .timedOut: self = .timedOut
            default: self = .transport(url.code)
            }
        default:
            self = .transport(.unknown)
        }
    }
}

enum AuthenticationStop: Sendable {
    case failed(HTTPAuthenticationError)
    case refused(HTTPAuthenticationError)
    case replay
}
