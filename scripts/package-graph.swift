import Foundation

let layering: [String: Set<String>] = [
    "Stoic": [],
    "StoicJSON": [],
    "StoicFuzzy": [],
    "StoicSchema": ["StoicJSON"],
    "StoicSchemaTesting": ["StoicSchema", "StoicJSON"],
    "StoicTesting": ["Stoic"],
    "StoicStore": ["Stoic"],
    "StoicObservability": ["Stoic"],
    "StoicSettings": ["Stoic", "StoicSchema", "StoicStore", "StoicJSON"],
    "StoicSealed": ["Stoic", "StoicStore"],
    "StoicSealedKeychain": ["StoicSealed", "StoicApple"],
    "StoicDownloads": ["Stoic", "StoicHTTP", "StoicStore"],
    "StoicFoundation": ["Stoic"],
    "StoicHTTP": ["Stoic", "StoicFoundation", "StoicSchema", "StoicJSON"],
    "StoicApple": ["Stoic", "StoicFoundation"],
    "StoicAppKit": ["Stoic"],
    "StoicUIKit": ["Stoic"],
    "StoicXPC": ["Stoic"],
    "StoicProcess": ["Stoic"],
    "StoicAttestedHTTP": ["Stoic", "StoicApple", "StoicHTTP", "StoicJSON"],
    "StoicAttestation": ["Stoic"],
    "StoicTime": ["Stoic", "StoicSchema"],
    "StoicLive": ["Stoic"],
    "StoicMacros": ["StoicSchema", "StoicMacrosPlugin"],
    "StoicMacrosPlugin": [],
    "StoicLintCore": [],
    "stoic-lint": ["StoicLintCore"],
    "StoicLint": ["stoic-lint"],
]

let notImported: Set<String> = ["StoicMacrosPlugin", "stoic-lint"]

struct Target {
    var name: String
    var type: String
    var path: String?
    var dependencies: Set<String>
}

func loadTargets(_ path: String) throws -> [Target] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let package = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let targets = package["targets"] as? [[String: Any]]
    else { throw GraphError("\(path) is not the output of `swift package dump-package`") }
    return targets.compactMap { target in
        guard let name = target["name"] as? String, let type = target["type"] as? String else { return nil }
        var dependencies: Set<String> = []
        for dependency in target["dependencies"] as? [[String: Any]] ?? [] {
            for key in ["byName", "target"] {
                if let entry = dependency[key] as? [Any], let name = entry.first as? String {
                    dependencies.insert(name)
                }
            }
        }
        return Target(name: name, type: type, path: target["path"] as? String, dependencies: dependencies)
    }
}

struct GraphError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func imports(in text: String) -> Set<String> {
    var modules: Set<String> = []
    let modifiers: Set<String> = ["public", "package", "internal", "private", "fileprivate", "@_exported", "@testable"]
    let kinds: Set<String> = ["struct", "class", "enum", "protocol", "typealias", "func", "let", "var"]
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        while let first = words.first, modifiers.contains(first) || first.hasPrefix("@") { words.removeFirst() }
        guard words.first == "import", words.count >= 2 else { continue }
        var module = words[1]
        if kinds.contains(module), words.count >= 3 { module = words[2] }
        if let dot = module.firstIndex(of: ".") { module = String(module[..<dot]) }
        modules.insert(module)
    }
    return modules
}

func swiftFiles(under directory: String) -> [String] {
    guard let walker = FileManager.default.enumerator(atPath: directory) else { return [] }
    return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { directory + "/" + $0 }
}

func directory(of target: Target) -> String {
    if let path = target.path { return path }
    switch target.type {
    case "test": return "Tests/\(target.name)"
    case "plugin": return "Plugins/\(target.name)"
    default: return "Sources/\(target.name)"
    }
}

let arguments = CommandLine.arguments.dropFirst()
guard let graphPath = arguments.first else {
    print("usage: swift scripts/package-graph.swift <output of swift package dump-package>")
    exit(2)
}

var problems: [String] = []
let targets = try loadTargets(graphPath)
let names = Set(targets.map(\.name))
let byName = Dictionary(uniqueKeysWithValues: targets.map { ($0.name, $0) })

func closure(_ name: String) -> Set<String> {
    var seen: Set<String> = []
    var pending = [name]
    while let next = pending.popLast() {
        guard seen.insert(next).inserted else { continue }
        pending.append(contentsOf: byName[next]?.dependencies.intersection(names) ?? [])
    }
    return seen
}

for target in targets.sorted(by: { $0.name < $1.name }) {
    let declared = target.dependencies.intersection(names)

    if target.type != "test" {
        if let allowed = layering[target.name] {
            for edge in declared.subtracting(allowed).sorted() {
                problems.append(
                    "\(target.name) depends on \(edge), which the layering does not allow. If the architecture should change, change `layering` in scripts/package-graph.swift in the same diff."
                )
            }
        } else {
            problems.append(
                "\(target.name) is not in the layering. Add it to `layering` in scripts/package-graph.swift with the targets it may depend on."
            )
        }
    }

    guard target.type != "plugin" else { continue }

    var imported: Set<String> = []
    var importers: [String: String] = [:]
    for file in swiftFiles(under: directory(of: target)) {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
            problems.append("\(file) could not be read")
            continue
        }
        for module in imports(in: text).intersection(names) where module != target.name {
            imported.insert(module)
            importers[module] = importers[module] ?? file
        }
    }

    for module in imported.subtracting(declared).sorted() {
        let file = importers[module] ?? target.name
        if let via = declared.sorted().first(where: { closure($0).contains(module) }) {
            problems.append(
                "\(file) imports \(module), which \(target.name) reaches only through \(via). Declare \(module) as a direct dependency of \(target.name)."
            )
        } else {
            problems.append(
                "\(file) imports \(module), but \(target.name) does not depend on it. It builds here only because another target built \(module) first; a build of \(target.name) alone fails. Declare the dependency."
            )
        }
    }
    for module in declared.subtracting(imported).subtracting(notImported).sorted() {
        problems.append(
            "\(target.name) declares a dependency on \(module) but never imports it, so adopting \(target.name) builds a library it does not use. Remove the dependency."
        )
    }
}

if problems.isEmpty {
    print("package graph: \(targets.count) targets, every edge allowed, declared and used")
} else {
    print("package graph: \(problems.count) problem(s)")
    for problem in problems { print("  error: \(problem)") }
    exit(1)
}
