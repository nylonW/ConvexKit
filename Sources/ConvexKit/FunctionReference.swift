/// A Convex query, with the types of its arguments and result.
///
/// The code generator makes these for every function in your deployment, so
/// you normally write `API.messages.list` instead of building one. To call a
/// function without generated types, name it yourself:
///
/// ```swift
/// let list = QueryReference<[String: ConvexValue], ConvexValue>("messages:list")
/// ```
///
/// `Args` has to encode to an object, since that's what Convex functions
/// take.
public struct QueryReference<Args: Encodable & Sendable, Output: Decodable & Sendable>: Sendable, Hashable {
    /// The function's name, like `"messages:list"` or `"folder/file:function"`.
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// A Convex mutation, with the types of its arguments and result.
public struct MutationReference<Args: Encodable & Sendable, Output: Decodable & Sendable>: Sendable, Hashable {
    /// The function's name, like `"messages:send"`.
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// A Convex action, with the types of its arguments and result.
public struct ActionReference<Args: Encodable & Sendable, Output: Decodable & Sendable>: Sendable, Hashable {
    /// The function's name, like `"ai:summarize"`.
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// A Convex query that returns its results a page at a time.
///
/// That's a query that takes `paginationOpts` and returns what
/// `.paginate(paginationOpts)` gives. `Args` are its other arguments, and
/// `Item` is one element of a page. Load it with
/// ``ConvexClient/paginate(_:_:initialNumItems:)``.
public struct PaginatedQueryReference<Args: Encodable & Sendable, Item: Decodable & Sendable>: Sendable, Hashable {
    /// The function's name, like `"messages:page"`.
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// The arguments of a function that takes none.
public struct NoArgs: Codable, Hashable, Sendable {
    public init() {}
}

/// The ID of a document in the table `Table`.
///
/// `Table` only keeps IDs of different tables apart at compile time. The code
/// generator makes a type for each table to use here, like
/// `Id<Tables.messages>`.
public struct Id<Table>: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// The result of a function that returns `null`, or nothing.
public struct ConvexNull: Codable, Hashable, Sendable {
    public init() {}

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard container.decodeNil() else {
            throw DecodingError.typeMismatch(
                ConvexNull.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected null."))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}
