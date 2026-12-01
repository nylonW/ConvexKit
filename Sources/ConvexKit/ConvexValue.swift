import Foundation
internal import ConvexKitBindings

/// A value Convex can store, take as an argument or return from a function.
///
/// You rarely need this type: functions take and return your own `Codable`
/// types. Use it for a field declared as `v.any()`, or to call a function
/// without declaring types for it.
///
/// Convex tells 64-bit integers (`v.int64()`) apart from numbers
/// (`v.number()`), so this type does too. Integer literals make a number, as
/// they do in JavaScript:
///
/// ```swift
/// let value: ConvexValue = ["count": 3, "big": .int64(3)]
/// ```
public enum ConvexValue: Sendable, Hashable {
    case null
    case int64(Int64)
    case float64(Double)
    case bool(Bool)
    case string(String)
    case bytes(Data)
    case array([ConvexValue])
    case object([String: ConvexValue])
}

extension ConvexValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .float64(Double(value)) }
    public init(floatLiteral value: Double) { self = .float64(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: ConvexValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, ConvexValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

extension ConvexValue {
    /// Converts `value` to a Convex value, the way it's sent to a function.
    public init(encoding value: some Encodable) throws {
        self = try ConvexEncoder().encode(value)
    }

    /// Converts this value to `type`, the way a function's result is.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try ConvexDecoder().decode(type, from: self)
    }
}

extension ConvexValue: Codable {
    public init(from decoder: any Decoder) throws {
        // `ConvexDecoder` never gets here. This is for other decoders, which
        // can't tell integers from numbers or bytes from strings.
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .float64(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([ConvexValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: ConvexValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        // `ConvexEncoder` never gets here either.
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .int64(let value): try container.encode(value)
        case .float64(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .bytes(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension ConvexValue {
    init(_ value: FfiValue) {
        switch value {
        case .null: self = .null
        case .int64(let value): self = .int64(value)
        case .float64(let value): self = .float64(value)
        case .boolean(let value): self = .bool(value)
        case .string(let value): self = .string(value)
        case .bytes(let value): self = .bytes(value)
        case .array(let values): self = .array(values.map(ConvexValue.init))
        case .object(let fields): self = .object(fields.mapValues(ConvexValue.init))
        }
    }

    var ffi: FfiValue {
        switch self {
        case .null: .null
        case .int64(let value): .int64(value: value)
        case .float64(let value): .float64(value: value)
        case .bool(let value): .boolean(value: value)
        case .string(let value): .string(value: value)
        case .bytes(let value): .bytes(value: value)
        case .array(let values): .array(values: values.map(\.ffi))
        case .object(let fields): .object(fields: fields.mapValues(\.ffi))
        }
    }
}
