import Foundation
internal import ConvexKitBindings

/// An error a Convex function threw on purpose, with data for the client.
///
/// This is what the client gets when a function throws `new ConvexError(...)`.
/// Decode the data into the type you expect:
///
/// ```swift
/// do {
///     try await client.mutation(API.messages.send, args)
/// } catch let error as ConvexError {
///     let reason = try error.decodeData(SendFailure.self)
/// }
/// ```
public struct ConvexError: Error, Sendable, Hashable {
    public let message: String
    /// What the function passed to `ConvexError`.
    public let data: ConvexValue

    public init(message: String, data: ConvexValue) {
        self.message = message
        self.data = data
    }

    public func decodeData<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try data.decode(type)
    }
}

/// A Convex function failed without a `ConvexError`.
///
/// It threw some other error, its arguments didn't validate, or it hit a
/// limit. In production deployments the message doesn't say which.
public struct ConvexFunctionError: Error, Sendable, Hashable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

/// The client couldn't make a call, for example because a function's name is
/// malformed or its arguments aren't an object.
public struct ConvexClientError: Error, Sendable, Hashable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

extension ConvexError: LocalizedError {
    public var errorDescription: String? { message }
}

extension ConvexFunctionError: LocalizedError {
    public var errorDescription: String? { message }
}

extension ConvexClientError: LocalizedError {
    public var errorDescription: String? { message }
}

extension FfiError {
    /// The public error this stands for.
    var error: any Error {
        switch self {
        case .Application(let message, let data): ConvexError(message: message, data: ConvexValue(data))
        case .Server(let message): ConvexFunctionError(message: message)
        case .Client(let message): ConvexClientError(message: message)
        }
    }
}

/// Runs a call into the Rust core, turning its errors into public ones.
func translatingErrors<T>(_ call: () async throws -> T) async throws -> T {
    do {
        return try await call()
    } catch let error as FfiError {
        throw error.error
    }
}

/// Encodes a function's arguments as `ConvexValue` fields.
func encodeConvexArgs(_ args: some Encodable, for function: String) throws -> [String: ConvexValue] {
    guard case .object(let fields) = try ConvexEncoder().encode(args) else {
        throw ConvexClientError(
            message: "The arguments of \(function) must encode to an object, but \(type(of: args)) doesn't.")
    }
    return fields
}

/// Encodes a function's arguments.
func encodeArgs(_ args: some Encodable, for function: String) throws -> [String: FfiValue] {
    try encodeConvexArgs(args, for: function).mapValues(\.ffi)
}
