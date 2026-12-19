#if STOIC_LINT
import Testing

private func stray(
    _ source: String, path: String = "Sources/Stoic/File.swift", isExported: Bool = true
) -> [String] {
    let file = SwiftFile(path: path, isExported: isExported, source: source)
    let types = file.declaredTypes()
    return file.strayComments(hiddenTypes: types.hidden.subtracting(types.visible)).map(\.text)
}

@Suite("House style: the only comments are public API docs and those a tool reads")
struct HouseStyleTests {
    @Test func theRepositoryKeepsIt() async throws {
        let stray = try await Repository.strayComments()
        #expect(
            stray.isEmpty,
            "\(stray.count) comment(s) that are neither public API docs nor read by a tool; say it in a name, a test or design/:\n\(stray.joined(separator: "\n"))")
    }

    @Test(arguments: [
        "// a note\npublic struct A {}",
        "public struct A {} // a note",
        "/* a note */ public struct A {}",
        "// MARK: - Section\npublic struct A {}",
        "public func a() {\n    // a note\n}",
        "public func a() {\n    /// a note\n    let b = 1\n}",
        "public let a = \"\\(1 /* a note */)\"",
        "public struct A {\n    /// a note\n}",
        "#if DEBUG\n/// a note\n#endif",
        "public let a = 1 /// a note",
    ])
    func aNoteIsStray(_ source: String) {
        #expect(stray(source).count == 1)
    }

    @Test(arguments: [
        "/// Doc.\nstruct A {}",
        "/// Doc.\ninternal struct A {}",
        "/// Doc.\npackage struct A {}",
        "public struct A {\n    /// Doc.\n    private var b = 1\n}",
        "public struct A {\n    /// Doc.\n    fileprivate func b() {}\n}",
        "public struct A {\n    /// Doc.\n    var b = 1\n}",
        "public struct A {\n    /// Doc.\n    private(set) var b = 1\n}",
        "struct A {\n    /// Doc.\n    public var b = 1\n}",
        "struct A {}\nextension A {\n    /// Doc.\n    public func b() {}\n}",
        "struct A { public struct B {} }\nextension A.B {\n    /// Doc.\n    public func c() {}\n}",
        "protocol A {\n    /// Doc.\n    func b()\n}",
        "enum A {\n    /// Doc.\n    case b\n}",
        "public enum A {\n    /// Doc.\n    struct B {}\n}",
        "extension Array {\n    /// Doc.\n    func b() {}\n}",
        "public extension Array {\n    /// Doc.\n    internal func b() {}\n}",
        "/// Doc.\n@_spi(Testing) public struct A {}",
    ])
    func aDocOnWhatUsersCannotSeeIsStray(_ source: String) {
        #expect(stray(source) == ["/// Doc."])
    }

    @Test(arguments: [
        "/// Doc.\npublic struct A {}",
        "/// Doc.\n@frozen public struct A {}",
        "/// Doc.\nopen class A {\n    /// Doc.\n    open func b() {}\n}",
        "/** Doc. */\npublic func a() {}",
        "public struct A {\n    /// Doc.\n    public private(set) var b = 1\n}",
        "public struct A {\n    #if DEBUG\n    /// Doc.\n    public var b = 1\n    #endif\n}",
        "public extension Array {\n    /// Doc.\n    func b() {}\n}",
        "extension Array {\n    /// Doc.\n    public func b() {}\n}",
        "public protocol A {\n    /// Doc.\n    associatedtype B\n    /// Doc.\n    func b()\n}",
        "public enum A {\n    /// Doc.\n    case b\n    /// Doc.\n    indirect case c(A)\n}",
        "/// Doc.\npublic macro A() = #externalMacro(module: \"M\", type: \"A\")",
    ])
    func aDocOnPublicAPIStays(_ source: String) {
        #expect(stray(source) == [])
    }

    @Test func publicInATargetNoProductExportsIsNotPublicAPI() {
        #expect(stray("/// Doc.\npublic struct A {}", path: "Sources/StoicLintCore/A.swift", isExported: false) == ["/// Doc."])
        let manifest = """
            let package = Package(products: [
                .library(name: "A", targets: ["B", "C"]),
                .executable(name: "D", targets: ["D"]),
                .plugin(name: "E", targets: ["E"]),
            ])
            """
        #expect(Repository.libraryTargets(inManifest: manifest) == ["B", "C"])
    }

    @Test(arguments: [
        #"let a = "https://example.com // not a comment""#,
        "let a = \"\"\"\n    // not a comment\n    /* nor this */\n    \"\"\"",
        ##"let a = #"/// not \"# + "// a comment""##,
        "let a = /\\/\\/ not a comment/",
    ])
    func slashesInAStringAreNotAComment(_ source: String) {
        #expect(stray(source) == [])
    }

    @Test func aDocTheSchemaMacroReadsStays() {
        let read = """
            /// Read.
            @Schema
            struct A {
                /// Read.
                var b = 1
                /// Not read: computed.
                var c: Int { 1 }
                /// Not read: a method.
                func d() {}
            }
            /// Read.
            @Schema
            enum E {
                /// Read.
                case f(Int)
            }
            /// Not read: raw values carry no doc.
            @Schema
            enum G: String { case h }
            """
        #expect(
            stray(read, isExported: false) == [
                "/// Not read: computed.", "/// Not read: a method.", "/// Not read: raw values carry no doc.",
            ])
    }

    @Test func aMarkerStaysOnlyWhereItsToolReadsIt() {
        let version = "// swift-tools-version: 6.4\nimport PackageDescription"
        #expect(stray(version, path: "Examples/Tour/Package.swift") == [])
        #expect(stray(version, path: "Sources/Stoic/A.swift").count == 1)
        #expect(stray("\n" + version, path: "Package.swift").count == 1)
        #expect(stray("// expect-error: no\nlet a = 1", path: "scripts/compile-fail/a.swift") == [])
        #expect(stray("// expect-error: no\nlet a = 1", path: "Tests/StoicTests/A.swift").count == 1)
        #expect(stray("// stoic:allow(force-try): a literal\nlet a = try! b()") == [])
        #expect(stray("// stoic:allow(force-try)\nlet a = try! b()").count == 1)
    }

    @Test func aShellCommentIsFoundWhereverItStarts() throws {
        let script = """
            #!/bin/sh
            # whole line
            run() { # after code
                echo "$(date # inside a substitution
                )"
            }
              # indented
            """
        #expect(
            try ShellScript.comments(in: script) == [
                Comment(line: 2, text: "# whole line"), Comment(line: 3, text: "# after code"),
                Comment(line: 4, text: "# inside a substitution"), Comment(line: 7, text: "# indented"),
            ])
    }

    @Test func aHashThatStartsNoShellCommentIsIgnored() throws {
        let script = ##"""
            #!/bin/sh
            echo "# quoted $# ${a#"# b"}" '# quoted' \# a#b ${#a} $((16#ff))
            cat <<EOF > "# file"
            # in a heredoc, it's text
            EOF
            cat <<-'END'
            	# indented
            	END
            case "$1" in a) echo 1 ;; esac
            """##
        #expect(try ShellScript.comments(in: script) == [])
        #expect(throws: ShellScript.Unreadable.self) { try ShellScript.comments(in: "echo \"never closed") }
    }

    @Test func aYAMLCommentIsFoundInTheFileAndInItsRunScripts() throws {
        let workflow = """
            # whole line
            on: push # after a value
            jobs:
              check:
                steps:
                  # between steps
                  - run: |
                      echo "# quoted"

                      # in a script
                      echo 1 # after code
                  - run: make # after a command
                  - name: Last
                    # between keys
                    run: >-
                      echo 2 # folded
            """
        #expect(
            try YAMLFile.comments(in: workflow) == [
                Comment(line: 1, text: "# whole line"), Comment(line: 2, text: "# after a value"),
                Comment(line: 6, text: "# between steps"), Comment(line: 10, text: "# in a script"),
                Comment(line: 11, text: "# after code"), Comment(line: 12, text: "# after a command"),
                Comment(line: 14, text: "# between keys"), Comment(line: 16, text: "# folded"),
            ])
    }

    @Test func aHashThatStartsNoYAMLCommentIsIgnored() throws {
        let workflow = """
            single: 'it''s # quoted'
            double: "a \\" # quoted"
            spanning: "first
              # still quoted"
            flow: { a: "# quoted", b: ['# quoted', c#d] }
            plain: it's a#b
            text: |
              # prose, not a script
            run: |
              echo "# quoted" '${{ a && '# b' || '' }}' $# a#b
              cat <<EOF
              # in a heredoc
              EOF
            after: value
            """
        #expect(try YAMLFile.comments(in: workflow) == [])
        #expect(throws: ShellScript.Unreadable.self) { try YAMLFile.comments(in: "run: |\n  echo \"never closed\n") }
    }
}
#endif
