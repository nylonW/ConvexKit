import Observation
internal import ConvexKitBindings

/// The live result of a query, for the UI to read.
///
/// This is ConvexKit's counterpart of React's `useQuery`. It's observable, so
/// a SwiftUI view that reads ``value`` updates when the result changes. It
/// stays subscribed for as long as it exists.
///
/// ```swift
/// @State private var messages = client.observe(API.messages.list, .init(channel: "general"))
///
/// var body: some View {
///     List(messages.value ?? []) { message in Text(message.body) }
/// }
/// ```
///
/// All the queries a single change on the server affects update together, and
/// so do all the queries an optimistic update changes. The UI never shows
/// some of them updated and others not.
@MainActor
@Observable
public final class ObservedQuery<Output: Decodable & Sendable> {
    /// Whether the query is loading, has a result or failed.
    public private(set) var state: QueryState<Output> = .loading

    /// A retained value shown while ``state`` is ``QueryState/loading``, either
    /// carried over via `keepPrevious` or loaded from a cold-start snapshot.
    public private(set) var previousValue: Output?

    /// The latest result, or ``previousValue`` while loading if `keepPrevious`
    /// or snapshot persistence supplied one.
    public var value: Output? {
        switch state {
        case .success(let value): value
        case .loading: previousValue
        case .failure: nil
        }
    }

    /// Whether ``value`` is currently showing a previous or persisted snapshot
    /// value while live data loads from the server.
    public var isStale: Bool {
        state.isLoading && previousValue != nil
    }

    /// Why the query failed, if it did.
    public var error: (any Error)? { state.error }

    /// Whether the query has neither a live result nor an error yet.
    ///
    /// A skipped query stays in this state. When ``isStale`` is `true`,
    /// ``isLoading`` is still `true` while the fresh subscription loads.
    public var isLoading: Bool { state.isLoading }

    @ObservationIgnored private var lease: SubscriptionLease?
    @ObservationIgnored private weak var client: ConvexClient?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var boundQuery: (name: String, args: [String: ConvexValue])?

    /// A query that isn't subscribed to anything, and stays loading.
    init(client: ConvexClient? = nil, previousValue: Output? = nil) {
        self.client = client
        self.previousValue = previousValue
    }

    init<Args>(
        client: ConvexClient,
        query: QueryReference<Args, Output>,
        args: Args,
        previousValue: Output? = nil,
        persist: Bool = false
    ) {
        self.client = client
        self.previousValue = previousValue
        bind(client: client, query: query, args: args, keepPrevious: previousValue != nil, persist: persist)
    }

    /// Switches this observed query to new arguments (or `nil` to skip),
    /// optionally retaining the last non-nil value while the new subscription
    /// loads.
    public func update<Args>(
        _ query: QueryReference<Args, Output>,
        _ args: Args?,
        keepPrevious: Bool = false,
        persist: Bool = false
    ) {
        guard let client else { return }
        let retained = keepPrevious ? value : nil
        lease?.cancel()
        lease = nil
        boundQuery = nil
        generation += 1
        state = .loading
        previousValue = retained
        guard let args else { return }
        bind(client: client, query: query, args: args, keepPrevious: keepPrevious, persist: persist)
    }

    /// Retries this query by tearing down and re-subscribing only this query's
    /// underlying subscription without affecting other cached queries.
    public func retry() {
        guard let client, let boundQuery, lease != nil else { return }
        state = .loading
        client.queryCache.retry(name: boundQuery.name, args: boundQuery.args)
    }

    /// Stops updating, as of now. The last state stays readable.
    public func cancel() {
        lease?.cancel()
        lease = nil
        boundQuery = nil
        generation += 1
    }

    private func bind<Args>(
        client: ConvexClient,
        query: QueryReference<Args, Output>,
        args: Args,
        keepPrevious: Bool,
        persist: Bool
    ) {
        let convexArgs: [String: ConvexValue]
        do {
            convexArgs = try encodeConvexArgs(args, for: query.name)
        } catch {
            previousValue = nil
            state = .failure(error)
            return
        }

        let currentGeneration = generation
        let snapshotNamespace = client.snapshotNamespace
        let queryName = query.name
        boundQuery = (name: queryName, args: convexArgs)

        let (lease, initialState) = client.queryCache.acquire(
            name: queryName,
            args: convexArgs,
            ffiArgs: convexArgs.mapValues(\.ffi),
            handler: .mainActor { [weak self, weak client] ffiState in
                if persist, case .value(let raw) = ffiState {
                    client?.saveSnapshot(name: queryName, args: convexArgs, value: raw, namespace: snapshotNamespace)
                }
                let decoded = decodeState(ffiState, as: Output.self)
                return {
                    // A change that was on its way when the query was
                    // cancelled or rebound comes too late.
                    guard let self, self.lease != nil, self.generation == currentGeneration else { return }
                    self.apply(decoded)
                }
            }
        )
        self.lease = lease

        let decodedInitial = decodeState(initialState, as: Output.self)
        if !decodedInitial.isLoading {
            if persist, case .value(let raw) = initialState {
                client.saveSnapshot(name: queryName, args: convexArgs, value: raw, namespace: snapshotNamespace)
            }
            apply(decodedInitial)
        } else if persist,
            let snapshot = client.loadSnapshot(name: queryName, args: convexArgs, as: Output.self)
        {
            previousValue = snapshot
        } else if !keepPrevious {
            previousValue = nil
        }
    }

    private func apply(_ newState: QueryState<Output>) {
        if !newState.isLoading {
            previousValue = nil
        }
        state = newState
    }
}

extension ConvexClient {
    /// Subscribes to a query for the UI.
    ///
    /// Pass `nil` for `args` to skip the query, for example while the value
    /// it depends on isn't known yet. A skipped query stays loading.
    ///
    /// - Parameters:
    ///   - query: The typed query reference to observe.
    ///   - args: Query arguments, or `nil` to skip subscribing.
    ///   - previousValue: Optional value to show while loading (`isStale == true`).
    ///   - persist: When `true` and the client has a ``ConvexSnapshotStore``,
    ///     loads the last saved snapshot on cold start and refreshes it whenever
    ///     live data arrives.
    @MainActor
    public func observe<Args, Output>(
        _ query: QueryReference<Args, Output>,
        _ args: Args?,
        previousValue: Output? = nil,
        persist: Bool = false
    ) -> ObservedQuery<Output> {
        guard let args else { return ObservedQuery(client: self, previousValue: previousValue) }
        return ObservedQuery(
            client: self,
            query: query,
            args: args,
            previousValue: previousValue,
            persist: persist
        )
    }

    /// Subscribes to a query that takes no arguments, for the UI.
    @MainActor
    public func observe<Output>(
        _ query: QueryReference<NoArgs, Output>,
        previousValue: Output? = nil,
        persist: Bool = false
    ) -> ObservedQuery<Output> {
        observe(query, NoArgs(), previousValue: previousValue, persist: persist)
    }
}
