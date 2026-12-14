#if os(macOS)

enum WireKind: String, Codable, Sendable {
    case hello
    case call
    case cancel
    case end
}

struct Outgoing<Payload: Encodable & Sendable>: Encodable, Sendable {
    var kind: WireKind
    var id: UInt64 = 0
    var method: String? = nil
    var budgetNanoseconds: Int64? = nil
    var key: String? = nil
    var build: String? = nil
    var payload: Payload? = nil
}

struct WireHeader: Decodable, Sendable {
    var kind: WireKind
    var id: UInt64
    var method: String?
    var budgetNanoseconds: Int64?
    var key: String?
    var build: String?
}

struct WirePayload<Payload: Decodable>: Decodable {
    var payload: Payload
}

enum AnswerStatus: String, Codable, Sendable {
    case welcome
    case success
    case failure
    case cancelled
    case exiting
    case unknownMethod
    case undecodable
    case buildMismatch
    case badReply
}

struct Answer<Reply: Codable & Sendable, Failure: Codable & Sendable>: Codable, Sendable {
    var status: AnswerStatus
    var reply: Reply? = nil
    var failure: Failure? = nil
    var detail: String? = nil
}

struct Welcome: Codable, Sendable {
    var pid: Int32
    var build: String
}

extension Duration {
    var wireNanoseconds: Int64 {
        let (seconds, attoseconds) = components
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return seconds < 0 ? .min : .max }
        return whole.addingReportingOverflow(attoseconds / 1_000_000_000).overflow ? .max : whole + attoseconds / 1_000_000_000
    }
}
#endif
