import Foundation

/// What `npx convex function-spec` prints: the functions of a deployment,
/// with the validators of their arguments and results.
public struct FunctionSpec: Decodable, Sendable {
    public var url: String?
    public var functions: [Function]

    public struct Function: Decodable, Sendable {
        /// Where the function is defined, like `"messages.js:list"`.
        /// Missing for HTTP actions, which have ``method`` and ``path`` instead.
        public var identifier: String?
        /// `"Query"`, `"Mutation"`, `"Action"` or `"HttpAction"`.
        public var functionType: String
        /// HTTP method for `"HttpAction"` entries (e.g. `"POST"`).
        public var method: String?
        /// Route path for `"HttpAction"` entries (e.g. `"/webhook"`).
        public var path: String?
        public var visibility: Visibility?
        /// Missing for HTTP actions.
        public var args: Validator?
        /// `nil` when the function doesn't declare what it returns.
        public var returns: Validator?

        public struct Visibility: Decodable, Sendable {
            public var kind: String
        }
    }

    public init(json: Data) throws {
        self = try JSONDecoder().decode(FunctionSpec.self, from: json)
    }
}

/// A Convex validator, as the function spec describes it.
public indirect enum Validator: Hashable, Sendable {
    case any
    case null
    case number
    case bigint
    case boolean
    case string
    case bytes
    case id(table: String)
    case literal(Literal)
    case array(Validator)
    case record(keys: Validator, values: Validator)
    case object([Field])
    case union([Validator])

    public struct Field: Hashable, Sendable {
        public var name: String
        public var validator: Validator
        public var isOptional: Bool
    }

    public enum Literal: Hashable, Sendable {
        case string(String)
        case number(Double)
        case boolean(Bool)
        /// A literal of a kind this generator doesn't model, like an int64.
        case other
    }
}

extension Validator: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type, value, tableName, keys, values
    }

    private struct FieldValue: Decodable {
        var fieldType: Validator
        var optional: Bool
    }

    private struct FieldName: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "any": self = .any
        case "null": self = .null
        case "number": self = .number
        case "bigint": self = .bigint
        case "boolean": self = .boolean
        case "string": self = .string
        case "bytes": self = .bytes
        case "id":
            self = .id(table: try container.decode(String.self, forKey: .tableName))
        case "literal":
            if let value = try? container.decode(String.self, forKey: .value) {
                self = .literal(.string(value))
            } else if let value = try? container.decode(Bool.self, forKey: .value) {
                self = .literal(.boolean(value))
            } else if let value = try? container.decode(Double.self, forKey: .value) {
                self = .literal(.number(value))
            } else {
                self = .literal(.other)
            }
        case "array":
            self = .array(try container.decode(Validator.self, forKey: .value))
        case "record":
            self = .record(
                keys: try container.decode(Validator.self, forKey: .keys),
                values: try container.decode(FieldValue.self, forKey: .values).fieldType)
        case "object":
            let fields = try container.nestedContainer(keyedBy: FieldName.self, forKey: .value)
            self = .object(
                try fields.allKeys.map { key in
                    let field = try fields.decode(FieldValue.self, forKey: key)
                    return Field(name: key.stringValue, validator: field.fieldType, isOptional: field.optional)
                }.sorted { Validator.fieldOrder($0.name, $1.name) })
        case "union":
            self = .union(try container.decode([Validator].self, forKey: .value))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "Unknown validator type \"\(type)\".")
        }
    }

    /// System fields first, then the rest by name. The spec lists fields in
    /// no particular order, and the generated code should be stable.
    static func fieldOrder(_ a: String, _ b: String) -> Bool {
        let system = ["_id", "_creationTime"]
        switch (system.firstIndex(of: a), system.firstIndex(of: b)) {
        case (let a?, let b?): return a < b
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return a < b
        }
    }
}
