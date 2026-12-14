public import Foundation

extension ZoneRules {
    /// The system's rules: the IANA time zone database the OS ships, through
    /// Foundation's `TimeZone`.
    ///
    /// Its ``version`` is `TimeZone.timeZoneDataVersion`, which an OS update
    /// changes, and its ``deviceZone`` is the zone the device is set to now
    /// (`TimeZone.autoupdatingCurrent`), which travel changes.
    public static let system = ZoneRules(source: SystemZoneRules())
}

struct SystemZoneRules: ZoneRulesSource {
    var version: String { TimeZone.timeZoneDataVersion }
    var deviceZone: TimeZoneID {
        TimeZoneID(unchecked: TimeZone.autoupdatingCurrent.identifier)
    }

    func offset(of identifier: String, atSecond second: Int64) -> Int? {
        guard let zone = TimeZone(identifier: identifier) else { return nil }
        return zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(second)))
    }
}

extension TimeZone {
    /// The zone `id` names, or `nil` if Foundation does not know it: for
    /// formatting a zoned value for people with Foundation's formatters.
    public init?(_ id: TimeZoneID) {
        if let offset = id.fixedOffset {
            self.init(secondsFromGMT: offset)
        } else {
            self.init(identifier: id.identifier)
        }
    }
}

extension TimeZoneID {
    /// The name of `zone`, as Foundation gives it.
    public init(_ zone: TimeZone) {
        self.init(unchecked: zone.identifier)
    }
}
