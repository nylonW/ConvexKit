import Foundation
internal import ConvexKitBindings

/// Whether the client has a connection to the deployment.
public enum ConnectionState: Sendable, Hashable {
    /// Connecting, or reconnecting after the connection was lost.
    case connecting
    case connected
}

/// What the client knows about the result of a query it's subscribed to.
public enum QueryState<Output: Sendable>: Sendable {
    /// No result yet.
    case loading
    case success(Output)
    /// The query threw, or its result didn't decode. A later result can
    /// succeed again.
    case failure(any Error)

    /// The result, if the query has one.
    public var value: Output? {
        if case .success(let value) = self { value } else { nil }
    }

    /// The error, if the query failed.
    public var error: (any Error)? {
        if case .failure(let error) = self { error } else { nil }
    }

    public var isLoading: Bool {
        if case .loading = self { true } else { false }
    }
}

/// A connection to a Convex deployment.
///
/// Create one for the whole app and share it. It connects in the background
/// and reconnects when the connection is lost. Everything you ask of it while
/// offline is kept and sent once it's connected again.
///
/// ```swift
/// let client = try ConvexClient(deploymentURL: "https://happy-animal-123.convex.cloud")
///
/// for try await messages in client.subscribe(API.messages.list, .init(channel: "general")) {
///     print(messages)
/// }
/// ```
public final class ConvexClient: Sendable {
    let core: FfiClient
    let bridge: Bridge

    /// Starts connecting to the deployment at `deploymentURL`.
    ///
    /// This only throws if the URL is invalid.
    public init(deploymentURL: String) throws {
        let bridge = Bridge()
        self.bridge = bridge
        do {
            core = try FfiClient(
                deploymentUrl: deploymentURL,
                clientId: "swift-convexkit-\(ConvexKitVersion.current)",
                queryListener: bridge,
                connectionListener: bridge
            )
        } catch let error as FfiError {
            throw error.error
        }
    }

    public convenience init(deploymentURL: URL) throws {
        try self.init(deploymentURL: deploymentURL.absoluteString)
    }

    // MARK: Queries

    /// Fetches the result of a query once.
    ///
    /// To keep the result up to date, use ``subscribe(_:_:)`` or
    /// ``observe(_:_:)``.
    public func query<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args
    ) async throws -> Output {
        let args = try encodeArgs(args, for: query.name)
        let result = try await translatingErrors {
            try await core.query(name: query.name, args: args)
        }
        return try ConvexDecoder().decode(Output.self, from: ConvexValue(result))
    }

    /// Subscribes to a query, and returns its results as they change.
    ///
    /// The sequence starts with the query's first result and goes on until
    /// you stop iterating or cancel the task. It ends by throwing if the
    /// query fails. Use ``watch(_:_:)`` to keep going after a failure.
    public func subscribe<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args
    ) -> AsyncThrowingStream<Output, any Error> {
        AsyncThrowingStream { continuation in
            let token: SubscriptionToken
            do {
                token = try subscription(query, args, handler: .direct { state in
                    switch decodeState(state, as: Output.self) {
                    case .loading: break
                    case .success(let value): continuation.yield(value)
                    case .failure(let error): continuation.finish(throwing: error)
                    }
                })
            } catch {
                continuation.finish(throwing: error)
                return
            }
            continuation.onTermination = { _ in _ = token }
        }
    }

    /// Subscribes to a query, and returns every state it goes through.
    ///
    /// The sequence starts with ``QueryState/loading``. Unlike
    /// ``subscribe(_:_:)``, it reports when the query goes back to loading,
    /// and it keeps going after the query fails, since a later result can
    /// succeed. It ends when you stop iterating or cancel the task.
    public func watch<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args
    ) -> AsyncStream<QueryState<Output>> {
        AsyncStream { continuation in
            continuation.yield(.loading)
            let token: SubscriptionToken
            do {
                token = try subscription(query, args, handler: .direct { state in
                    continuation.yield(decodeState(state, as: Output.self))
                })
            } catch {
                continuation.yield(.failure(error))
                continuation.finish()
                return
            }
            continuation.onTermination = { _ in _ = token }
        }
    }

    func subscription<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args, handler: Bridge.Handler
    ) throws -> SubscriptionToken {
        SubscriptionToken(
            core: core,
            bridge: bridge,
            name: query.name,
            args: try encodeArgs(args, for: query.name),
            handler: handler
        )
    }

    // MARK: Mutations and actions

    /// Runs a mutation.
    ///
    /// This returns once the mutation has run and the queries you're
    /// subscribed to reflect what it wrote: an ``ObservedQuery`` or a
    /// ``PaginatedQuery`` has changed by then, and a stream from
    /// ``subscribe(_:_:)`` has the new result in it. If the client is
    /// offline, the mutation is sent when it reconnects.
    ///
    /// Don't block the main thread while waiting for a mutation. Observed
    /// queries change on the main actor, and the mutation waits for that.
    ///
    /// With an `optimisticUpdate`, query results change right away, without
    /// waiting for the server:
    ///
    /// ```swift
    /// try await client.mutation(API.messages.send, args) { store in
    ///     let query = API.messages.list
    ///     let listArgs = API.messages.ListArgs(channel: args.channel)
    ///     guard var messages = try store.getQuery(query, listArgs) else { return }
    ///     messages.append(Message(body: args.body))
    ///     try store.setQuery(query, listArgs, messages)
    /// }
    /// ```
    ///
    /// The update is temporary. It's replaced, in one step, by the results
    /// from the server that reflect the mutation, and it's undone if the
    /// mutation fails.
    ///
    /// The update runs again each time new results arrive while the mutation
    /// is in flight, so it has to give the same outcome when it runs on the
    /// same results. It runs off the main actor and must return quickly. If
    /// it throws, it's skipped for that run, along with any changes it made
    /// before it threw.
    @discardableResult
    public func mutation<Args, Output>(
        _ mutation: MutationReference<Args, Output>,
        _ args: Args,
        optimisticUpdate: (@Sendable (OptimisticLocalStore) throws -> Void)? = nil
    ) async throws -> Output {
        let encodedArgs = try encodeArgs(args, for: mutation.name)
        let update = optimisticUpdate.map { OptimisticUpdate(mutation: mutation.name, update: $0) }
        let result: Result<FfiValue, any Error>
        do {
            result = .success(
                try await translatingErrors {
                    try await core.mutation(name: mutation.name, args: encodedArgs, optimisticUpdate: update)
                })
        } catch {
            result = .failure(error)
        }
        // The core has reported the query results that reflect the mutation,
        // or the ones without its failed update. The subscriptions that live
        // on the main actor get them from there, so wait for that too.
        await bridge.mainActorCaughtUp()
        return try ConvexDecoder().decode(Output.self, from: ConvexValue(try result.get()))
    }

    /// Runs an action.
    ///
    /// Unlike a mutation, an action that was already sent when the
    /// connection drops fails instead of being sent again, since running it
    /// twice may not be safe.
    @discardableResult
    public func action<Args, Output>(
        _ action: ActionReference<Args, Output>, _ args: Args
    ) async throws -> Output {
        let args = try encodeArgs(args, for: action.name)
        let result = try await translatingErrors {
            try await core.action(name: action.name, args: args)
        }
        return try ConvexDecoder().decode(Output.self, from: ConvexValue(result))
    }

    // MARK: Connection

    /// Whether the client is connected right now.
    public var connectionState: ConnectionState { bridge.connectionState }

    /// The connection state, starting with the current one, as it changes.
    public func connectionStates() -> AsyncStream<ConnectionState> {
        bridge.connectionStates()
    }

    // MARK: Authentication

    /// Authenticates with an ID token from your auth provider.
    ///
    /// The same token is sent again after a reconnect, even if it has expired
    /// by then. If your tokens expire, use ``setAuth(tokenProvider:)``.
    public func setAuth(token: String) async {
        await core.setAuth(token: token)
    }

    /// Authenticates with ID tokens that `tokenProvider` returns.
    ///
    /// The provider is called now, and again each time the client reconnects,
    /// with `forceRefresh` set, since the token may have expired while the
    /// client was offline. Return `nil` to sign out.
    public func setAuth(
        tokenProvider: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String?
    ) async {
        await core.setAuthProvider(provider: TokenProvider(fetch: tokenProvider))
    }

    /// Signs out. Functions run without an identity from now on.
    public func clearAuth() async {
        await core.setAuthProvider(provider: nil)
    }
}

extension ConvexClient {
    /// Fetches the result of a query that takes no arguments once.
    public func query<Output>(_ query: QueryReference<NoArgs, Output>) async throws -> Output {
        try await self.query(query, NoArgs())
    }

    /// Subscribes to a query that takes no arguments.
    public func subscribe<Output>(
        _ query: QueryReference<NoArgs, Output>
    ) -> AsyncThrowingStream<Output, any Error> {
        subscribe(query, NoArgs())
    }

    /// Subscribes to every state of a query that takes no arguments.
    public func watch<Output>(_ query: QueryReference<NoArgs, Output>) -> AsyncStream<QueryState<Output>> {
        watch(query, NoArgs())
    }

    /// Runs a mutation that takes no arguments.
    @discardableResult
    public func mutation<Output>(
        _ mutation: MutationReference<NoArgs, Output>,
        optimisticUpdate: (@Sendable (OptimisticLocalStore) throws -> Void)? = nil
    ) async throws -> Output {
        try await self.mutation(mutation, NoArgs(), optimisticUpdate: optimisticUpdate)
    }

    /// Runs an action that takes no arguments.
    @discardableResult
    public func action<Output>(_ action: ActionReference<NoArgs, Output>) async throws -> Output {
        try await self.action(action, NoArgs())
    }
}

private final class TokenProvider: FfiAuthTokenProvider {
    let fetch: @Sendable (Bool) async throws -> String?

    init(fetch: @escaping @Sendable (Bool) async throws -> String?) {
        self.fetch = fetch
    }

    func fetchToken(forceRefresh: Bool) async throws -> String? {
        do {
            return try await fetch(forceRefresh)
        } catch {
            throw FfiError.Client(message: "The auth token provider failed: \(error)")
        }
    }
}

enum ConvexKitVersion {
    static let current = "0.1.0"
}
