#if STOIC_LINT
import StoicLintCore

func rules(
    in source: String,
    path: String = "/work/Sources/App/File.swift"
) -> [String] {
    Linter().lint(source: source, path: path).map(\.rule.shortName)
}

func findings(in source: String, path: String = "/work/Sources/App/File.swift") -> [Finding] {
    Linter().lint(source: source, path: path)
}
#endif
