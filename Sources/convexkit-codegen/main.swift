import ConvexKitCodegen
import Foundation

let usage = """
    Generates Swift declarations for the functions of a Convex deployment.

    usage: convexkit-codegen [--spec <file>] [--output <file>] [--config <file>]
                             [--namespace <name>] [--access-level <level>]
                             [--return-type <function=SwiftType>]...
                             [--import <Module>]...
                             [--agent-query <function>]...
                             [--no-agent-detection]

      --spec <file>                 The output of `npx convex function-spec`. Read from standard input if left out.
      --output <file>               Where to write the Swift code. Written to standard output if left out.
      --config <file>               Optional JSON configuration file (`CodegenConfig`).
      --namespace <name>            The enum everything is nested in. Defaults to API.
      --access-level <level>        public, package or internal. Defaults to public.
      --return-type <fn=Type>       Override the Swift return type (or paginated item type) of `fn` (repeatable).
      --import <Module>             Add an extra `import <Module>` to the generated file (repeatable).
      --agent-query <fn>            Emit `AgentMessageQueryReference` for `fn` (repeatable).
      --no-agent-detection          Disable automatic `AgentMessageQueryReference` detection for `streamArgs` queries.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("convexkit-codegen: \(message)\n".utf8))
    exit(1)
}

var specPath: String?
var outputPath: String?
var configPath: String?
var namespaceOverride: String?
var accessLevelOverride: String?
var returnTypeOverrides: [String: String] = [:]
var extraImports: [String] = []
var agentQueries: [String] = []
var disableAgentDetection = false

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    func value() -> String {
        guard let value = arguments.next() else { fail("\(argument) needs a value.\n\n\(usage)") }
        return value
    }
    switch argument {
    case "--spec": specPath = value()
    case "--output": outputPath = value()
    case "--config": configPath = value()
    case "--namespace": namespaceOverride = value()
    case "--access-level":
        let level = value()
        guard ["public", "package", "internal"].contains(level) else {
            fail("The access level has to be public, package or internal.")
        }
        accessLevelOverride = level
    case "--return-type":
        let raw = value()
        guard let eq = raw.firstIndex(of: "="), eq != raw.startIndex, raw.index(after: eq) != raw.endIndex else {
            fail("--return-type expects <function=SwiftType>, got \(raw).")
        }
        let fn = String(raw[..<eq])
        let swiftType = String(raw[raw.index(after: eq)...])
        returnTypeOverrides[fn] = swiftType
    case "--import":
        extraImports.append(value())
    case "--agent-query":
        agentQueries.append(value())
    case "--no-agent-detection":
        disableAgentDetection = true
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        fail("Unknown argument \(argument).\n\n\(usage)")
    }
}

var generator = Generator()
if let configPath {
    guard let configData = FileManager.default.contents(atPath: configPath) else {
        fail("Can't read config file \(configPath).")
    }
    do {
        generator.apply(try CodegenConfig(json: configData))
    } catch {
        fail("Invalid config file \(configPath): \(error)")
    }
}
if let namespaceOverride { generator.namespace = namespaceOverride }
if let accessLevelOverride { generator.accessLevel = accessLevelOverride }
generator.extraImports.append(contentsOf: extraImports)
for (fn, type) in returnTypeOverrides {
    generator.returnTypeOverrides[fn] = type
}
generator.agentMessageQueries.formUnion(agentQueries)
if disableAgentDetection {
    generator.autoDetectAgentQueries = false
}

let json: Data
if let specPath {
    guard let contents = FileManager.default.contents(atPath: specPath) else {
        fail("Can't read \(specPath).")
    }
    json = contents
} else {
    json = FileHandle.standardInput.readDataToEndOfFile()
}

let spec: FunctionSpec
do {
    spec = try FunctionSpec(json: json)
} catch {
    fail("That isn't a function spec, as `npx convex function-spec` prints it: \(error)")
}

let code = generator.generate(spec)
if let outputPath {
    do {
        try code.write(toFile: outputPath, atomically: true, encoding: .utf8)
    } catch {
        fail("Can't write \(outputPath): \(error.localizedDescription)")
    }
} else {
    print(code, terminator: "")
}
