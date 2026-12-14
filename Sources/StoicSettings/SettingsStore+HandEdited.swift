internal import Stoic
internal import StoicJSON
internal import StoicSchema
internal import StoicStore

extension SettingsStore {
    static func loadHandEdited(
        path: String, schema: Schema<Value>, file: AtomicFile, options: DecodeOptions, defaults: Value, header: SettingsFileHeader
    ) -> Loaded {
        let contents: AtomicFile.Contents?
        do throws(StoreError) {
            contents = try file.read(path)
        } catch {
            return Loaded(
                value: defaults, issues: [], source: .defaults(.unusable), document: nil, problem: .unreadable(error), read: .unreadable)
        }
        guard let bytes = contents?.bytes else {
            return Loaded(value: defaults, issues: [], source: .defaults(.missing), document: nil, read: .missing)
        }
        let (parsed, decoded) = decodeHandEdited(bytes, schema: schema, options: options, header: header)
        guard let document = parsed else {
            return Loaded(
                value: defaults, issues: decoded.issues, source: .defaults(.unusable), document: nil,
                problem: .unparsable(decoded.issues), read: .bytes(bytes))
        }
        let issues = decoded.issues
        if let newer = issues.first(where: { $0.code == .versionTooNew }) {
            return Loaded(
                value: decoded.value ?? defaults, issues: issues, source: .newerFormat(version: newer.foundVersion), document: nil,
                read: .bytes(bytes))
        }
        guard let value = decoded.value else {
            return Loaded(
                value: defaults, issues: issues, source: .defaults(.unusable), document: nil, problem: .unparsable(issues),
                read: .bytes(bytes))
        }
        let normalized = schema.normalized(document.value)
        return Loaded(
            value: value, issues: issues, source: .file, document: normalized,
            repaired: RepairedField.found(
                in: issues, document: normalized, repaired: schema.encode(value, style: .init(.full, includeSecrets: true))),
            read: .bytes(bytes))
    }

    static func annotatingRepeats(_ issues: [Issue]) -> [Issue] {
        issues.map { issue in
            guard issue.code == .repeatedKey else { return issue }
            var noted = issue
            noted.parameters["note"] = .string("the file is not changed until the next update, which writes only that one")
            return noted
        }
    }

    static func state(from loaded: Loaded, over held: Current?, unknownKeys: UnknownKeysOnSave) -> Current {
        if loaded.problem != nil, var kept = held, kept.source == .file {
            kept.issues = loaded.issues
            kept.problem = loaded.problem
            kept.read = loaded.read
            return kept
        }
        return Current(
            value: loaded.value, issues: loaded.issues, source: loaded.source, document: carried(loaded, unknownKeys),
            repaired: repairs(loaded), problem: loaded.problem, read: loaded.read)
    }

    static func differs(_ now: FileRead?, from before: FileRead?) -> Bool {
        guard let now, let before, now != .unreadable else { return true }
        return now != before
    }

    static func reportHandEdited(_ loaded: Loaded, kept: Bool, path: String) {
        guard let problem = loaded.problem else {
            report(loaded, path: path)
            let repeats = loaded.issues.filter { $0.code == .repeatedKey }.count
            if repeats > 0 {
                Ambient.record(Event("settings.repeated_keys", level: .warning, label: path, fields: [
                    .init("keys", .int(repeats)), .init("used", .string("last"), privacy: .public),
                ]))
            }
            return
        }
        var fields: [Event.Field] = [
            .init("reason", .string(problem.reason), privacy: .public),
            .init("kept", .string(kept ? "last_good" : "defaults"), privacy: .public),
        ]
        if let location = problem.location {
            fields.append(.init("line", .int(location.line)))
            fields.append(.init("column", .int(location.column)))
        }
        if case .unreadable(let error) = problem { fields.append(.init("error", .error(error))) }
        Ambient.record(Event("settings.unparsed", level: .warning, label: path, fields: fields))
    }

    func bytes(for json: JSONValue) -> [UInt8] {
        guard format == .handEdited else { return json.encoded(style: .canonical) }
        let arrangement = editing.layout.arrangement
        let body = arrangement.map { CanonicalLayout.arranged(json, as: schema.node, order: $0) } ?? json
        var bytes = withFileHeader(body).encoded(style: .pretty(indent: 2))
        if arrangement != nil { bytes.append(UInt8(ascii: "\n")) }
        return bytes
    }

    private func withFileHeader(_ body: JSONValue) -> JSONValue {
        guard !editing.fileHeader.members.isEmpty, case .object(let object) = body else { return body }
        var result = JSONObject(editing.fileHeader.members)
        for member in object where !result.contains(key: member.key) { result[member.key] = member.value }
        return .object(result)
    }
}
