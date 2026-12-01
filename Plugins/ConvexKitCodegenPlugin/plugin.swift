import Foundation
import PackagePlugin

@main
struct ConvexKitCodegenPlugin: CommandPlugin {
    func performCommand(context: PluginContext, arguments: [String]) async throws {
        let tool = try context.tool(named: "convexkit-codegen")
        try runCodegen(toolURL: tool.url, packageDirectory: context.package.directoryURL, arguments: arguments)
    }
}

#if canImport(XcodeProjectPlugin)
import XcodeProjectPlugin

extension ConvexKitCodegenPlugin: XcodeCommandPlugin {
    func performCommand(context: XcodePluginContext, arguments: [String]) throws {
        let tool = try context.tool(named: "convexkit-codegen")
        try runCodegen(toolURL: tool.url, packageDirectory: context.xcodeProject.directoryURL, arguments: arguments)
    }
}
#endif

private func runCodegen(toolURL: URL, packageDirectory: URL, arguments: [String]) throws {
    var extractor = ArgumentExtractor(arguments)
    // Strip any --target arguments that SwiftPM/Xcode may inject.
    _ = extractor.extractOption(named: "target")

    var forwarded = extractor.remainingArguments
    // Supply sensible defaults if the caller didn't pass --spec or --config and
    // conventional files exist at the root of the package.
    if !forwarded.contains("--spec") {
        let defaultSpec = packageDirectory.appendingPathComponent("function-spec.json")
        if FileManager.default.fileExists(atPath: defaultSpec.path) {
            forwarded.append(contentsOf: ["--spec", defaultSpec.path])
        }
    }
    if !forwarded.contains("--config") {
        let defaultConfig = packageDirectory.appendingPathComponent("convexkit-codegen.json")
        if FileManager.default.fileExists(atPath: defaultConfig.path) {
            forwarded.append(contentsOf: ["--config", defaultConfig.path])
        }
    }

    let process = Process()
    process.executableURL = toolURL
    process.currentDirectoryURL = packageDirectory
    process.arguments = forwarded
    try process.run()
    process.waitUntilExit()

    if process.terminationReason != .exit || process.terminationStatus != 0 {
        throw CodegenPluginError.failed(status: process.terminationStatus)
    }
}

private enum CodegenPluginError: Error, CustomStringConvertible {
    case failed(status: Int32)

    var description: String {
        switch self {
        case .failed(let status):
            "convexkit-codegen exited with status \(status)."
        }
    }
}
