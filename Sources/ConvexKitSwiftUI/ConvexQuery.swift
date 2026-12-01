// SwiftUI conveniences on top of ConvexKit. Everything here is for Apple
// platforms. On Linux this file compiles to nothing.
#if canImport(SwiftUI)
import ConvexKit
import SwiftUI

extension EnvironmentValues {
    /// The Convex client the `@ConvexQuery` and `@ConvexPaginatedQuery`
    /// properties of the views below use.
    @Entry public var convexClient: ConvexClient? = nil
}

extension View {
    /// Gives this view and the ones inside it a Convex client to query.
    ///
    /// ```swift
    /// ContentView().convexClient(client)
    /// ```
    public func convexClient(_ client: ConvexClient) -> some View {
        environment(\.convexClient, client)
    }
}

/// The live result of a Convex query, as a property of a view.
///
/// The view updates when the result changes. The value is `nil` while the
/// query is loading, and if it failed. The projected value, `$messages`, is
/// the ``ObservedQuery``, which has the error and the loading state.
///
/// ```swift
/// struct MessageList: View {
///     @ConvexQuery private var messages: [API.Doc.messages]?
///
///     init(channel: String) {
///         _messages = ConvexQuery(API.messages.list, .init(channel: channel))
///     }
///
///     var body: some View {
///         List(messages ?? []) { message in Text(message.body) }
///     }
/// }
/// ```
///
/// The client comes from the environment, where `convexClient(_:)` puts it.
/// Pass `nil` for the arguments to skip the query.
@MainActor
@propertyWrapper
public struct ConvexQuery<Output: Decodable & Sendable>: DynamicProperty {
    @Environment(\.convexClient) private var client
    @State private var storage = Storage()

    /// What identifies the subscription: it's made again when this changes.
    private let key: AnyHashable?
    private let keepPrevious: Bool
    private let subscribe: @MainActor (ConvexClient, Output?) -> ObservedQuery<Output>

    @MainActor
    private final class Storage {
        var key: AnyHashable?
        var client: ConvexClient?
        var query: ObservedQuery<Output>?
    }

    public init<Args: Hashable>(
        _ query: QueryReference<Args, Output>,
        _ args: Args?,
        keepPrevious: Bool = false,
        persisted: Bool = false
    ) {
        key = args.map { AnyHashable(Key(name: query.name, args: $0)) }
        self.keepPrevious = keepPrevious
        subscribe = { client, previous in
            client.observe(query, args, previousValue: previous, persist: persisted)
        }
    }

    public init(
        _ query: QueryReference<NoArgs, Output>,
        keepPrevious: Bool = false,
        persisted: Bool = false
    ) {
        self.init(query, NoArgs(), keepPrevious: keepPrevious, persisted: persisted)
    }

    public var wrappedValue: Output? { storage.query?.value }

    public var projectedValue: ObservedQuery<Output>? { storage.query }

    public nonisolated func update() {
        MainActor.assumeIsolated {
            guard storage.query == nil || storage.key != key || storage.client !== client else { return }
            let previous = (keepPrevious && storage.client === client) ? storage.query?.value : nil
            storage.key = key
            storage.client = client
            storage.query = client.map { subscribe($0, previous) }
        }
    }
}

/// The live results of a paginated Convex query, as a property of a view.
///
/// ```swift
/// struct MessageList: View {
///     @ConvexPaginatedQuery private var messages: PaginatedQuery<API.Doc.messages>?
///
///     init(channel: String) {
///         _messages = ConvexPaginatedQuery(API.messages.page, .init(channel: channel), initialNumItems: 20)
///     }
///
///     var body: some View {
///         List {
///             ForEach(messages?.results ?? []) { message in Text(message.body) }
///             if messages?.status == .canLoadMore {
///                 Button("Load more") { messages?.loadMore(20) }
///             }
///         }
///     }
/// }
/// ```
@MainActor
@propertyWrapper
public struct ConvexPaginatedQuery<Item: Decodable & Sendable>: DynamicProperty {
    @Environment(\.convexClient) private var client
    @State private var storage = Storage()

    private let key: AnyHashable?
    private let subscribe: @MainActor (ConvexClient) -> PaginatedQuery<Item>

    @MainActor
    private final class Storage {
        var key: AnyHashable?
        var client: ConvexClient?
        var query: PaginatedQuery<Item>?
    }

    public init<Args: Hashable>(
        _ query: PaginatedQueryReference<Args, Item>, _ args: Args?, initialNumItems: Int
    ) {
        // A different first page size starts the query over, as in React.
        key = args.map { AnyHashable(Key(name: query.name, args: $0, initialNumItems: initialNumItems)) }
        subscribe = { $0.paginate(query, args, initialNumItems: initialNumItems) }
    }

    /// The paginated query, or `nil` if there's no client in the environment.
    public var wrappedValue: PaginatedQuery<Item>? { storage.query }

    public nonisolated func update() {
        MainActor.assumeIsolated {
            guard storage.query == nil || storage.key != key || storage.client !== client else { return }
            storage.key = key
            storage.client = client
            storage.query = client.map(subscribe)
        }
    }
}

private struct Key<Args: Hashable>: Hashable {
    var name: String
    var args: Args
    /// The size of the first page, for a paginated query.
    var initialNumItems: Int?
}
#endif
