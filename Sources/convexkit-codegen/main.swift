import ConvexKitCodegen
import Foundation

let usage = """
    Generates Swift declarations for the functions of a Convex deployment.

    usage: convexkit-codegen [--spec <file>] [--output <file>] [--namespace <name>] [--access-level <level>]

      --spec <file>           The output of `npx convex function-spec`. Read from standard input if left out.
      --output <file>         Where to write the Swift code. Written to standard output if left out.
      --namespace <name>      The enum everything is nested in. Defaults to API.
      --access-level <level>  public, package or internal. Defaults to public.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("convexkit-codegen: \(message)\n".utf8))
    exit(1)
}

var specPath: String?
var outputPath: String?
var generator = Generator()

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    func value() -> String {
        guard let value = arguments.next() else { fail("\(argument) needs a value.\n\n\(usage)") }
        return value
    }
    switch argument {
    case "--spec": specPath = value()
    case "--output": outputPath = value()
    case "--namespace": generator.namespace = value()
    case "--access-level":
        generator.accessLevel = value()
        guard ["public", "package", "internal"].contains(generator.accessLevel) else {
            fail("The access level has to be public, package or internal.")
        }
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        fail("Unknown argument \(argument).\n\n\(usage)")
    }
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
