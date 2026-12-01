internal import ConvexKitBindings

/// Abstraction over the underlying Convex backend transport (`FfiClient` in
/// production, or ``MockConvexBackend`` for SwiftUI `#Preview` and unit tests).
protocol ClientTransport: Sendable {
    func subscribe(subscriptionId: UInt64, name: String, args: [String: FfiValue])
    func unsubscribe(subscriptionId: UInt64)
    func query(name: String, args: [String: FfiValue]) async throws -> FfiValue
    func mutation(
        name: String,
        args: [String: FfiValue],
        optimisticUpdate: FfiOptimisticUpdate?
    ) async throws -> FfiValue
    func action(name: String, args: [String: FfiValue]) async throws -> FfiValue
    func setAuth(token: String?) async
    func setAuthProvider(provider: FfiAuthTokenProvider?) async
    func reconnect(reason: String)
    func pause()
    func resume()
}

extension FfiClient: ClientTransport {}
