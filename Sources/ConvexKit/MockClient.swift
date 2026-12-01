import Foundation
internal import ConvexKitBindings

/// An in-memory mock backend for SwiftUI `#Preview` blocks and deterministic
/// view/unit tests without running a real Convex deployment or Rust runtime.
///
/// ```swift
/// let mock = MockConvexBackend()
/// try mock.setQuery(API.messages.list, .init(channel: "general"), value: [...])
/// let client = ConvexClient(mock: mock)
/// ```
public final class MockConvexBackend: @unchecked Sendable {
    private struct ActiveSubscription {
        let id: UInt64
        let name: String
        let args: [String: ConvexValue]
    }

    private struct PaginatedStubKey: Hashable {
        let name: String
        let args: [String: ConvexValue]
    }

    private enum StubResult {
        case loading
        case value(FfiValue)
        case failure(FfiError)
    }

    private let lock = NSLock()
    private weak var bridge: Bridge?
    private var subscriptions: [UInt64: ActiveSubscription] = [:]
    private var queryStubs: [QueryKey: StubResult] = [:]
    private var queryHandlers: [String: @Sendable ([String: ConvexValue]) throws -> FfiValue] = [:]
    private var paginatedPagesStubs: [PaginatedStubKey: [[FfiValue]]] = [:]
    private var paginatedErrors: [PaginatedStubKey: FfiError] = [:]
    private var mutationHandlers: [String: @Sendable ([String: ConvexValue]) async throws -> FfiValue] = [:]
    private var actionHandlers: [String: @Sendable ([String: ConvexValue]) async throws -> FfiValue] = [:]
    private var connectionStatus = FfiConnectionStatus(
        isWebsocketConnected: true,
        connectionRetries: 0,
        hasEverConnected: true,
        isPaused: false
    )
    private var recordedMutationCalls: [(name: String, args: [String: ConvexValue])] = []
    private var recordedActionCalls: [(name: String, args: [String: ConvexValue])] = []

    public init() {}

    func attach(bridge: Bridge) {
        let status: FfiConnectionStatus = lock.withLock {
            self.bridge = bridge
            return connectionStatus
        }
        bridge.onStateChange(status: status)
    }

    // MARK: - Recorded Calls

    /// Mutations invoked against this mock backend, in call order.
    public var recordedMutations: [(name: String, args: [String: ConvexValue])] {
        lock.withLock { recordedMutationCalls }
    }

    /// Actions invoked against this mock backend, in call order.
    public var recordedActions: [(name: String, args: [String: ConvexValue])] {
        lock.withLock { recordedActionCalls }
    }

    // MARK: - Query Stubs

    /// Registers (or updates live) a deterministic result for `(query, args)`.
    public func setQuery<Args, Output: Encodable>(
        _ query: QueryReference<Args, Output>,
        _ args: Args,
        value: Output
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        let ffiValue = try ConvexEncoder().encode(value).ffi
        setStub(.value(ffiValue), for: QueryKey(name: query.name, args: convexArgs))
    }

    /// Registers (or updates live) a deterministic result for a no-arg query.
    public func setQuery<Output: Encodable>(
        _ query: QueryReference<NoArgs, Output>,
        value: Output
    ) throws {
        try setQuery(query, NoArgs(), value: value)
    }

    /// Forces `(query, args)` into the `.loading` state.
    public func setQueryLoading<Args, Output>(
        _ query: QueryReference<Args, Output>,
        _ args: Args
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        setStub(.loading, for: QueryKey(name: query.name, args: convexArgs))
    }

    /// Forces `(query, args)` into the `.failure(error)` state.
    public func setQueryError<Args, Output>(
        _ query: QueryReference<Args, Output>,
        _ args: Args,
        error: any Error
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        setStub(.failure(Self.toFfiError(error)), for: QueryKey(name: query.name, args: convexArgs))
    }

    /// Registers a dynamic handler for all calls to `query` when no exact
    /// `(query, args)` stub matches.
    public func setQueryHandler<Args: Decodable, Output: Encodable>(
        _ query: QueryReference<Args, Output>,
        _ handler: @escaping @Sendable (Args) throws -> Output
    ) {
        lock.withLock {
            queryHandlers[query.name] = { rawArgs in
                let decodedArgs = try ConvexDecoder().decode(Args.self, from: .object(rawArgs))
                let output = try handler(decodedArgs)
                return try ConvexEncoder().encode(output).ffi
            }
        }
        pushUpdates(matchingName: query.name)
    }

    // MARK: - Paginated Query Stubs

    /// Registers deterministic pages for a ``PaginatedQueryReference``.
    ///
    /// Page 0 is served for `cursor == nil`; calling `loadMore(...)` steps
    /// through subsequent pages until the last page (`isDone: true`).
    public func setPaginatedQuery<Args, Item: Encodable>(
        _ query: PaginatedQueryReference<Args, Item>,
        _ args: Args,
        pages: [[Item]]
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        let encodedPages = try pages.map { page in
            try page.map { try ConvexEncoder().encode($0).ffi }
        }
        let key = PaginatedStubKey(name: query.name, args: convexArgs)
        lock.withLock {
            paginatedErrors.removeValue(forKey: key)
            paginatedPagesStubs[key] = encodedPages
        }
        pushUpdates(matchingName: query.name)
    }

    /// Forces a paginated query into a failure state.
    public func setPaginatedQueryError<Args, Item>(
        _ query: PaginatedQueryReference<Args, Item>,
        _ args: Args,
        error: any Error
    ) throws {
        let convexArgs = try encodeConvexArgs(args, for: query.name)
        let key = PaginatedStubKey(name: query.name, args: convexArgs)
        lock.withLock {
            paginatedPagesStubs.removeValue(forKey: key)
            paginatedErrors[key] = Self.toFfiError(error)
        }
        pushUpdates(matchingName: query.name)
    }

    // MARK: - Mutations & Actions

    /// Registers an async handler invoked when `mutation` is called.
    public func setMutation<Args: Decodable, Output: Encodable>(
        _ mutation: MutationReference<Args, Output>,
        _ handler: @escaping @Sendable (Args) async throws -> Output
    ) {
        lock.withLock {
            mutationHandlers[mutation.name] = { rawArgs in
                let decodedArgs = try ConvexDecoder().decode(Args.self, from: .object(rawArgs))
                let output = try await handler(decodedArgs)
                return try ConvexEncoder().encode(output).ffi
            }
        }
    }

    /// Registers an async handler invoked when `action` is called.
    public func setAction<Args: Decodable, Output: Encodable>(
        _ action: ActionReference<Args, Output>,
        _ handler: @escaping @Sendable (Args) async throws -> Output
    ) {
        lock.withLock {
            actionHandlers[action.name] = { rawArgs in
                let decodedArgs = try ConvexDecoder().decode(Args.self, from: .object(rawArgs))
                let output = try await handler(decodedArgs)
                return try ConvexEncoder().encode(output).ffi
            }
        }
    }

    // MARK: - Connection State

    /// Simulates a connection status change for previews and tests.
    public func setConnectionDetails(_ details: ConnectionDetails) {
        let status = FfiConnectionStatus(
            isWebsocketConnected: details.isWebSocketConnected,
            connectionRetries: UInt32(max(0, details.connectionRetries)),
            hasEverConnected: details.hasEverConnected,
            isPaused: details.isPaused
        )
        let targetBridge: Bridge? = lock.withLock {
            connectionStatus = status
            return bridge
        }
        targetBridge?.onStateChange(status: status)
    }

    // MARK: - Internal Resolution

    private func setStub(_ result: StubResult, for key: QueryKey) {
        let (targetBridge, updates): (Bridge?, [FfiQueryUpdate]) = lock.withLock {
            queryStubs[key] = result
            let state = Self.toQueryState(result)
            let matched = subscriptions.values
                .filter { $0.name == key.name && $0.args == key.args }
                .map { FfiQueryUpdate(subscriptionId: $0.id, state: state) }
            return (bridge, matched)
        }
        if !updates.isEmpty {
            targetBridge?.onUpdate(updates: updates)
        }
    }

    private func pushUpdates(matchingName name: String) {
        let (targetBridge, updates): (Bridge?, [FfiQueryUpdate]) = lock.withLock {
            let matched: [FfiQueryUpdate] = subscriptions.values
                .filter { $0.name == name }
                .map { sub in
                    FfiQueryUpdate(
                        subscriptionId: sub.id,
                        state: resolveStateLocked(name: sub.name, args: sub.args)
                    )
                }
            return (bridge, matched)
        }
        if !updates.isEmpty {
            targetBridge?.onUpdate(updates: updates)
        }
    }

    private func resolveStateLocked(name: String, args: [String: ConvexValue]) -> FfiQueryState {
        // 1. Exact query stub
        if let stub = queryStubs[QueryKey(name: name, args: args)] {
            return Self.toQueryState(stub)
        }

        // 2. Paginated stub (if paginationOpts present)
        var nonPaginationArgs = args
        if case .object(let opts)? = nonPaginationArgs.removeValue(forKey: "paginationOpts") {
            let pageKey = PaginatedStubKey(name: name, args: nonPaginationArgs)
            if let error = paginatedErrors[pageKey] {
                return .failed(error: error)
            }
            if let pages = paginatedPagesStubs[pageKey] {
                let pageIndex: Int
                if case .string(let cursor)? = opts["cursor"],
                    cursor.hasPrefix("mock-cursor-"),
                    let parsed = Int(cursor.dropFirst("mock-cursor-".count))
                {
                    pageIndex = parsed
                } else {
                    pageIndex = 0
                }
                let items = pageIndex < pages.count ? pages[pageIndex] : []
                let isDone = pageIndex >= max(0, pages.count - 1)
                let continueCursor = isDone ? "" : "mock-cursor-\(pageIndex + 1)"
                let result: FfiValue = .object(fields: [
                    "page": .array(values: items),
                    "isDone": .boolean(value: isDone),
                    "continueCursor": .string(value: continueCursor),
                ])
                return .value(value: result)
            }
        }

        // 3. Dynamic query handler
        if let handler = queryHandlers[name] {
            do {
                return .value(value: try handler(args))
            } catch {
                return .failed(error: Self.toFfiError(error))
            }
        }

        return .loading
    }

    private static func toQueryState(_ stub: StubResult) -> FfiQueryState {
        switch stub {
        case .loading: .loading
        case .value(let value): .value(value: value)
        case .failure(let error): .failed(error: error)
        }
    }

    private static func toFfiError(_ error: any Error) -> FfiError {
        if let ffi = error as? FfiError { return ffi }
        if let convexError = error as? ConvexError {
            return .Application(message: convexError.message, data: convexError.data.ffi)
        }
        if let fnError = error as? ConvexFunctionError {
            return .Server(message: fnError.message)
        }
        if let clientError = error as? ConvexClientError {
            return .Client(message: clientError.message)
        }
        return .Server(message: String(describing: error))
    }
}

extension MockConvexBackend: ClientTransport {
    func subscribe(subscriptionId: UInt64, name: String, args: [String: FfiValue]) {
        let convexArgs = args.mapValues(ConvexValue.init)
        let (targetBridge, state): (Bridge?, FfiQueryState) = lock.withLock {
            subscriptions[subscriptionId] = ActiveSubscription(id: subscriptionId, name: name, args: convexArgs)
            return (bridge, resolveStateLocked(name: name, args: convexArgs))
        }
        if state != .loading {
            targetBridge?.onUpdate(updates: [FfiQueryUpdate(subscriptionId: subscriptionId, state: state)])
        }
    }

    func unsubscribe(subscriptionId: UInt64) {
        lock.withLock {
            _ = subscriptions.removeValue(forKey: subscriptionId)
        }
    }

    func query(name: String, args: [String: FfiValue]) async throws -> FfiValue {
        let convexArgs = args.mapValues(ConvexValue.init)
        let state = lock.withLock { resolveStateLocked(name: name, args: convexArgs) }
        switch state {
        case .value(let value):
            return value
        case .failed(let error):
            throw error
        case .loading:
            throw FfiError.Client(message: "MockConvexBackend has no stub registered for query \"\(name)\".")
        }
    }

    func mutation(
        name: String,
        args: [String: FfiValue],
        optimisticUpdate: FfiOptimisticUpdate?
    ) async throws -> FfiValue {
        _ = optimisticUpdate
        let convexArgs = args.mapValues(ConvexValue.init)
        let handler: (@Sendable ([String: ConvexValue]) async throws -> FfiValue)? = lock.withLock {
            recordedMutationCalls.append((name: name, args: convexArgs))
            return mutationHandlers[name]
        }
        guard let handler else {
            return .null
        }
        do {
            return try await handler(convexArgs)
        } catch {
            throw Self.toFfiError(error)
        }
    }

    func action(name: String, args: [String: FfiValue]) async throws -> FfiValue {
        let convexArgs = args.mapValues(ConvexValue.init)
        let handler: (@Sendable ([String: ConvexValue]) async throws -> FfiValue)? = lock.withLock {
            recordedActionCalls.append((name: name, args: convexArgs))
            return actionHandlers[name]
        }
        guard let handler else {
            return .null
        }
        do {
            return try await handler(convexArgs)
        } catch {
            throw Self.toFfiError(error)
        }
    }

    func setAuth(token: String?) async {
        _ = token
    }

    func setAuthProvider(provider: FfiAuthTokenProvider?) async {
        _ = try? await provider?.fetchToken(forceRefresh: false)
    }

    func reconnect(reason: String) {
        _ = reason
        let (targetBridge, status): (Bridge?, FfiConnectionStatus) = lock.withLock {
            connectionStatus = FfiConnectionStatus(
                isWebsocketConnected: true,
                connectionRetries: 0,
                hasEverConnected: true,
                isPaused: false
            )
            return (bridge, connectionStatus)
        }
        targetBridge?.onStateChange(status: status)
    }

    func pause() {
        let (targetBridge, status): (Bridge?, FfiConnectionStatus) = lock.withLock {
            connectionStatus = FfiConnectionStatus(
                isWebsocketConnected: false,
                connectionRetries: connectionStatus.connectionRetries,
                hasEverConnected: connectionStatus.hasEverConnected,
                isPaused: true
            )
            return (bridge, connectionStatus)
        }
        targetBridge?.onStateChange(status: status)
    }

    func resume() {
        reconnect(reason: "Resume")
    }
}

extension ConvexClient {
    /// Creates an in-memory mock ``ConvexClient`` backed by `mock` — ideal for
    /// unit tests and SwiftUI `#Preview` blocks without starting a real
    /// deployment or Rust WebSocket runtime.
    public convenience init(
        mock: MockConvexBackend,
        deploymentURL: URL = URL(string: "https://preview.convex.cloud")!,
        httpActionsURL: URL? = nil,
        queryCache: QueryCacheConfiguration = .disabled,
        snapshotStore: (any ConvexSnapshotStore)? = nil,
        snapshotNamespace: String = "preview"
    ) {
        self.init(
            transport: mock,
            deploymentURL: deploymentURL,
            httpActionsURL: httpActionsURL,
            queryCache: queryCache,
            snapshotStore: snapshotStore,
            snapshotNamespace: snapshotNamespace,
            onBridgeReady: { bridge in
                mock.attach(bridge: bridge)
            }
        )
    }

    /// Convenience factory for SwiftUI `#Preview` blocks.
    ///
    /// ```swift
    /// #Preview {
    ///     MessageList(channel: "general")
    ///         .convexClient(.preview { mock in
    ///             try mock.setQuery(API.messages.list, .init(channel: "general"), value: [...])
    ///         })
    /// }
    /// ```
    public static func preview(
        queryCache: QueryCacheConfiguration = .disabled,
        snapshotStore: (any ConvexSnapshotStore)? = nil,
        snapshotNamespace: String = "preview",
        configure: (MockConvexBackend) throws -> Void = { _ in }
    ) -> ConvexClient {
        let mock = MockConvexBackend()
        do {
            try configure(mock)
        } catch {
            warn("ConvexClient.preview configuration threw: \(error)")
        }
        return ConvexClient(
            mock: mock,
            queryCache: queryCache,
            snapshotStore: snapshotStore,
            snapshotNamespace: snapshotNamespace
        )
    }
}
