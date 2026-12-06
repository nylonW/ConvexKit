import Foundation

/// Writes the Swift declarations of a deployment's functions.
///
/// For every public query, mutation and action there's a typed reference to
/// call it through, like `API.messages.list`, with types for its arguments
/// and its result made from the function's validators:
///
/// | Validator | Swift |
/// | --- | --- |
/// | `v.string()`, `v.boolean()`, `v.bytes()` | `String`, `Bool`, `Data` |
/// | `v.number()`, `v.int64()` | `Double`, `Int64` |
/// | `v.id("messages")` | `Id<API.Tables.messages>` |
/// | `v.array(x)`, `v.record(k, x)` | `[X]`, `[String: X]` |
/// | `v.object({...})` | a struct |
/// | an object with `_id` and `_creationTime` | `API.Doc.messages`, shared by all functions |
/// | `v.optional(x)`, `v.union(x, v.null())` | `X?` |
/// | `v.literal("a")`, a union of string literals | an enum with `String` raw values |
/// | `v.literal(2)`, a union of number literals | an enum with `Double` raw values |
/// | a union of objects told apart by a literal field | an enum with payloads |
/// | `v.null()` | `ConvexNull` |
/// | `v.any()`, any other union, no validator | `ConvexValue` |
///
/// A query that takes `paginationOpts` gets a `PaginatedQueryReference`. Its
/// argument type leaves `paginationOpts` out, since the client fills that
/// in, and its item type comes from the `page` field of what it returns.
/// Optional configuration loaded from a JSON file (`--config`) to customize
/// code generation, type overrides, and agent streaming queries.
public struct CodegenConfig: Codable, Hashable, Sendable {
    public var namespace: String?
    public var accessLevel: String?
    public var extraImports: [String]?
    /// Maps a Convex function name (e.g. `"messages:list"` or `"chat:page"`)
    /// to an explicit Swift return type (or item type for paginated queries).
    public var returnTypeOverrides: [String: String]?
    /// Convex function names explicitly emitted as `AgentMessageQueryReference`.
    public var agentMessageQueries: [String]?
    /// Automatically emit `AgentMessageQueryReference` for paginated queries
    /// that also accept `streamArgs`. Defaults to `true`.
    public var autoDetectAgentQueries: Bool?

    public init(
        namespace: String? = nil,
        accessLevel: String? = nil,
        extraImports: [String]? = nil,
        returnTypeOverrides: [String: String]? = nil,
        agentMessageQueries: [String]? = nil,
        autoDetectAgentQueries: Bool? = nil
    ) {
        self.namespace = namespace
        self.accessLevel = accessLevel
        self.extraImports = extraImports
        self.returnTypeOverrides = returnTypeOverrides
        self.agentMessageQueries = agentMessageQueries
        self.autoDetectAgentQueries = autoDetectAgentQueries
    }

    public init(json: Data) throws {
        self = try JSONDecoder().decode(CodegenConfig.self, from: json)
    }
}

public struct Generator {
    /// The name of the enum everything is nested in.
    public var namespace = "API"
    /// The access level of the generated declarations.
    public var accessLevel = "public"
    /// Extra Swift modules to import in the generated file (for custom override types).
    public var extraImports: [String] = []
    /// Maps Convex function names (e.g. `"messages:list"`) to custom Swift
    /// return types (or item types for paginated queries).
    public var returnTypeOverrides: [String: String] = [:]
    /// Convex function names explicitly emitted as `AgentMessageQueryReference`.
    public var agentMessageQueries: Set<String> = []
    /// Automatically detect paginated queries accepting `streamArgs` and emit
    /// `AgentMessageQueryReference`.
    public var autoDetectAgentQueries = true

    public init() {}

    public mutating func apply(_ config: CodegenConfig) {
        if let namespace = config.namespace { self.namespace = namespace }
        if let accessLevel = config.accessLevel { self.accessLevel = accessLevel }
        if let extraImports = config.extraImports { self.extraImports.append(contentsOf: extraImports) }
        if let overrides = config.returnTypeOverrides {
            for (key, value) in overrides {
                self.returnTypeOverrides[key] = value
            }
        }
        if let agentQueries = config.agentMessageQueries {
            self.agentMessageQueries.formUnion(agentQueries)
        }
        if let autoDetect = config.autoDetectAgentQueries {
            self.autoDetectAgentQueries = autoDetect
        }
    }

    public func generate(_ spec: FunctionSpec) -> String {
        var builder = Builder(
            namespace: namespace,
            extraImports: extraImports,
            returnTypeOverrides: returnTypeOverrides,
            agentMessageQueries: agentMessageQueries,
            autoDetectAgentQueries: autoDetectAgentQueries
        )
        return builder.build(spec, accessLevel: accessLevel)
    }
}

// MARK: - The declarations to write

private indirect enum Declaration {
    case structure(Structure)
    case stringEnum(name: String, cases: [(name: String, rawValue: String)])
    /// Raw values are Swift number literals, like `2` or `0.5`.
    case numberEnum(name: String, cases: [(name: String, rawValue: String)])
    case taggedUnion(TaggedUnion)
}

private struct Structure {
    var name: String
    var properties: [Property] = []
    var nested: [Declaration] = []

    /// Whether any property is named differently from its field, so that
    /// the names Swift would code the properties with are wrong.
    var needsCodingKeys: Bool {
        properties.contains { SwiftNames.unescaped($0.name) != $0.key }
    }
}

private struct Property {
    var name: String
    /// The name of the field in Convex, which the property is coded as.
    var key: String
    var type: String
    /// Whether the field may be null, yet has to be present.
    var encodesNull = false
    var defaultValue: String?
}

private struct TaggedUnion {
    var name: String
    /// The field whose literal value tells the variants apart.
    var tag: String
    var variants: [(caseName: String, tagValue: String, type: String)] = []
    var nested: [Declaration] = []
}

private struct Scope {
    var names = NameScope()
    var declarations: [Declaration] = []
}

private struct FunctionReference {
    var member: String
    var kind: String
    var name: String
    var args: String
    var output: String?
}

private final class Module {
    var functions: [FunctionReference] = []
    var scope = Scope()
    var members = NameScope()
    var children: [String: Module] = [:]
}

// MARK: - From validators to declarations

private struct Builder {
    let namespace: String
    let extraImports: [String]
    let returnTypeOverrides: [String: String]
    let agentMessageQueries: Set<String>
    let autoDetectAgentQueries: Bool
    var tables: Set<String> = []
    /// The document type of each table, with the validator it was made from.
    var documents: [String: Validator] = [:]
    var documentScope = Scope()
    var usesAgentModule = false

    init(
        namespace: String,
        extraImports: [String],
        returnTypeOverrides: [String: String],
        agentMessageQueries: Set<String>,
        autoDetectAgentQueries: Bool
    ) {
        self.namespace = namespace
        self.extraImports = extraImports
        self.returnTypeOverrides = returnTypeOverrides
        self.agentMessageQueries = agentMessageQueries
        self.autoDetectAgentQueries = autoDetectAgentQueries
    }

    mutating func build(_ spec: FunctionSpec, accessLevel: String) -> String {
        let root = Module()
        // Declared by the generator itself, further down.
        _ = root.members.unique("Tables")
        _ = root.members.unique("Doc")

        let kinds = ["Query": "QueryReference", "Mutation": "MutationReference", "Action": "ActionReference"]
        for function in spec.functions.sorted(by: { ($0.identifier ?? "") < ($1.identifier ?? "") }) {
            guard let kind = kinds[function.functionType],
                function.visibility?.kind ?? "public" == "public",
                let identifier = function.identifier,
                let colon = identifier.lastIndex(of: ":")
            else { continue }
            var path = String(identifier[..<colon])
            let export = String(identifier[identifier.index(after: colon)...])
            if path.hasSuffix(".js") { path.removeLast(3) }
            let functionName = "\(path):\(export)"

            var module = root
            for component in path.split(separator: "/").map(String.init) {
                if let child = module.children[component] {
                    module = child
                } else {
                    let child = Module()
                    module.children[component] = child
                    module = child
                }
            }

            let typeName = SwiftNames.typeName(export)
            var argumentFields: [Validator.Field]?
            if case .object(let fields)? = function.args { argumentFields = fields }
            // A query that takes the options `.paginate()` needs is loaded a
            // page at a time, with the client supplying those options.
            let isPaginated = kind == "QueryReference" && argumentFields?.contains(where: Self.isPaginationOptions) == true
            if isPaginated { argumentFields?.removeAll(where: Self.isPaginationOptions) }

            let returnOverride = returnTypeOverrides[functionName]
            let hasStreamArgs = argumentFields?.contains(where: Self.isStreamArgs) == true
            let isAgentQuery =
                isPaginated
                && (agentMessageQueries.contains(functionName)
                    || (autoDetectAgentQueries && hasStreamArgs && returnOverride == nil))
            if isAgentQuery {
                argumentFields?.removeAll(where: Self.isStreamArgs)
                usesAgentModule = true
            }

            let args: String
            switch argumentFields {
            case let fields? where fields.isEmpty:
                args = "NoArgs"
            case let fields?:
                args = structure(fields, named: "\(typeName)Args", in: &module.scope)
            case nil:
                args = "[String: ConvexValue]"
            }

            let resolvedKind: String
            let output: String?
            if isAgentQuery {
                resolvedKind = "AgentMessageQueryReference"
                output = nil
            } else if isPaginated {
                resolvedKind = "PaginatedQueryReference"
                if let returnOverride {
                    output = returnOverride
                } else if case .object(let fields)? = function.returns,
                    case .array(let item)? = fields.first(where: { $0.name == "page" })?.validator
                {
                    output = type(for: item, named: "\(typeName)Item", in: &module.scope).name
                } else {
                    output = "ConvexValue"
                }
            } else {
                resolvedKind = kind
                output =
                    returnOverride
                    ?? function.returns.map { type(for: $0, named: "\(typeName)Result", in: &module.scope).name }
                    ?? "ConvexValue"
            }
            module.functions.append(
                FunctionReference(
                    member: module.members.unique(SwiftNames.memberName(export)),
                    kind: resolvedKind,
                    name: functionName,
                    args: args,
                    output: output))
        }

        var writer = Writer(accessLevel: accessLevel)
        writer.line("// Generated by convexkit-codegen from a Convex function spec. Do not edit.")
        writer.line("//")
        writer.line("// To regenerate it after changing your Convex functions:")
        writer.line("//")
        writer.line("//     npx convex function-spec > function-spec.json")
        writer.line("//     convexkit-codegen --spec function-spec.json --output <this file>")
        writer.line()
        writer.line("import ConvexKit")
        var additionalImports = Set(extraImports)
        if usesAgentModule {
            additionalImports.insert("ConvexKitAgent")
        }
        additionalImports.remove("ConvexKit")
        additionalImports.remove("Foundation")
        for moduleName in additionalImports.sorted() {
            writer.line("import \(moduleName)")
        }
        writer.line("import Foundation")
        writer.line()
        writer.block("\(accessLevel) enum \(namespace)") { writer in
            write(root, to: &writer)

            writer.separator()
            writer.line("/// The tables that IDs point into, as in `Id<\(namespace).Tables.messages>`.")
            writer.block("\(accessLevel) enum Tables") { writer in
                for table in tables.sorted() {
                    writer.line("\(accessLevel) enum \(SwiftNames.memberName(table)) {}")
                }
            }

            writer.separator()
            writer.line("/// Documents, as the deployment's functions return them.")
            writer.line("///")
            writer.line("/// A table has a type here once a function returns its documents whole, with")
            writer.line("/// `_id` and `_creationTime`. All functions that return the same fields share it.")
            writer.block("\(accessLevel) enum Doc") { writer in
                for declaration in documentScope.declarations {
                    writer.separator()
                    write(declaration, to: &writer)
                }
            }
        }
        return writer.text
    }

    /// Whether a field is the `paginationOpts` argument of a paginated query.
    private static func isPaginationOptions(_ field: Validator.Field) -> Bool {
        guard field.name == "paginationOpts", case .object(let options) = field.validator else { return false }
        let names = Set(options.map(\.name))
        return names.isSuperset(of: ["numItems", "cursor"])
    }

    /// Whether a field is the `streamArgs` argument of a `@convex-dev/agent`
    /// streaming message query.
    private static func isStreamArgs(_ field: Validator.Field) -> Bool {
        guard field.name == "streamArgs" else { return false }
        switch field.validator {
        case .any, .object, .union: return true
        default: return false
        }
    }

    private mutating func type(
        for validator: Validator, named name: String, in scope: inout Scope
    ) -> (name: String, isNullable: Bool) {
        switch validator {
        case .any: return ("ConvexValue", false)
        case .null: return ("ConvexNull", false)
        case .number: return ("Double", false)
        case .bigint: return ("Int64", false)
        case .boolean: return ("Bool", false)
        case .string: return ("String", false)
        case .bytes: return ("Data", false)
        case .id(let table):
            tables.insert(table)
            return ("Id<\(namespace).Tables.\(SwiftNames.memberName(table))>", false)
        case .literal(.string(let value)):
            return (stringEnum([value], named: name, in: &scope), false)
        case .literal(.number(let value)):
            return (numberEnum([value], named: name, in: &scope), false)
        case .literal(.boolean): return ("Bool", false)
        case .literal(.other): return ("ConvexValue", false)
        case .array(let element):
            return ("[\(type(for: element, named: "\(name)Item", in: &scope).name)]", false)
        case .record(_, let values):
            return ("[String: \(type(for: values, named: "\(name)Value", in: &scope).name)]", false)
        case .object(let fields):
            return (structure(fields, named: name, in: &scope), false)
        case .union(let variants):
            let present = variants.filter { $0 != .null }
            let isNullable = present.count < variants.count
            guard !present.isEmpty else { return ("ConvexNull", false) }
            let base = union(present, named: name, in: &scope)
            // A ConvexValue can be null itself.
            guard isNullable, base != "ConvexValue" else { return (base, false) }
            return ("\(base)?", true)
        }
    }

    private mutating func union(_ variants: [Validator], named name: String, in scope: inout Scope) -> String {
        if variants.count == 1 {
            return type(for: variants[0], named: name, in: &scope).name
        }
        let literals = variants.compactMap { variant -> String? in
            if case .literal(.string(let value)) = variant { value } else { nil }
        }
        if literals.count == variants.count {
            return stringEnum(literals, named: name, in: &scope)
        }
        let numbers = variants.compactMap { variant -> Double? in
            if case .literal(.number(let value)) = variant { value } else { nil }
        }
        if numbers.count == variants.count {
            return numberEnum(numbers, named: name, in: &scope)
        }
        if let tagged = taggedUnion(variants, named: name, in: &scope) {
            return tagged
        }
        return "ConvexValue"
    }

    private mutating func stringEnum(_ values: [String], named name: String, in scope: inout Scope) -> String {
        let typeName = scope.names.unique(SwiftNames.typeName(name))
        var caseNames = NameScope()
        let cases = values.map { (name: caseNames.unique(SwiftNames.caseName($0)), rawValue: $0) }
        scope.declarations.append(.stringEnum(name: typeName, cases: cases))
        return typeName
    }

    private mutating func numberEnum(_ values: [Double], named name: String, in scope: inout Scope) -> String {
        let typeName = scope.names.unique(SwiftNames.typeName(name))
        var caseNames = NameScope()
        var seen = Set<Double>()
        // Swift doesn't allow two cases with the same raw value.
        let cases = values.filter { seen.insert($0).inserted }.map { value in
            (name: caseNames.unique(SwiftNames.caseName(number: value)), rawValue: SwiftNames.literal(number: value))
        }
        scope.declarations.append(.numberEnum(name: typeName, cases: cases))
        return typeName
    }

    /// Makes an enum with payloads for a union of objects that all have a
    /// field holding a different string literal, like `kind` or `type`.
    private mutating func taggedUnion(
        _ variants: [Validator], named name: String, in scope: inout Scope
    ) -> String? {
        let objects = variants.compactMap { variant -> [Validator.Field]? in
            if case .object(let fields) = variant { fields } else { nil }
        }
        guard objects.count == variants.count else { return nil }

        func tagValues(_ field: String) -> [String]? {
            let values = objects.compactMap { fields -> String? in
                guard let match = fields.first(where: { $0.name == field }), !match.isOptional,
                    case .literal(.string(let value)) = match.validator
                else { return nil }
                return value
            }
            return values.count == objects.count && Set(values).count == values.count ? values : nil
        }
        let candidates = objects[0].map(\.name).sorted { a, b in
            let preferred = ["type", "kind"]
            return (preferred.firstIndex(of: a) ?? preferred.count, a) < (preferred.firstIndex(of: b) ?? preferred.count, b)
        }
        guard let tag = candidates.first(where: { tagValues($0) != nil }), let values = tagValues(tag) else {
            return nil
        }

        var union = TaggedUnion(name: scope.names.unique(SwiftNames.typeName(name)), tag: tag)
        var inner = Scope()
        var caseNames = NameScope()
        for (fields, value) in zip(objects, values) {
            let type = structure(fields, named: SwiftNames.typeName(value), in: &inner, allowDocument: false)
            union.variants.append((caseNames.unique(SwiftNames.caseName(value)), value, type))
        }
        union.nested = inner.declarations
        scope.declarations.append(.taggedUnion(union))
        return union.name
    }

    private mutating func structure(
        _ fields: [Validator.Field], named name: String, in scope: inout Scope, allowDocument: Bool = true
    ) -> String {
        // An object with the system fields is a document of the table its ID
        // points into. Every function returning the same fields shares one
        // type for it.
        if allowDocument, let idField = fields.first(where: { $0.name == "_id" }), !idField.isOptional,
            case .id(let table) = idField.validator, fields.contains(where: { $0.name == "_creationTime" })
        {
            let reference = "\(namespace).Doc.\(SwiftNames.memberName(table))"
            if let existing = documents[table] {
                if existing == .object(fields) { return reference }
            } else {
                documents[table] = .object(fields)
                tables.insert(table)
                _ = documentScope.names.unique(SwiftNames.memberName(table))
                let declaration = makeStructure(fields, named: SwiftNames.memberName(table))
                documentScope.declarations.append(.structure(declaration))
                return reference
            }
        }
        let declaration = makeStructure(fields, named: scope.names.unique(SwiftNames.typeName(name)))
        scope.declarations.append(.structure(declaration))
        return declaration.name
    }

    private mutating func makeStructure(_ fields: [Validator.Field], named name: String) -> Structure {
        var structure = Structure(name: name)
        var inner = Scope()
        var propertyNames = NameScope()
        // Not to be hidden by a nested type.
        _ = inner.names.unique(name)
        for field in fields {
            let resolved = type(for: field.validator, named: field.name, in: &inner)
            var property = Property(
                name: propertyNames.unique(SwiftNames.memberName(field.name)), key: field.name,
                type: resolved.name)
            if field.isOptional {
                if !resolved.isNullable { property.type += "?" }
                property.defaultValue = "nil"
            } else if resolved.isNullable {
                property.encodesNull = true
            } else if case .literal(let literal) = field.validator {
                // The only value there is.
                switch literal {
                case .string(let value): property.defaultValue = ".\(SwiftNames.caseName(value))"
                case .number(let value): property.defaultValue = ".\(SwiftNames.caseName(number: value))"
                case .boolean(let value): property.defaultValue = "\(value)"
                case .other: break
                }
            }
            structure.properties.append(property)
        }
        structure.nested = inner.declarations
        return structure
    }

    // MARK: - Writing

    private func write(_ module: Module, to writer: inout Writer) {
        for function in module.functions {
            writer.separator()
            let kind: String
            switch function.kind {
            case "PaginatedQueryReference": kind = "paginated query"
            case "AgentMessageQueryReference": kind = "agent message query"
            default: kind = function.kind.dropLast("Reference".count).lowercased()
            }
            writer.line("/// The \(kind) `\(function.name)`.")
            let genericArgs = function.output.map { "\(function.args), \($0)" } ?? function.args
            writer.line(
                "\(writer.accessLevel) static let \(function.member) = "
                    + "\(function.kind)<\(genericArgs)>(\(SwiftNames.literal(function.name)))")
        }
        for declaration in module.scope.declarations {
            writer.separator()
            write(declaration, to: &writer)
        }
        for (name, child) in module.children.sorted(by: { $0.key < $1.key }) {
            writer.separator()
            writer.block("\(writer.accessLevel) enum \(module.members.unique(SwiftNames.memberName(name)))") { writer in
                write(child, to: &writer)
            }
        }
    }

    private func write(_ declaration: Declaration, to writer: inout Writer) {
        let access = writer.accessLevel
        switch declaration {
        case .stringEnum(let name, let cases):
            writer.block("\(access) enum \(name): String, Codable, Hashable, Sendable, CaseIterable") { writer in
                for (name, rawValue) in cases {
                    writer.line("case \(name) = \(SwiftNames.literal(rawValue))")
                }
            }

        case .numberEnum(let name, let cases):
            writer.block("\(access) enum \(name): Double, Codable, Hashable, Sendable, CaseIterable") { writer in
                for (name, rawValue) in cases {
                    writer.line("case \(name) = \(rawValue)")
                }
            }

        case .structure(let structure):
            // A document can be used in SwiftUI lists as it is, unless it has
            // an `id` field of its own.
            let isDocument =
                structure.properties.contains { $0.key == "_id" }
                && !structure.properties.contains { $0.name == "id" }
            let conformances = "Codable, Hashable, Sendable" + (isDocument ? ", Identifiable" : "")
            writer.block("\(access) struct \(structure.name): \(conformances)") { writer in
                for property in structure.properties {
                    writer.line("\(access) var \(property.name): \(property.type)")
                }
                if isDocument, let id = structure.properties.first(where: { $0.key == "_id" }) {
                    writer.separator()
                    writer.line("\(access) var id: \(id.type) { \(id.name) }")
                }

                writer.separator()
                let parameters = structure.properties.map { property in
                    "\(property.name): \(property.type)" + (property.defaultValue.map { " = \($0)" } ?? "")
                }
                if parameters.isEmpty {
                    writer.line("\(access) init() {}")
                } else {
                    writer.block("\(access) init(\(parameters.joined(separator: ", ")))") { writer in
                        for property in structure.properties {
                            writer.line("self.\(property.name) = \(property.name)")
                        }
                    }
                }

                if structure.needsCodingKeys {
                    writer.separator()
                    writer.block("private enum CodingKeys: String, CodingKey") { writer in
                        for property in structure.properties {
                            writer.line("case \(property.name) = \(SwiftNames.literal(property.key))")
                        }
                    }
                }

                // Swift leaves a nil property out when it encodes, but a
                // field that may be null still has to be there.
                if structure.properties.contains(where: \.encodesNull) {
                    writer.separator()
                    writer.block("\(access) func encode(to encoder: any Encoder) throws") { writer in
                        writer.line("var container = encoder.container(keyedBy: CodingKeys.self)")
                        for property in structure.properties {
                            let isOptional = property.type.hasSuffix("?") && !property.encodesNull
                            let method = isOptional ? "encodeIfPresent" : "encode"
                            writer.line("try container.\(method)(\(property.name), forKey: .\(property.name))")
                        }
                    }
                }

                for nested in structure.nested {
                    writer.separator()
                    write(nested, to: &writer)
                }
            }

        case .taggedUnion(let union):
            writer.block("\(access) enum \(union.name): Codable, Hashable, Sendable") { writer in
                for variant in union.variants {
                    writer.line("case \(variant.caseName)(\(variant.type))")
                }

                writer.separator()
                writer.block("private enum TagKey: String, CodingKey") { writer in
                    writer.line("case tag = \(SwiftNames.literal(union.tag))")
                }

                writer.separator()
                writer.block("\(access) init(from decoder: any Decoder) throws") { writer in
                    writer.line("let container = try decoder.container(keyedBy: TagKey.self)")
                    writer.line("let tag = try container.decode(String.self, forKey: .tag)")
                    writer.line("switch tag {")
                    for variant in union.variants {
                        writer.line(
                            "case \(SwiftNames.literal(variant.tagValue)): "
                                + "self = .\(variant.caseName)(try \(variant.type)(from: decoder))")
                    }
                    writer.line("default:")
                    writer.indented { writer in
                        writer.line("throw DecodingError.dataCorruptedError(")
                        writer.indented { writer in
                            writer.line(
                                "forKey: .tag, in: container, debugDescription: "
                                    + "\"Unknown \(union.tag) \\\"\\(tag)\\\".\")")
                        }
                    }
                    writer.line("}")
                }

                writer.separator()
                writer.block("\(access) func encode(to encoder: any Encoder) throws") { writer in
                    writer.line("switch self {")
                    for variant in union.variants {
                        writer.line("case .\(variant.caseName)(let value): try value.encode(to: encoder)")
                    }
                    writer.line("}")
                }

                for nested in union.nested {
                    writer.separator()
                    write(nested, to: &writer)
                }
            }
        }
    }
}

/// Collects lines of Swift, indented by nesting.
private struct Writer {
    let accessLevel: String
    private(set) var text = ""
    private var depth = 0
    /// Whether the next line should have an empty line before it.
    private var wantsSeparator = false
    /// Whether anything was written in the current block yet.
    private var isAtBlockStart = true

    init(accessLevel: String) {
        self.accessLevel = accessLevel
    }

    mutating func line(_ line: String = "") {
        if wantsSeparator, !isAtBlockStart { text += "\n" }
        wantsSeparator = false
        isAtBlockStart = false
        text += line.isEmpty ? "\n" : String(repeating: "    ", count: depth) + line + "\n"
    }

    /// Asks for an empty line before whatever comes next in this block.
    mutating func separator() {
        wantsSeparator = true
    }

    mutating func indented(_ body: (inout Writer) -> Void) {
        depth += 1
        body(&self)
        depth -= 1
    }

    mutating func block(_ header: String, _ body: (inout Writer) -> Void) {
        line("\(header) {")
        isAtBlockStart = true
        indented(body)
        wantsSeparator = false
        isAtBlockStart = false
        text += String(repeating: "    ", count: depth) + "}\n"
    }
}
