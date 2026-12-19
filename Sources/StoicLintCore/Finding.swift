#if STOIC_LINT

public enum RuleID: String, CaseIterable, Sendable, Codable {
    case blockingInAsync = "stoic.blocking-in-async"
    case uncheckedSendable = "stoic.unchecked-sendable"
    case nonisolatedUnsafe = "stoic.nonisolated-unsafe"
    case unboundedStream = "stoic.unbounded-stream"
    case discardedTry = "stoic.discarded-try"
    case forceTry = "stoic.force-try"
    case taskDetached = "stoic.task-detached"
    case sleepForTimeout = "stoic.sleep-for-timeout"
    case preconcurrency = "stoic.preconcurrency"
    case swallowedCancellation = "stoic.swallowed-cancellation"
    case swallowedError = "stoic.swallowed-error"
    case bareTaskSleep = "stoic.bare-task-sleep"
    case keyInsideRetry = "stoic.key-inside-retry"
    case handRolledRetry = "stoic.hand-rolled-retry"
    case keepAliveLoop = "stoic.keep-alive-loop"
    case unboundedTaskGroup = "stoic.unbounded-task-group"
    case unsafeContinuation = "stoic.unsafe-continuation"
    case wallClockRead = "stoic.wall-clock-read"
    case unverifiedClaim = "stoic.unverified-claim"
    case evidenceMintAccess = "stoic.evidence-mint-access"
    case derivationIgnoresInput = "stoic.derivation-ignores-input"
    case errorTextShown = "stoic.error-text-shown"
    case allowWithoutReason = "stoic.allow-without-reason"
    case unrecordedSuppression = "stoic.unrecorded-suppression"

    public var shortName: String { String(rawValue.dropFirst(Self.prefix.count)) }

    public static let prefix = "stoic."

    public init?(named name: String) {
        let trimmed = name.trimmingSpaces()
        if let rule = RuleID(rawValue: trimmed) {
            self = rule
        } else if let rule = RuleID(rawValue: Self.prefix + trimmed) {
            self = rule
        } else {
            return nil
        }
    }
}

public struct Finding: Sendable, Hashable {
    public var rule: RuleID
    public var file: String
    public var line: Int
    public var column: Int
    public var message: String
    public var fixIt: String?
    public var sourceLine: String

    public init(
        rule: RuleID,
        file: String,
        line: Int,
        column: Int,
        message: String,
        fixIt: String? = nil,
        sourceLine: String = ""
    ) {
        self.rule = rule
        self.file = file
        self.line = line
        self.column = column
        self.message = message
        self.fixIt = fixIt
        self.sourceLine = sourceLine
    }
}

public enum Severity: String, Sendable {
    case error
    case warning
}

extension Finding {
    public func diagnostic(as severity: Severity = .error) -> String {
        var text = "\(file):\(line):\(column): \(severity.rawValue): [\(rule.rawValue)] \(message)"
        if severity == .error, let fixIt {
            text += "\n\(file):\(line):\(column): note: \(fixIt)"
        }
        return text
    }
}

extension String {
    func trimmingSpaces() -> String {
        var slice = self[...]
        while let first = slice.first, first == " " || first == "\t" { slice = slice.dropFirst() }
        while let last = slice.last, last == " " || last == "\t" || last == "\r" { slice = slice.dropLast() }
        return String(slice)
    }
}

#endif
