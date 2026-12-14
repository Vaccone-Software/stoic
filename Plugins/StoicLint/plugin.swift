import Foundation
import PackagePlugin

@main
struct StoicLint: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        guard let module = target as? SourceModuleTarget else { return [] }
        let sources = module.sourceFiles(withSuffix: ".swift").map(\.url)
        return [
            try command(
                tool: context.tool(named: "stoic-lint").url,
                targetName: target.name,
                sources: sources,
                projectDirectory: context.package.directoryURL,
                workDirectory: context.pluginWorkDirectoryURL
            )
        ].compactMap { $0 }
    }
}

extension StoicLint {
    fileprivate func command(
        tool: URL,
        targetName: String,
        sources: [URL],
        projectDirectory: URL,
        workDirectory: URL
    ) throws -> Command? {
        guard !sources.isEmpty else { return nil }

        let stamp = workDirectory.appending(path: "\(targetName).stoic-lint-stamp")
        var arguments: [String] = ["--output", stamp.path(percentEncoded: false)]
        var inputs = sources

        let baseline = projectDirectory.appending(path: ".stoic-lint-baseline.json")
        if FileManager.default.fileExists(atPath: baseline.path(percentEncoded: false)) {
            arguments += ["--baseline", baseline.path(percentEncoded: false)]
            inputs.append(baseline)
        }
        arguments += sources.map { $0.path(percentEncoded: false) }

        return .buildCommand(
            displayName: "StoicLint \(targetName)",
            executable: tool,
            arguments: arguments,
            inputFiles: inputs,
            outputFiles: [stamp]
        )
    }
}

#if canImport(XcodeProjectPlugin)
import XcodeProjectPlugin

extension StoicLint: XcodeBuildToolPlugin {
    func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command] {
        let sources = target.inputFiles
            .filter { $0.type == .source && $0.url.pathExtension == "swift" }
            .map(\.url)
        return [
            try command(
                tool: context.tool(named: "stoic-lint").url,
                targetName: target.displayName,
                sources: sources,
                projectDirectory: context.xcodeProject.directoryURL,
                workDirectory: context.pluginWorkDirectoryURL
            )
        ].compactMap { $0 }
    }
}
#endif
