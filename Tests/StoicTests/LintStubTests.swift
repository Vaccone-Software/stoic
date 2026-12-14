import Foundation
import StoicTesting
import Testing

@Suite("stoic-lint: built without the Lint trait")
struct LintStubTests {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static var tool: URL? {
        let build = root.appending(path: ".build")
        var candidates = [Bundle.main.bundleURL, build.appending(path: "out/Products/Debug"), build.appending(path: "debug")]
        if let triples = try? FileManager.default.contentsOfDirectory(atPath: build.path()) {
            candidates += triples.map { build.appending(path: "\($0)/debug") }
        }
        return candidates.map { $0.appending(path: "stoic-lint") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path()) }
    }

    @Test(.failureMode("design/13", "the plugin is attached but the Lint trait is off"))
    func theStubFailsTheBuildAndSaysHowToGetTheTool() async throws {
        let tool = try #require(Self.tool, "stoic-lint is not built")
        let finished = try await runOffThePool(tool, ["--output", "/dev/null", "Sources"], timeout: .seconds(60))
        let run = try #require(finished, "stoic-lint did not finish in time, or the test was cancelled")
        let output = run.output
        let isStub = output.contains("built without the Lint trait")
        if !isStub, output.contains("no such file or directory") { return }
        #expect(isStub, "expected the stub, got: \(output)")
        #expect(run.status == 2)
        #expect(output.contains("traits: [\"Lint\"]"))
    }
}
