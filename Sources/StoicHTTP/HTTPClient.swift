public import Foundation
public import Stoic
public import StoicSchema
internal import Synchronization

/// A client for one API, with the resilience a careful team would write by
/// hand and rarely does.
///
///     let api = HTTPClient(base: URL(string: "https://api.example.com")!)
///     let user = try await api.send(.get("/users/42"), decoding: User.schema)
///     try await api.send(.post("/orders", json: order.encoded), idempotencyKey: order.key)
///
/// Every request goes through, for its host and in this order: the caller's
/// deadline, retry, a circuit breaker, a rate limit (if the policy has one), a
/// bulkhead, a timeout for the attempt, the transport (design/19). The
/// breaker, rate limit and bulkhead are kept by the client, one set per host,
/// so a dead host cannot use up the app's connections or slow the healthy
/// ones.
///
/// - Only what is safe to repeat is repeated: `GET`, `HEAD`, `OPTIONS`,
///   `PUT` and `DELETE`, and `POST` or `PATCH` carrying an idempotency key,
///   sent as `Idempotency-Key`, the same on every attempt.
/// - A retry inside another retry's attempt makes one attempt (the default
///   of Stoic's `retry`): whoever retries around the client owns the retrying.
/// - Inside a live attempt of a declared operation's `perform` (design/22),
///   the client makes one attempt and skips its own retry, breaker, bulkhead
///   and rate limit: the operation is that backend's retry layer, and the
///   client is the transport and the classification of what it saw.
/// - Cancelling the caller cancels the request and throws
///   `CancellationError`; the caller's deadline is honoured at every stage,
///   and a wait that would outlast it is not started.
/// - The breaker and bulkhead measure time on the ambient clock in force when
///   a host is first used, like every Stoic breaker.
/// - Redirects are followed by the client, not the transport, each hop
///   through its own host's policies: never from `https` to `http`, never
///   past ``HTTPPolicy/maxRedirects``, and with no credential, client header
///   or idempotency key once a redirect leaves the request's origin.
public final class HTTPClient: Sendable {
    /// Requests with a path are resolved against this URL. Its own path is
    /// kept: a base of `https://example.com/v1` and a path of `/users` is
    /// `https://example.com/v1/users`.
    public let base: URL
    public let policy: HTTPPolicy
    /// Names the client in events, as `"<label> <host>"`.
    public let label: String

    private let transport: any HTTPTransport
    private let defaultHeaders: HTTPHeaders
    private let hosts = Mutex(HostTable())
    private let flights: SingleFlight<FlightKey, Delivered, FlightFailure>
    private let reauthenticate: (@Sendable () async throws -> HTTPHeaders)?
    private let credentials = Mutex(Credentials())
    private let refreshes: SingleFlight<Int, Void, ReauthenticationFailure>
    private let authenticator: (any HTTPAuthenticator)?

    /// - Parameters:
    ///   - base: The API's URL.
    ///   - policy: The resilience settings; ``HTTPPolicy/standard`` by default.
    ///   - transport: How requests reach the network; a ``URLSessionTransport``
    ///     by default, a ``ScriptedTransport`` in tests.
    ///   - headers: Sent with every request to the base URL's origin (and
    ///     only to it: an absolute URL on another host never receives them,
    ///     nor does a redirect once it has left that origin, so a token
    ///     cannot leak to a host the caller merely linked to, or was sent to).
    ///   - label: Names the client in events.
    ///   - reauthenticate: Runs when a request to the base URL's origin is
    ///     answered `401`, and returns the headers to send from then on (a new
    ///     `Authorization`), which replace the same-named ones in `headers`.
    ///     The request is then sent once more with them; if that is `401`
    ///     too, the `401` is the answer. See "Reauthentication" below.
    public init(
        base: URL,
        policy: HTTPPolicy = .standard,
        transport: any HTTPTransport = URLSessionTransport(),
        headers: HTTPHeaders = [:],
        label: String = "http",
        reauthenticate: (@Sendable () async throws -> HTTPHeaders)? = nil
    ) {
        self.base = base
        self.policy = policy
        self.transport = transport
        self.defaultHeaders = headers
        self.label = label
        self.flights = SingleFlight(label: "\(label) coalesced")
        self.reauthenticate = reauthenticate
        self.refreshes = SingleFlight(label: "\(label) reauthentication")
        self.authenticator = nil
    }

    /// A client whose requests to the base URL's origin are authenticated by
    /// `authenticator`: a signature or proof of possession added to every
    /// attempt (design/29). The other parameters are as for
    /// ``init(base:policy:transport:headers:label:reauthenticate:)``.
    ///
    /// The authenticator's own requests (an enrolment, a challenge) go
    /// through another client: a request it sent through this one would wait
    /// on itself.
    public init(
        base: URL,
        policy: HTTPPolicy = .standard,
        transport: any HTTPTransport = URLSessionTransport(),
        headers: HTTPHeaders = [:],
        label: String = "http",
        reauthenticate: (@Sendable () async throws -> HTTPHeaders)? = nil,
        authenticator: any HTTPAuthenticator
    ) {
        self.base = base
        self.policy = policy
        self.transport = transport
        self.defaultHeaders = headers
        self.label = label
        self.flights = SingleFlight(label: "\(label) coalesced")
        self.reauthenticate = reauthenticate
        self.refreshes = SingleFlight(label: "\(label) reauthentication")
        self.authenticator = authenticator
    }

    /// Sends `request` and returns the response, whose status is a success.
    ///
    /// - Parameters:
    ///   - request: The request to send.
    ///   - idempotencyKey: Makes a `POST` or `PATCH` retryable: the key is
    ///     sent as `Idempotency-Key` on every attempt. Create it once per
    ///     *operation*, outside any code that may run again.
    ///   - overrides: What this call changes about the policy: its attempt
    ///     timeout, retry schedule, coalescing, whether it passes the breaker.
    /// - Throws: ``HTTPError``, or `CancellationError` if the caller was
    ///   cancelled.
    @discardableResult
    public func send(
        _ request: HTTPRequest, idempotencyKey: IdempotencyKey? = nil, overrides: HTTPOverrides = .none
    ) async throws -> HTTPResponse {
        try await deliver(request, key: idempotencyKey, overrides: overrides).response
    }

    /// Sends `request` and decodes the response body through `schema`. A body
    /// that does not match is ``HTTPError/decoding(_:attempts:)`` with every
    /// issue, and is not retried. A body that matches, but with warnings or
    /// repairs (a key the server added, a field repaired to its default),
    /// returns its value and records one `http.decoded_with_warnings`. Asks
    /// for `application/json` unless the request names an `Accept` itself.
    ///
    /// - Parameters:
    ///   - request: The request to send.
    ///   - idempotencyKey: Makes a `POST` or `PATCH` retryable, as for
    ///     ``send(_:idempotencyKey:overrides:)``.
    ///   - schema: What the response body must match.
    ///   - options: How to decode, instead of the policy's
    ///     ``HTTPPolicy/decodeOptions``.
    ///   - overrides: What this call changes about the policy, as for
    ///     ``send(_:idempotencyKey:overrides:)``.
    public func send<Value: Sendable>(
        _ request: HTTPRequest,
        idempotencyKey: IdempotencyKey? = nil,
        overrides: HTTPOverrides = .none,
        decoding schema: Schema<Value>,
        options: DecodeOptions? = nil
    ) async throws -> Value {
        var request = request
        if !request.headers.contains("Accept") { request.headers["Accept"] = "application/json" }
        let delivered = try await deliver(request, key: idempotencyKey, overrides: overrides)
        let decoded = schema.decodeReporting(delivered.response.body, options: options ?? policy.responseDecodeOptions)
        guard let value = decoded.value else {
            let failure = ValidationFailure(issues: decoded.issues)
            Ambient.record(Event("http.decoding_failed", level: .notice, label: delivered.label, fields: delivered.fields + [
                .init("errors", .int(failure.errors.count)),
                .init("bytes", .int(delivered.response.body.count)),
            ]))
            throw HTTPError.decoding(failure, attempts: delivered.attempts)
        }
        let unerrored = decoded.issues.filter { $0.severity != .error }
        if !unerrored.isEmpty { noteDecodedWithWarnings(unerrored, of: delivered) }
        return value
    }

    private func noteDecodedWithWarnings(_ issues: [Issue], of delivered: Delivered) {
        let codes = Set(issues.map(\.code.rawValue)).sorted().joined(separator: ",")
        let paths = issues.map { String(describing: $0.path) }.joined(separator: ", ")
        Ambient.record(Event("http.decoded_with_warnings", level: .warning, label: delivered.label, fields: delivered.fields + [
            .init("warnings", .int(issues.filter { $0.severity == .warning }.count)),
            .init("repairs", .int(issues.filter { $0.severity == .repaired }.count)),
            .init("codes", .string(codes), privacy: .public),
            .init("paths", .string(paths), privacy: .private),
        ]))
    }

    /// Sends `request` and returns as soon as the response head has arrived
    /// with a success status, with the body to be read as a stream: for a body
    /// too large to hold in memory, a model or an installer.
    ///
    /// It is one exchange through the same pipeline as ``send(_:idempotencyKey:overrides:)``
    /// (design/19): the base URL and headers, redirects, the host's breaker,
    /// rate limit and bulkhead, the retry policy, and the classification of
    /// failures as ``HTTPError``, with these differences:
    ///
    /// - **Retrying ends at the head.** A `503`, a lost connection or a timeout
    ///   before the head arrives is retried as for `send`. Once the head is
    ///   returned the body is the caller's: a failure while reading it is
    ///   thrown by the body (``HTTPBodyStream``), never retried here, because
    ///   the bytes already delivered cannot be unsent. Resuming is the
    ///   caller's to do, with a `Range` request of its own.
    /// - **The attempt timeout bounds the wait for the head** and for the
    ///   excerpt of an error response, not the body. The caller's deadline
    ///   bounds everything: a body being read when it passes ends with
    ///   `.rejected(deadline_exceeded)`. A stalled body is cut by the
    ///   transport's own limit on silence (`URLSession`'s
    ///   `timeoutIntervalForRequest`), as `URLError.timedOut`.
    /// - **The bulkhead, the rate limit and the breaker see the exchange up to
    ///   the head**, and release their slot and permit there: a transfer that
    ///   runs for an hour must not hold one of the host's eight slots against
    ///   its API calls, nor does a cut part-way through a body count against
    ///   the breaker. How many transfers run at once is the caller's to bound.
    /// - **`retryOnResponse` and coalescing do not apply:** the body has not
    ///   arrived, and a stream is not shared.
    /// - **The size is bounded by `maxBytes`, not ``HTTPPolicy/maxResponseBytes``.**
    ///   The bound is the caller's to name, because the policy's, ten
    ///   megabytes by default, is made for API responses.
    ///
    /// - Parameters:
    ///   - request: The request to send.
    ///   - maxBytes: The most body bytes to read. A declared `Content-Length`
    ///     over it fails before the first byte when a body will be transferred.
    ///     A `HEAD`, `204` or `304` declares the size a `GET` would have sent
    ///     and is not refused for it; bytes that arrive are still counted. A
    ///     body that passes the limit ends with
    ///     ``HTTPError/responseTooLarge(limit:attempts:)``, with the connection
    ///     cancelled.
    ///   - statuses: Statuses outside 2xx that are returned as responses, with
    ///     their bodies, instead of thrown: for a caller that interprets them
    ///     itself (`416`, "the range is not satisfiable", for one that resumes).
    ///     A redirect is followed whatever this says.
    ///   - idempotencyKey: As for ``send(_:idempotencyKey:overrides:)``.
    ///   - overrides: As for ``send(_:idempotencyKey:overrides:)``: a call that
    ///     retries for itself passes a schedule of one attempt.
    /// - Throws: ``HTTPError`` before the head arrives, or `CancellationError`
    ///   if the caller was cancelled. The body throws ``HTTPError``
    ///   (`transport`, `responseTooLarge`, `timedOut`, `rejected`) or
    ///   `CancellationError`.
    public func stream(
        _ request: HTTPRequest,
        maxBytes: Int,
        accepting statuses: Set<Int> = [],
        idempotencyKey: IdempotencyKey? = nil,
        overrides: HTTPOverrides = .none
    ) async throws -> HTTPStreamedResponse {
        precondition(maxBytes >= 0, "a byte limit cannot be negative")
        let prepared = try prepare(request, key: idempotencyKey, overrides: overrides)
        let outcome = await run(prepared, defers: PerformAttempt.isLive, mode: .streamed(limit: maxBytes, accepted: statuses))
        let delivered = try settle(outcome)
        return HTTPStreamedResponse(
            status: delivered.response.status, headers: delivered.response.headers,
            body: delivered.stream ?? HTTPBodyStream(bytes: delivered.response.body))
    }

    func coalescedWaiters(for request: HTTPRequest, overrides: HTTPOverrides = .none) -> Int {
        let prepared: PreparedRequest
        do {
            prepared = try prepare(request, key: nil, overrides: overrides)
        } catch {
            return 0
        }
        return flights.waiterCount(for: FlightKey(prepared.request, ignoring: policy.ignoreHeadersForCoalescing, overrides: overrides))
    }

    func renewalWaiters(generation: Int = 0) -> Int {
        refreshes.waiterCount(for: generation)
    }

    var hostCount: Int {
        hosts.withLock { $0.count }
    }

    /// The breaker for `host` (as `host` or `host:port`), once the client has
    /// sent it a request; `nil` before then, or when the policy has none.
    public func breaker(forHost host: String) -> CircuitBreaker? {
        hosts.withLock { $0.existing(host.lowercased()) }?.breaker
    }

    /// The bulkhead for `host`, with the same naming and lifetime as
    /// ``breaker(forHost:)``.
    public func bulkhead(forHost host: String) -> Bulkhead? {
        hosts.withLock { $0.existing(host.lowercased()) }?.bulkhead
    }

    /// The rate limiter for `host`, with the same naming and lifetime as
    /// ``breaker(forHost:)``; `nil` when the policy has no ``HTTPPolicy/rateLimit``.
    public func rateLimiter(forHost host: String) -> RateLimiter? {
        hosts.withLock { $0.existing(host.lowercased()) }?.limiter
    }

    private enum Outcome {
        case delivered(Delivered)
        case failed(HTTPError)
        case cancelled
    }

    private func deliver(_ request: HTTPRequest, key: IdempotencyKey?, overrides: HTTPOverrides) async throws -> Delivered {
        let prepared = try prepare(request, key: key, overrides: overrides)
        let defers = PerformAttempt.isLive
        let coalesce = (overrides.coalesce ?? policy.coalesceGETs) && overrides.retryOnResponse == nil && !defers
        if coalesce, prepared.request.method == .get, prepared.request.body == nil {
            return try await coalesced(prepared)
        }
        return try settle(await run(prepared, defers: defers, mode: .buffered))
    }

    private func settle(_ outcome: Outcome) throws -> Delivered {
        switch outcome {
        case .delivered(let delivered): return delivered
        case .failed(let error): throw error
        case .cancelled: throw CancellationError()
        }
    }

    private func coalesced(_ prepared: PreparedRequest) async throws -> Delivered {
        let key = FlightKey(prepared.request, ignoring: policy.ignoreHeadersForCoalescing, overrides: prepared.overrides)
        let led = LedFlag()
        while true {
            let lent = Deadline.current
            do throws(PolicyError<FlightFailure>) {
                let delivered = try await flights.run(key) { () async throws(FlightFailure) -> Delivered in
                    led.mark()
                    let outcome: Outcome
                    if let lent {
                        outcome = await withDeadline(lent) { await self.run(prepared, defers: false, mode: .buffered) }
                    } else {
                        outcome = await self.run(prepared, defers: false, mode: .buffered)
                    }
                    switch outcome {
                    case .delivered(let delivered):
                        return delivered
                    case .failed(let error):
                        throw FlightFailure(error: error, starterDeadline: lent?.instant)
                    case .cancelled:
                        let cancelled = HTTPError.rejected(Rejection(.cancelled, label: prepared.hostLabel(self.label)), attempts: 0)
                        throw FlightFailure(error: cancelled, starterDeadline: lent?.instant)
                    }
                }
                noteCoalesced(prepared, led)
                return delivered
            } catch {
                switch error {
                case .failed(let failure):
                    if !led.value, failure.error.rejection?.reason == .deadlineExceeded, !Task.isCancelled,
                       let theirs = failure.starterDeadline, endedByAnotherCallersDeadline(theirs) {
                        continue
                    }
                    noteCoalesced(prepared, led)
                    throw failure.error
                case .rejected(let rejection):
                    noteCoalesced(prepared, led)
                    if rejection.reason == .cancelled { throw CancellationError() }
                    throw HTTPError.rejected(rejection, attempts: 0)
                }
            }
        }
    }

    private func endedByAnotherCallersDeadline(_ starterDeadline: AnyClock.Instant) -> Bool {
        guard let mine = Deadline.current else { return true }
        return !mine.hasPassed && mine.instant > starterDeadline
    }

    private func noteCoalesced(_ prepared: PreparedRequest, _ led: LedFlag) {
        guard !led.value else { return }
        Ambient.record(Event("http.coalesced", level: .debug, label: prepared.hostLabel(label), fields: prepared.fields))
    }

    private func run(_ prepared: PreparedRequest, defers: Bool, mode: BodyMode) async -> Outcome {
        let log = AttemptLog()
        var current = prepared
        var followed = 0
        while true {
            let outcome = await exchange(current, log: log, defers: defers, mode: mode)
            guard case .delivered(let delivered) = outcome, Redirects.isRedirect(delivered.response) else { return outcome }
            let response = delivered.response
            let label = current.hostLabel(self.label)
            switch Redirects.next(after: response, to: current, followed: followed, limit: policy.maxRedirects) {
            case .refuse(let refusal, let location):
                let error = HTTPError.redirectRefused(refusal, status: response.status, location: location, attempts: log.count)
                Ambient.record(Event("http.failed", level: .warning, label: label, fields: current.fields + [
                    .init("error", .string(String(describing: error)), privacy: .public),
                    .init("attempts", .int(log.count)),
                ]))
                return .failed(error)
            case .follow(let hop):
                let next: PreparedRequest
                do {
                    next = try prepare(hop.request, key: nil, overrides: current.overrides, clientHeaders: hop.clientHeaders)
                } catch {
                    return .failed(error)
                }
                followed += 1
                Ambient.record(Event("http.redirected", level: .info, label: label, fields: current.fields + [
                    .init("status", .int(response.status)),
                    .init("hop", .int(followed)),
                    .init("to_method", .string(next.request.method.rawValue), privacy: .public),
                    .init("to_host", .string(next.host), privacy: .public),
                    .init("to_path", .string(next.path), privacy: .public),
                    .init("origin_changed", .bool(hop.changesOrigin)),
                ]))
                log.hop()
                current = next
            }
        }
    }

    private func exchange(_ prepared: PreparedRequest, log: AttemptLog, defers: Bool, mode: BodyMode) async -> Outcome {
        let hop = AuthenticationHop()
        let first = await send(prepared, hop: hop, log: log, defers: defers, mode: mode)
        guard reauthenticate != nil, prepared.overrides.reauthenticate, prepared.carriesClientHeaders, !hop.claimed,
              case .failed(.status(401, _, _, _, _)) = first else {
            return first
        }
        let label = prepared.hostLabel(self.label)
        if credentials.withLock({ $0.generation }) == prepared.generation {
            let generation = prepared.generation
            do throws(PolicyError<ReauthenticationFailure>) {
                try await refreshes.run(generation) { () async throws(ReauthenticationFailure) -> Void in
                    try await self.renewCredentials(refused: generation, label: label)
                }
            } catch {
                switch error {
                case .rejected(let rejection):
                    if rejection.reason == .cancelled { return .cancelled }
                    return .failed(.rejected(rejection, attempts: log.count))
                case .failed:
                    return .failed(.reauthenticationFailed(status: 401, attempts: log.count))
                }
            }
        }
        let replay: PreparedRequest
        do {
            replay = try prepare(
                prepared.source, key: prepared.sourceKey, overrides: prepared.overrides, clientHeaders: prepared.clientHeadersAllowed)
        } catch {
            return .failed(error)
        }
        return await send(replay, hop: hop, log: log, defers: defers, mode: mode)
    }

    private func authenticates(_ prepared: PreparedRequest) -> (any HTTPAuthenticator)? {
        guard let authenticator, prepared.carriesClientHeaders, prepared.overrides.authenticate else { return nil }
        return authenticator
    }

    private func send(_ prepared: PreparedRequest, hop: AuthenticationHop, log: AttemptLog, defers: Bool, mode: BodyMode) async -> Outcome {
        while true {
            if let refused = await prepareAuthentication(prepared, log: log) { return refused }
            switch await execute(prepared, hop: hop, log: log, defers: defers, mode: mode) {
            case .outcome(let outcome): return outcome
            case .replay: continue
            }
        }
    }

    private func prepareAuthentication(_ prepared: PreparedRequest, log: AttemptLog) async -> Outcome? {
        guard let authenticator = authenticates(prepared) else { return nil }
        do throws(HTTPAuthenticationError) {
            try await authenticator.prepare(prepared.request)
            return nil
        } catch {
            if Self.callerCancelled { return .cancelled }
            return failed(.failed(.authenticationFailed(error, attempts: log.count)), prepared, label: prepared.hostLabel(label))
        }
    }

    private static var callerCancelled: Bool {
        Task.isCancelled && CancellationCause.current != .deadline && Deadline.current?.hasPassed != true
    }

    private func renewCredentials(refused generation: Int, label: String) async throws(ReauthenticationFailure) {
        guard let reauthenticate, credentials.withLock({ $0.generation }) == generation else { return }
        let renewed: HTTPHeaders
        do {
            renewed = try await reauthenticate()
        } catch {
            Ambient.record(Event("http.reauthenticate_failed", level: .warning, label: label, fields: [
                .init("error", .string(String(describing: type(of: error))), privacy: .public),
            ]))
            throw ReauthenticationFailure(kind: String(describing: type(of: error)))
        }
        credentials.withLock { credentials in
            credentials.headers = renewed
            credentials.generation += 1
        }
        Ambient.record(Event("http.reauthenticated", level: .info, label: label, fields: []))
    }

    private func execute(_ prepared: PreparedRequest, hop: AuthenticationHop, log: AttemptLog, defers: Bool, mode: BodyMode) async -> Executed {
        if defers {
            let label = prepared.hostLabel(self.label)
            let result: Result<Received, AttemptError>
            do throws(AttemptError) {
                result = .success(try await attempt(prepared, hop: hop, label: label, log: log, defers: true, mode: mode))
            } catch {
                result = .failure(error)
            }
            switch result {
            case .success(let received):
                return .outcome(.delivered(Delivered(
                    response: received.response, stream: received.stream, attempts: log.count, label: label, fields: prepared.fields)))
            case .failure(let error):
                if case .authentication(.replay) = error, !Task.isCancelled { return .replay }
                return .outcome(failed(finalOutcome(for: .failed(error), prepared, attempts: log.count, watcher: nil, label: label), prepared, label: label))
            }
        }
        let host = leaseHost(for: prepared)
        defer { hosts.withLock { $0.release(prepared.hostKey) } }
        let watcher = RetryWatcher(forwardingTo: Ambient.current.instrumentation, label: host.label)
        let policy = self.policy
        let safeToRepeat = prepared.safeToRepeat
        let keyed = prepared.request.carriesIdempotencyKey
        let classifier = RetryClassifier<any Error> { failure in
            guard let attempt = failure as? AttemptError else { return .stop }
            return attempt.decision(policy: policy, safeToRepeat: safeToRepeat, keyed: keyed)
        }
        var stages: [any Policy] = [
            Retrying(prepared.overrides.schedule ?? policy.schedule, budget: policy.retryBudget, classify: classifier, nesting: .singleAttempt, label: host.label)
        ]
        if let breaker = host.breaker, !prepared.overrides.bypassBreaker { stages.append(breaker) }
        if let limiter = host.limiter { stages.append(limiter) }
        if let bulkhead = host.bulkhead { stages.append(bulkhead) }
        let pipeline = Pipeline(stages)

        let result: Result<Received, PolicyError<AttemptError>> = await withAmbient({ $0.instrumentation = watcher }) {
            () async -> Result<Received, PolicyError<AttemptError>> in
            do throws(PolicyError<AttemptError>) {
                let received = try await pipeline.execute { () async throws(AttemptError) -> Received in
                    try await self.attempt(prepared, hop: hop, label: host.label, log: log, defers: false, mode: mode)
                }
                return .success(received)
            } catch {
                return .failure(error)
            }
        }

        switch result {
        case .success(let received):
            return .outcome(.delivered(Delivered(
                response: received.response, stream: received.stream, attempts: log.count, label: prepared.hostLabel(label),
                fields: prepared.fields)))
        case .failure(let error):
            if case .failed(.authentication(.replay)) = error, !Task.isCancelled { return .replay }
            return .outcome(failed(finalOutcome(for: error, prepared, attempts: log.count, watcher: watcher, label: host.label), prepared, label: host.label))
        }
    }

    private enum Executed {
        case outcome(Outcome)
        case replay
    }

    private func failed(_ outcome: Outcome, _ prepared: PreparedRequest, label: String) -> Outcome {
        if case .failed(let failure) = outcome {
            Ambient.record(Event("http.failed", level: .warning, label: label, fields: prepared.fields + [
                .init("error", .string(String(describing: failure)), privacy: .public),
                .init("attempts", .int(failure.attempts)),
            ]))
        }
        return outcome
    }

    private func finalOutcome(
        for error: PolicyError<AttemptError>, _ prepared: PreparedRequest, attempts: Int, watcher: RetryWatcher?, label: String
    ) -> Outcome {
        var cancelled = Task.isCancelled
        if case .failed(.cancelled) = error { cancelled = true }
        if cancelled {
            if CancellationCause.current == .deadline || Deadline.current?.hasPassed == true {
                return .failed(.rejected(Rejection(.deadlineExceeded, label: label), attempts: attempts))
            }
            return .cancelled
        }
        switch watcher?.stopReason {
        case .budgetExhausted?:
            return .failed(.rejected(Rejection(.budgetExhausted, label: label), attempts: attempts))
        case .deadlineSkip(let wait)?:
            return .failed(.rejected(Rejection(.deadlineExceeded, label: label, retryAfter: wait), attempts: attempts))
        case nil:
            break
        }
        switch error {
        case .rejected(let rejection):
            if rejection.reason == .cancelled { return .cancelled }
            return .failed(.rejected(rejection, attempts: attempts))
        case .failed(let attempt):
            switch attempt {
            case .status(let code, let excerpt, let retryAfter, _):
                let keyed = prepared.request.carriesIdempotencyKey
                    && (code != 409 || policy.keyedConflictIsInProgress)
                return .failed(.status(code, excerpt: excerpt, retryAfter: retryAfter, keyed: keyed, attempts: attempts))
            case .transport(let code):
                return .failed(.transport(code, attempts: attempts))
            case .timedOut:
                return .failed(.timedOut(attempt: attempts))
            case .tooLarge(let limit):
                return .failed(.responseTooLarge(limit: limit, attempts: attempts))
            case .cancelled:
                return .cancelled
            case .authentication(.failed(let error)), .authentication(.refused(let error)):
                return .failed(.authenticationFailed(error, attempts: attempts))
            case .authentication(.replay):
                return .cancelled
            }
        }
    }

    private func attempt(
        _ prepared: PreparedRequest, hop: AuthenticationHop, label: String, log: AttemptLog, defers: Bool, mode: BodyMode
    ) async throws(AttemptError) -> Received {
        var request = prepared.request
        let authenticator = authenticates(prepared)
        if let authenticator {
            do throws(HTTPAuthenticationError) {
                request.headers = request.headers.merging(try await authenticator.authenticate(request))
            } catch {
                if Self.callerCancelled { throw .cancelled }
                throw .authentication(.failed(error))
            }
        }
        let clock = Ambient.current.clock
        let started = clock.now
        let (number, retry, gap, previous) = log.begin(at: started)
        if retry {
            Ambient.record(Event("http.retry", level: .info, label: label, fields: prepared.fields + [
                .init("attempt", .int(number)),
                .init("delay", .duration(gap ?? .zero)),
                .init("reason", .string(previous), privacy: .public),
            ]))
        }

        let transport = self.transport
        let sent = request
        let limit: Int
        let streamed: Bool
        switch mode {
        case .buffered:
            limit = policy.maxResponseBytes
            streamed = false
        case .streamed(let bytes, _):
            limit = bytes
            streamed = true
        }
        let excerptBytes = policy.errorExcerptBytes
        let callerDeadline = Deadline.current
        let timeout = defers ? prepared.overrides.attemptTimeout : prepared.overrides.attemptTimeout ?? policy.attemptTimeout
        var result: Result<Received, AttemptError>
        do throws(AttemptError) {
            if let timeout {
                result = .success(try await withTimeout(timeout, label: "\(label) attempt \(number)") {
                    () async throws(AttemptError) -> Received in
                    try await Self.exchange(sent, over: transport, mode: mode, limit: limit, excerptBytes: excerptBytes)
                })
            } else {
                result = .success(try await Self.exchange(sent, over: transport, mode: mode, limit: limit, excerptBytes: excerptBytes))
            }
        } catch {
            result = .failure(error)
        }

        if case .failure(.cancelled) = result, !Task.isCancelled, callerDeadline?.hasPassed != true {
            result = .failure(.timedOut)
        }
        if let authenticator, case .success(let received) = result {
            switch await authenticator.received(received.response, to: sent) {
            case .accept:
                break
            case .replay:
                if hop.takeReplay() {
                    received.stream?.cancel()
                    result = .failure(.authentication(.replay))
                } else {
                    hop.claim()
                }
            case .refuse(let error):
                received.stream?.cancel()
                result = .failure(.authentication(.refused(error)))
            }
        }
        if case .success(var received) = result {
            let response = received.response
            if !streamed, response.body.count > limit {
                result = .failure(.tooLarge(limit: limit))
            } else if Redirects.isRedirect(response) {
            } else if let body = received.stream {
                received.stream = GuardedBody(
                    body, limit: limit, attempts: log.count, label: label, fields: prepared.fields).stream
                result = .success(received)
            } else {
                let verdict = defers || streamed ? nil : (prepared.overrides.retryOnResponse ?? policy.retryOnResponse)?(response)
                let asksAgain = prepared.safeToRepeat && verdict.map { $0 != .stop } == true
                if !response.isSuccess || asksAgain {
                    result = .failure(.status(
                        code: response.status,
                        excerpt: String(decoding: response.body.prefix(policy.errorExcerptBytes), as: UTF8.self),
                        retryAfter: HTTPRetry.retryAfterDelay(response.headers["Retry-After"]),
                        verdict: verdict
                    ))
                }
            }
        }

        let finished = clock.now
        var fields = prepared.fields + [
            .init("attempt", .int(number)),
            .init("duration", .duration(started.duration(to: finished))),
        ]
        if let query = prepared.query, !query.isEmpty { fields.append(.init("query", .string(query), privacy: .private)) }
        switch result {
        case .success(let received):
            let outcome = Redirects.isRedirect(received.response) ? "redirect" : "ok"
            fields += [.init("status", .int(received.response.status)), .init("outcome", .string(outcome), privacy: .public)]
            log.end(at: finished, reason: outcome)
        case .failure(let failure):
            if case .status(let code, _, _, _) = failure { fields.append(.init("status", .int(code))) }
            fields.append(.init("outcome", .string(failure.reason), privacy: .public))
            log.end(at: finished, reason: failure.reason)
            if case .tooLarge = failure {
                Ambient.record(Event("http.response_too_large", level: .warning, label: label, fields: prepared.fields + [
                    .init("limit", .int(limit)),
                ]))
            }
        }
        Ambient.record(Event("http.request", level: .debug, label: label, fields: fields))
        return try result.get()
    }

    private static func exchange(
        _ request: HTTPRequest, over transport: any HTTPTransport, mode: BodyMode, limit: Int, excerptBytes: Int
    ) async throws(AttemptError) -> Received {
        do {
            switch mode {
            case .buffered:
                return Received(response: try await transport.send(request, maxResponseBytes: limit), stream: nil)
            case .streamed(_, let accepted):
                let streamed = try await transport.stream(request, maxResponseBytes: .max)
                var head = HTTPResponse(status: streamed.status, headers: streamed.headers)
                if Redirects.isRedirect(head) {
                    streamed.body.cancel()
                    return Received(response: head, stream: nil)
                }
                if streamed.isSuccess || accepted.contains(streamed.status) {
                    if ResponseBody.willBeTransferred(method: request.method, status: streamed.status),
                        let declared = streamed.headers["Content-Length"].flatMap({ Int($0) }), declared > limit {
                        streamed.body.cancel()
                        throw HTTPTransportError.responseTooLarge(limit: limit)
                    }
                    return Received(response: head, stream: streamed.body)
                }
                head.body = try await streamed.body.prefix(excerptBytes)
                return Received(response: head, stream: nil)
            }
        } catch {
            throw AttemptError(classifying: error)
        }
    }

    private func leaseHost(for prepared: PreparedRequest) -> HostState {
        let key = prepared.hostKey
        return hosts.withLock { table in
            table.lease(key) { makeHost(key) }
        }
    }

    private func makeHost(_ key: String) -> HostState {
        let label = "\(self.label) \(key)"
        let clock = Ambient.current.clock
        let breaker = policy.breaker.map { configuration -> CircuitBreaker in
            var configuration = configuration
            configuration.recordWhen = { error in (error as? AttemptError)?.countsAgainstHost ?? false }
            return CircuitBreaker(label: label, configuration, clock: clock)
        }
        let limiter = policy.rateLimit.map {
            RateLimiter(rate: $0.rate, per: $0.interval, burst: $0.burst, queueLimit: $0.queueLimit, label: label, clock: clock)
        }
        let bulkhead = policy.maxConcurrentPerHost.map {
            Bulkhead(maxConcurrent: $0, queueLimit: policy.queueLimitPerHost, label: label)
        }
        return HostState(label: label, breaker: breaker, limiter: limiter, bulkhead: bulkhead)
    }

    private func prepare(
        _ request: HTTPRequest, key: IdempotencyKey?, overrides: HTTPOverrides, clientHeaders: Bool = true
    ) throws(HTTPError) -> PreparedRequest {
        func invalid() -> HTTPError { .transport(.badURL, attempts: 0) }

        var components: URLComponents
        switch request.target {
        case .url(let url):
            guard let parsed = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw invalid() }
            components = parsed
        case .path(let path):
            guard var parsed = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw invalid() }
            var rawPath = path
            if let mark = path.firstIndex(of: "?") {
                rawPath = String(path[..<mark])
                parsed.percentEncodedQuery = String(path[path.index(after: mark)...])
            }
            let basePath = parsed.path.hasSuffix("/") ? String(parsed.path.dropLast()) : parsed.path
            parsed.path = basePath + (rawPath.hasPrefix("/") ? rawPath : "/" + rawPath)
            components = parsed
        }
        if !request.query.isEmpty { components.queryItems = (components.queryItems ?? []) + request.query }
        guard let url = components.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw invalid()
        }

        var headers = request.headers
        let current = credentials.withLock { $0 }
        let sameOrigin = clientHeaders && Origin(url) != nil && Origin(url) == Origin(base)
        if sameOrigin { headers = defaultHeaders.merging(current.headers).merging(headers) }
        let effectiveKey = key ?? request.idempotencyKey
        if let effectiveKey { headers[HTTPRequest.idempotencyKeyHeader] = effectiveKey.rawValue }

        let resolved = HTTPRequest(
            method: request.method, target: .url(url), headers: headers, body: request.body, idempotencyKey: effectiveKey)
        return PreparedRequest(
            request: resolved,
            host: host,
            hostKey: (url.port.map { "\(host):\($0)" } ?? host).lowercased(),
            path: url.path,
            query: components.percentEncodedQuery,
            safeToRepeat: resolved.isSafeToRepeat,
            overrides: overrides,
            source: request,
            sourceKey: key,
            generation: current.generation,
            clientHeadersAllowed: clientHeaders,
            carriesClientHeaders: sameOrigin
        )
    }
}

extension PreparedRequest {
    func hostLabel(_ clientLabel: String) -> String { "\(clientLabel) \(hostKey)" }
}
