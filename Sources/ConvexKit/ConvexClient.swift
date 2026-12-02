import Foundation
internal import ConvexKitBindings

/// Whether the client has a connection to the deployment.
public enum ConnectionState: Sendable, Hashable {
    /// Connecting, or reconnecting after the connection was lost.
    case connecting
    case connected
}

/// Detailed connection status matching React's `useConvexConnectionState()`.
public struct ConnectionDetails: Sendable, Hashable {
    /// Whether the WebSocket is currently open and connected.
    public var isWebSocketConnected: Bool
    /// Whether any query, mutation, or action call is currently in flight.
    public var hasInflightRequests: Bool
    /// Number of consecutive failed reconnect attempts since the last connection.
    public var connectionRetries: Int
    /// Whether this client has successfully connected at least once.
    public var hasEverConnected: Bool
    /// Whether the connection is currently paused via ``ConvexClient/pause()``.
    public var isPaused: Bool

    public init(
        isWebSocketConnected: Bool = false,
        hasInflightRequests: Bool = false,
        connectionRetries: Int = 0,
        hasEverConnected: Bool = false,
        isPaused: Bool = false
    ) {
        self.isWebSocketConnected = isWebSocketConnected
        self.hasInflightRequests = hasInflightRequests
        self.connectionRetries = connectionRetries
        self.hasEverConnected = hasEverConnected
        self.isPaused = isPaused
    }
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
    /// The Convex deployment URL this client connects to.
    public let deploymentURL: URL
    /// The base URL used for Convex HTTP Actions (defaults to `.convex.cloud` → `.convex.site`).
    public let httpActionsURL: URL

    let core: any ClientTransport
    let bridge: Bridge
    let queryCache: QueryCache
    let snapshotStore: (any ConvexSnapshotStore)?
    private let namespaceBox: NamespaceBox
    private let networkMonitorBox = NetworkMonitorBox()

    private final class NetworkMonitorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var monitor: NetworkMonitor?

        func set(_ monitor: NetworkMonitor) {
            lock.withLock { self.monitor = monitor }
        }
    }

    private final class NamespaceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String

        init(_ value: String) {
            self.value = value
        }

        var current: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    init(
        transport: any ClientTransport,
        deploymentURL: URL,
        httpActionsURL: URL? = nil,
        queryCache: QueryCacheConfiguration = .default,
        snapshotStore: (any ConvexSnapshotStore)? = nil,
        snapshotNamespace: String = "default",
        onBridgeReady: ((Bridge) -> Void)? = nil
    ) {
        self.deploymentURL = deploymentURL
        self.httpActionsURL = httpActionsURL ?? Self.deriveHTTPActionsURL(from: deploymentURL)
        let bridge = Bridge()
        self.bridge = bridge
        self.core = transport
        self.snapshotStore = snapshotStore
        self.namespaceBox = NamespaceBox(snapshotNamespace)
        self.queryCache = QueryCache(core: transport, bridge: bridge, configuration: queryCache)
        onBridgeReady?(bridge)
    }

    /// Starts connecting to the deployment at `deploymentURL`.
    ///
    /// This only throws if the URL is invalid.
    ///
    /// - Parameters:
    ///   - deploymentURL: The Convex deployment URL (e.g. `https://happy-animal-123.convex.cloud`).
    ///   - httpActionsURL: Optional explicit base URL for HTTP Actions. Defaults to deriving `.convex.site` from `.convex.cloud`.
    ///   - queryCache: Controls keep-alive caching of idle query subscriptions. Defaults to ``QueryCacheConfiguration/default``.
    ///   - snapshotStore: Optional persistent store used for queries opted into cold-start persistence (`persist: true`).
    ///   - snapshotNamespace: Namespace isolating snapshots per user or session. Defaults to `"default"`.
    ///   - autoReconnectOnNetworkChange: On Apple platforms, uses `NWPathMonitor` to trigger an immediate reconnect when network connectivity recovers or changes interfaces. Defaults to `true`.
    public init(
        deploymentURL: String,
        httpActionsURL: URL? = nil,
        queryCache: QueryCacheConfiguration = .default,
        snapshotStore: (any ConvexSnapshotStore)? = nil,
        snapshotNamespace: String = "default",
        autoReconnectOnNetworkChange: Bool = true
    ) throws {
        guard let parsedURL = URL(string: deploymentURL), parsedURL.scheme != nil, parsedURL.host != nil else {
            throw ConvexClientError(message: "Invalid deployment URL: \(deploymentURL)")
        }
        self.deploymentURL = parsedURL
        self.httpActionsURL = httpActionsURL ?? Self.deriveHTTPActionsURL(from: parsedURL)

        let bridge = Bridge()
        self.bridge = bridge
        self.snapshotStore = snapshotStore
        self.namespaceBox = NamespaceBox(snapshotNamespace)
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
        self.queryCache = QueryCache(core: core, bridge: bridge, configuration: queryCache)
        if autoReconnectOnNetworkChange {
            self.networkMonitorBox.set(NetworkMonitor { [weak self] reason in
                self?.reconnectIfNeeded(reason: reason)
            })
        }
    }

    public convenience init(
        deploymentURL: URL,
        httpActionsURL: URL? = nil,
        queryCache: QueryCacheConfiguration = .default,
        snapshotStore: (any ConvexSnapshotStore)? = nil,
        snapshotNamespace: String = "default",
        autoReconnectOnNetworkChange: Bool = true
    ) throws {
        try self.init(
            deploymentURL: deploymentURL.absoluteString,
            httpActionsURL: httpActionsURL,
            queryCache: queryCache,
            snapshotStore: snapshotStore,
            snapshotNamespace: snapshotNamespace,
            autoReconnectOnNetworkChange: autoReconnectOnNetworkChange
        )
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
        bridge.beginInflightRequest()
        defer { bridge.endInflightRequest() }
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
            let delivery = OrderedStateDelivery { state in
                switch decodeState(state, as: Output.self) {
                case .loading: break
                case .success(let value): continuation.yield(value)
                case .failure(let error): continuation.finish(throwing: error)
                }
            }
            let lease: SubscriptionLease
            let initialState: FfiQueryState
            do {
                (lease, initialState) = try cachedSubscription(query, args, handler: .direct { state in
                    delivery.receive(state)
                })
            } catch {
                continuation.finish(throwing: error)
                return
            }
            delivery.start(initialState: initialState)
            continuation.onTermination = { _ in _ = lease }
        }
    }

    /// Subscribes to a query, and returns every state it goes through.
    ///
    /// The sequence starts with ``QueryState/loading`` (or the live cached
    /// state immediately if the query is warm in the query cache). Unlike
    /// ``subscribe(_:_:)``, it reports when the query goes back to loading,
    /// and it keeps going after the query fails, since a later result can
    /// succeed. It ends when you stop iterating or cancel the task.
    public func watch<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args
    ) -> AsyncStream<QueryState<Output>> {
        AsyncStream { continuation in
            let delivery = OrderedStateDelivery { state in
                continuation.yield(decodeState(state, as: Output.self))
            }
            let lease: SubscriptionLease
            let initialState: FfiQueryState
            do {
                (lease, initialState) = try cachedSubscription(query, args, handler: .direct { state in
                    delivery.receive(state)
                })
            } catch {
                continuation.yield(.failure(error))
                continuation.finish()
                return
            }
            delivery.start(initialState: initialState)
            continuation.onTermination = { _ in _ = lease }
        }
    }

    func cachedSubscription<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args, handler: Bridge.Handler
    ) throws -> (lease: SubscriptionLease, initialState: FfiQueryState) {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        return queryCache.acquire(
            name: query.name,
            args: convexArgs,
            ffiArgs: convexArgs.mapValues(\.ffi),
            handler: handler
        )
    }

    // MARK: Query Cache & Snapshots

    /// Evicts any cached state or error for `(query, args)` and re-subscribes
    /// active observers without affecting other cached queries.
    ///
    /// Use this to recover a single failed query subscription instead of
    /// calling ``clearQueryCache()``, which evicts unrelated idle screens.
    public func retry<Args, Output>(
        _ query: QueryReference<Args, Output>,
        _ args: Args
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        queryCache.retry(name: query.name, args: convexArgs)
    }

    /// Evicts any cached state or error for a no-arg `query` and re-subscribes
    /// active observers without affecting other cached queries.
    public func retry<Output>(_ query: QueryReference<NoArgs, Output>) throws {
        try retry(query, NoArgs())
    }

    /// Evicts all currently idle keep-alive subscriptions from the in-memory
    /// query cache. Active subscriptions are unaffected.
    public func clearQueryCache() {
        queryCache.clearIdleEntries()
    }

    /// The current namespace used to isolate persisted snapshots in ``snapshotStore``.
    public var snapshotNamespace: String {
        namespaceBox.current
    }

    /// Updates the snapshot namespace (for example, when switching signed-in
    /// users) so persisted query snapshots never bleed across accounts.
    public func setSnapshotNamespace(_ namespace: String) {
        namespaceBox.current = namespace
    }

    /// Removes persisted snapshots from ``snapshotStore`` for `namespace`
    /// (or all namespaces when `namespace` is `nil`).
    public func clearSnapshots(namespace: String? = nil) {
        snapshotStore?.removeAll(inNamespace: namespace)
    }

    func loadSnapshot<Output: Decodable>(
        name: String, args: [String: ConvexValue], as type: Output.Type
    ) -> Output? {
        guard let snapshotStore else { return nil }
        let key = SnapshotCodec.snapshotKey(namespace: snapshotNamespace, name: name, args: args)
        guard let data = snapshotStore.load(forKey: key),
            let convexValue = SnapshotCodec.decode(data)
        else { return nil }
        return try? ConvexDecoder().decode(type, from: convexValue)
    }

    func saveSnapshot(name: String, args: [String: ConvexValue], value: FfiValue, namespace: String) {
        guard let snapshotStore else { return }
        let key = SnapshotCodec.snapshotKey(namespace: namespace, name: name, args: args)
        if let data = SnapshotCodec.encode(ConvexValue(value)) {
            snapshotStore.save(data, forKey: key)
        }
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
        bridge.beginInflightRequest()
        defer { bridge.endInflightRequest() }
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
        bridge.beginInflightRequest()
        defer { bridge.endInflightRequest() }
        let result = try await translatingErrors {
            try await core.action(name: action.name, args: args)
        }
        return try ConvexDecoder().decode(Output.self, from: ConvexValue(result))
    }

    // MARK: Connection & Lifecycle

    /// Whether the client is connected right now.
    public var connectionState: ConnectionState { bridge.connectionState }

    /// The connection state, starting with the current one, as it changes.
    public func connectionStates() -> AsyncStream<ConnectionState> {
        bridge.connectionStates()
    }

    /// Detailed connection status matching React's `useConvexConnectionState()`.
    public var connectionDetails: ConnectionDetails { bridge.connectionDetails }

    /// Stream of detailed connection status updates, starting with the current
    /// snapshot.
    public func connectionDetailsStream() -> AsyncStream<ConnectionDetails> {
        bridge.connectionDetailsStream()
    }

    /// Forces an immediate WebSocket reconnect (cancelling any exponential
    /// backoff delay), refreshing auth tokens and resending active
    /// subscriptions and pending mutations.
    ///
    /// Does nothing while the client is paused via ``pause()``.
    public func reconnectIfNeeded(reason: String = "ClientRequested") {
        guard !bridge.isPausedState else { return }
        core.reconnect(reason: reason)
    }

    /// Closes the WebSocket connection and suspends reconnect attempts until
    /// ``resume()`` is called (for example, when an iOS app moves to the
    /// background). Active subscriptions and optimistic updates stay responsive
    /// locally while paused.
    public func pause() {
        core.pause()
    }

    /// Resumes the WebSocket connection immediately after ``pause()``.
    public func resume() {
        core.resume()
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
        queryCache.clearIdleEntries()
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

/// Ensures an observer sees its cached `initialState` strictly before any
/// concurrent live update that arrives while attaching to ``QueryCache``.
private final class OrderedStateDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var buffered: [FfiQueryState] = []
    private let emit: @Sendable (FfiQueryState) -> Void

    init(_ emit: @escaping @Sendable (FfiQueryState) -> Void) {
        self.emit = emit
    }

    func receive(_ state: FfiQueryState) {
        let shouldEmitNow: Bool = lock.withLock {
            if started { return true }
            buffered.append(state)
            return false
        }
        if shouldEmitNow {
            emit(state)
        }
    }

    func start(initialState: FfiQueryState) {
        let pending: [FfiQueryState] = lock.withLock {
            started = true
            let items = buffered
            buffered.removeAll()
            return items
        }
        emit(initialState)
        for state in pending {
            emit(state)
        }
    }
}

enum ConvexKitVersion {
    static let current = "0.2.3"
}
