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

    /// The latest result, or `nil` while the query is loading or after it
    /// failed.
    public var value: Output? { state.value }

    /// Why the query failed, if it did.
    public var error: (any Error)? { state.error }

    /// Whether the query has neither a result nor an error yet.
    ///
    /// A skipped query stays in this state.
    public var isLoading: Bool { state.isLoading }

    @ObservationIgnored private var token: SubscriptionToken?

    /// A query that isn't subscribed to anything, and stays loading.
    init() {}

    init<Args>(client: ConvexClient, query: QueryReference<Args, Output>, args: Args) {
        do {
            token = try client.subscription(query, args, handler: .mainActor { [weak self] state in
                let state = decodeState(state, as: Output.self)
                return {
                    // A change that was on its way when the query was
                    // cancelled comes too late.
                    guard let self, self.token != nil else { return }
                    self.state = state
                }
            })
        } catch {
            state = .failure(error)
        }
    }

    /// Stops updating, as of now. The last state stays readable.
    public func cancel() {
        token = nil
    }
}

extension ConvexClient {
    /// Subscribes to a query for the UI.
    ///
    /// Pass `nil` for `args` to skip the query, for example while the value
    /// it depends on isn't known yet. A skipped query stays loading.
    @MainActor
    public func observe<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args?
    ) -> ObservedQuery<Output> {
        guard let args else { return ObservedQuery() }
        return ObservedQuery(client: self, query: query, args: args)
    }

    /// Subscribes to a query that takes no arguments, for the UI.
    @MainActor
    public func observe<Output>(_ query: QueryReference<NoArgs, Output>) -> ObservedQuery<Output> {
        ObservedQuery(client: self, query: query, args: NoArgs())
    }
}
