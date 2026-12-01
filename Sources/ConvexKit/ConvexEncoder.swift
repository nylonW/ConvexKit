import Foundation

/// Turns `Encodable` values into Convex values.
///
/// Swift types map to Convex types like this:
///
/// - `Int64` and `UInt64` become a 64-bit integer (`v.int64()`).
/// - Every other integer type, `Double` and `Float` become a number
///   (`v.number()`). An `Int` too large for a number to hold exactly throws.
/// - `Data` becomes bytes (`v.bytes()`).
/// - `Date` becomes a number of milliseconds since 1970, like `Date.now()`
///   and `_creationTime` in Convex.
/// - A `nil` property is left out, which is what `v.optional()` expects. For a
///   field that must be present and may be null, write `encode(to:)` yourself
///   and call `encode`, not `encodeIfPresent`. Generated types do.
struct ConvexEncoder {
    func encode(_ value: some Encodable) throws -> ConvexValue {
        let node = EncodingNode()
        try node.encode(value, codingPath: [])
        return node.value
    }
}

/// A value under construction. Containers hold a reference to their node, so
/// they can keep filling it in after the encoder that made them is gone.
private final class EncodingNode {
    enum Storage {
        case empty
        case value(ConvexValue)
        case array([EncodingNode])
        case object([String: EncodingNode])
    }

    var storage = Storage.empty

    var value: ConvexValue {
        switch storage {
        // A type that encodes nothing, like an empty struct, is an object.
        case .empty: .object([:])
        case .value(let value): value
        case .array(let nodes): .array(nodes.map(\.value))
        case .object(let nodes): .object(nodes.mapValues(\.value))
        }
    }

    func encode(_ value: some Encodable, codingPath: [any CodingKey]) throws {
        switch value {
        case let value as ConvexValue:
            storage = .value(value)
        case let value as Data:
            storage = .value(.bytes(value))
        case let value as Date:
            storage = .value(.float64(value.timeIntervalSince1970 * 1000))
        default:
            try value.encode(to: NodeEncoder(node: self, codingPath: codingPath))
        }
    }

    func encodeInteger(_ value: some FixedWidthInteger, codingPath: [any CodingKey]) throws {
        // Numbers are doubles, which hold integers up to 2^53 exactly.
        guard let exact = Double(exactly: value) else {
            throw EncodingError.invalidValue(
                value,
                .init(
                    codingPath: codingPath,
                    debugDescription:
                        "\(value) is too large for a Convex number. Use Int64 for a v.int64() field."
                ))
        }
        storage = .value(.float64(exact))
    }

    func append() -> EncodingNode {
        var nodes: [EncodingNode] = if case .array(let nodes) = storage { nodes } else { [] }
        let node = EncodingNode()
        nodes.append(node)
        storage = .array(nodes)
        return node
    }

    func child(_ key: String) -> EncodingNode {
        var nodes: [String: EncodingNode] = if case .object(let nodes) = storage { nodes } else { [:] }
        let node = EncodingNode()
        nodes[key] = node
        storage = .object(nodes)
        return node
    }

    var count: Int {
        if case .array(let nodes) = storage { nodes.count } else { 0 }
    }
}

private struct NodeEncoder: Encoder {
    let node: EncodingNode
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        if case .object = node.storage {} else { node.storage = .object([:]) }
        return KeyedEncodingContainer(KeyedContainer<Key>(node: node, codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        if case .array = node.storage {} else { node.storage = .array([]) }
        return UnkeyedContainer(node: node, codingPath: codingPath)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        SingleValueContainer(node: node, codingPath: codingPath)
    }
}

private struct KeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let node: EncodingNode
    let codingPath: [any CodingKey]

    private func child(_ key: Key) -> (EncodingNode, [any CodingKey]) {
        (node.child(key.stringValue), codingPath + [key])
    }

    mutating func encodeNil(forKey key: Key) throws { child(key).0.storage = .value(.null) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { child(key).0.storage = .value(.bool(value)) }
    mutating func encode(_ value: String, forKey key: Key) throws { child(key).0.storage = .value(.string(value)) }
    mutating func encode(_ value: Double, forKey key: Key) throws { child(key).0.storage = .value(.float64(value)) }
    mutating func encode(_ value: Float, forKey key: Key) throws { child(key).0.storage = .value(.float64(Double(value))) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { child(key).0.storage = .value(.int64(value)) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws {
        let (node, path) = child(key)
        try node.encode(value, codingPath: path)
    }
    mutating func encode(_ value: Int, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try integer(value, key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try integer(value, key) }

    private func integer(_ value: some FixedWidthInteger, _ key: Key) throws {
        let (node, path) = child(key)
        try node.encodeInteger(value, codingPath: path)
    }

    mutating func encode(_ value: some Encodable, forKey key: Key) throws {
        let (node, path) = child(key)
        try node.encode(value, codingPath: path)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let (node, path) = child(key)
        return NodeEncoder(node: node, codingPath: path).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        let (node, path) = child(key)
        return NodeEncoder(node: node, codingPath: path).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder {
        NodeEncoder(node: node.child("super"), codingPath: codingPath)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        let (node, path) = child(key)
        return NodeEncoder(node: node, codingPath: path)
    }
}

private struct IndexKey: CodingKey {
    let intValue: Int?
    var stringValue: String { "Index \(intValue ?? 0)" }
    init(_ index: Int) { intValue = index }
    init?(intValue: Int) { self.intValue = intValue }
    init?(stringValue: String) { nil }
}

private struct UnkeyedContainer: UnkeyedEncodingContainer {
    let node: EncodingNode
    let codingPath: [any CodingKey]
    var count: Int { node.count }

    private func next() -> (EncodingNode, [any CodingKey]) {
        let path = codingPath + [IndexKey(count)]
        return (node.append(), path)
    }

    mutating func encodeNil() throws { next().0.storage = .value(.null) }
    mutating func encode(_ value: Bool) throws { next().0.storage = .value(.bool(value)) }
    mutating func encode(_ value: String) throws { next().0.storage = .value(.string(value)) }
    mutating func encode(_ value: Double) throws { next().0.storage = .value(.float64(value)) }
    mutating func encode(_ value: Float) throws { next().0.storage = .value(.float64(Double(value))) }
    mutating func encode(_ value: Int64) throws { next().0.storage = .value(.int64(value)) }
    mutating func encode(_ value: Int) throws { try integer(value) }
    mutating func encode(_ value: Int8) throws { try integer(value) }
    mutating func encode(_ value: Int16) throws { try integer(value) }
    mutating func encode(_ value: Int32) throws { try integer(value) }
    mutating func encode(_ value: UInt) throws { try integer(value) }
    mutating func encode(_ value: UInt8) throws { try integer(value) }
    mutating func encode(_ value: UInt16) throws { try integer(value) }
    mutating func encode(_ value: UInt32) throws { try integer(value) }

    private func integer(_ value: some FixedWidthInteger) throws {
        let (node, path) = next()
        try node.encodeInteger(value, codingPath: path)
    }

    mutating func encode(_ value: some Encodable) throws {
        let (node, path) = next()
        try node.encode(value, codingPath: path)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        let (node, path) = next()
        return NodeEncoder(node: node, codingPath: path).container(keyedBy: keyType)
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        let (node, path) = next()
        return NodeEncoder(node: node, codingPath: path).unkeyedContainer()
    }

    mutating func superEncoder() -> any Encoder {
        let (node, path) = next()
        return NodeEncoder(node: node, codingPath: path)
    }
}

private struct SingleValueContainer: SingleValueEncodingContainer {
    let node: EncodingNode
    let codingPath: [any CodingKey]

    mutating func encodeNil() throws { node.storage = .value(.null) }
    mutating func encode(_ value: Bool) throws { node.storage = .value(.bool(value)) }
    mutating func encode(_ value: String) throws { node.storage = .value(.string(value)) }
    mutating func encode(_ value: Double) throws { node.storage = .value(.float64(value)) }
    mutating func encode(_ value: Float) throws { node.storage = .value(.float64(Double(value))) }
    mutating func encode(_ value: Int64) throws { node.storage = .value(.int64(value)) }
    mutating func encode(_ value: UInt64) throws {
        guard let exact = Int64(exactly: value) else {
            throw EncodingError.invalidValue(
                value,
                .init(codingPath: codingPath, debugDescription: "\(value) is too large for a Convex int64."))
        }
        node.storage = .value(.int64(exact))
    }
    mutating func encode(_ value: Int) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: Int8) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: Int16) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: Int32) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: UInt) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: UInt8) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: UInt16) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: UInt32) throws { try node.encodeInteger(value, codingPath: codingPath) }
    mutating func encode(_ value: some Encodable) throws { try node.encode(value, codingPath: codingPath) }
}
