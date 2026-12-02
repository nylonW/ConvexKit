import Foundation
import Observation
internal import ConvexKitBindings

/// How far a ``PaginatedQuery`` has got.
public enum PaginationStatus: Sendable, Hashable {
    /// The first page hasn't loaded yet.
    case loadingFirstPage
    /// There are more items, which ``PaginatedQuery/loadMore(_:)`` loads.
    case canLoadMore
    /// Another page is loading.
    case loadingMore
    /// Everything is loaded.
    case exhausted
}

/// The live results of a paginated query, for the UI to read.
///
/// This is ConvexKit's counterpart of React's `usePaginatedQuery`. It loads
/// one page, and more when you ask. All loaded pages stay up to date: when
/// items are added or removed on the server, ``results`` changes, without
/// gaps or duplicates between the pages.
///
/// ```swift
/// @State private var messages = client.paginate(API.messages.page, .init(channel: "general"), initialNumItems: 20)
///
/// var body: some View {
///     List {
///         ForEach(messages.results) { message in Text(message.body) }
///         if messages.status == .canLoadMore {
///             Button("Load more") { messages.loadMore(20) }
///         }
///     }
/// }
/// ```
@MainActor
@Observable
public final class PaginatedQuery<Item: Decodable & Sendable> {
    /// The items of all the pages loaded so far, in order.
    public private(set) var results: [Item] = []

    /// Whether there's more to load, and whether it's loading.
    public private(set) var status = PaginationStatus.loadingFirstPage

    /// Why a page failed to load, if one did.
    public private(set) var error: (any Error)?

    /// Whether a page is loading right now.
    public var isLoading: Bool { status == .loadingFirstPage || status == .loadingMore }

    /// What one call of the query returns.
    private struct Page: Decodable, Sendable {
        var page: [Item]
        var isDone: Bool
        var continueCursor: String
        /// Where the server suggests cutting the page in two, once it has
        /// grown too large.
        var splitCursor: String?
        var pageStatus: String?

        var wantsSplit: Bool { pageStatus == "SplitRecommended" || pageStatus == "SplitRequired" }
    }

    private struct Subscription {
        var cursor: String?
        var endCursor: String?
        var numItems: Int
        var state = QueryState<Page>.loading
        /// Keeps the page subscribed.
        var token: SubscriptionToken
    }

    @ObservationIgnored private let client: ConvexClient?
    @ObservationIgnored private let name: String
    @ObservationIgnored private let args: [String: FfiValue]
    @ObservationIgnored private let initialNumItems: Int
    /// Sent with every page, so two paginated queries with the same
    /// arguments each get pages of their own.
    @ObservationIgnored private var paginationID = PaginationID.next()
    @ObservationIgnored private var subscriptions: [Int: Subscription] = [:]
    /// The pages that make up the results, in order.
    @ObservationIgnored private var pages: [Int] = []
    /// Pages being replaced by two smaller ones, which aren't both loaded
    /// yet.
    @ObservationIgnored private var splits: [Int: (Int, Int)] = [:]
    @ObservationIgnored private var nextPage = 0

    /// How many pages the results are made of.
    var pageCount: Int { pages.count }

    /// A query that isn't subscribed to anything, and stays loading.
    init() {
        client = nil
        name = ""
        args = [:]
        initialNumItems = 0
    }

    init(client: ConvexClient, name: String, args: [String: FfiValue], initialNumItems: Int) {
        self.client = client
        self.name = name
        self.args = args
        self.initialNumItems = initialNumItems
        pages = [subscribe(cursor: nil, endCursor: nil, numItems: initialNumItems)]
    }

    /// Loads another page of about `numItems` items.
    ///
    /// This does nothing unless ``status`` is ``PaginationStatus/canLoadMore``,
    /// so it's safe to call whenever the end of a list scrolls into view.
    /// Returns whether it started loading.
    @discardableResult
    public func loadMore(_ numItems: Int) -> Bool {
        guard status == .canLoadMore, let last = pages.last,
            case .success(let page)? = subscriptions[last]?.state
        else { return false }
        pages.append(subscribe(cursor: page.continueCursor, endCursor: nil, numItems: numItems))
        status = .loadingMore
        return true
    }

    /// Retries failed page subscriptions (or restarts from the first page when
    /// the first page failed), clearing ``error`` without affecting other
    /// cached queries on the client.
    public func retry() {
        guard client != nil else { return }
        let failedIndices = pages.indices.filter { index in
            if case .failure = subscriptions[pages[index]]?.state { true } else { false }
        }
        guard !failedIndices.isEmpty else {
            if error != nil {
                restart()
            }
            return
        }
        if failedIndices.contains(0) {
            restart()
            return
        }
        error = nil
        for index in failedIndices {
            let oldKey = pages[index]
            guard let oldSub = subscriptions[oldKey] else { continue }
            let newKey = subscribe(cursor: oldSub.cursor, endCursor: oldSub.endCursor, numItems: oldSub.numItems)
            pages[index] = newKey
            subscriptions[oldKey] = nil
        }
        refresh()
    }

    private func subscribe(cursor: String?, endCursor: String?, numItems: Int) -> Int {
        guard let client else { return -1 }
        let key = nextPage
        nextPage += 1

        var options: [String: FfiValue] = [
            "numItems": .float64(value: Double(numItems)),
            "cursor": cursor.map { .string(value: $0) } ?? .null,
            "id": .float64(value: Double(paginationID)),
        ]
        if let endCursor { options["endCursor"] = .string(value: endCursor) }
        var args = args
        args["paginationOpts"] = .object(fields: options)

        let id = paginationID
        let token = SubscriptionToken(
            core: client.core, bridge: client.bridge, name: name, args: args,
            handler: .mainActor { [weak self] state in
                let state = decodeState(state, as: Page.self)
                return { self?.update(key, of: id, to: state) }
            })
        subscriptions[key] = Subscription(cursor: cursor, endCursor: endCursor, numItems: numItems, token: token)
        return key
    }

    private func update(_ key: Int, of id: Int, to state: QueryState<Page>) {
        // Results of the pages from before a restart can still be on their
        // way.
        guard id == paginationID, subscriptions[key] != nil else { return }
        subscriptions[key]?.state = state
        splitLargePages()
        refresh()
    }

    /// A page grows as items are added in its range, without limit. The
    /// server says where to cut one that got too large. Both halves load
    /// before they replace it, so nothing disappears in between. A half that
    /// fails replaces it too, so that the failure shows.
    private func splitLargePages() {
        for key in pages {
            guard let subscription = subscriptions[key], case .success(let page) = subscription.state else {
                continue
            }
            if let (first, second) = splits[key] {
                guard let firstHalf = subscriptions[first], let secondHalf = subscriptions[second],
                    !firstHalf.state.isLoading, !secondHalf.state.isLoading
                else { continue }
                pages.replaceSubrange(pages.firstIndex(of: key).map { $0...$0 }!, with: [first, second])
                subscriptions[key] = nil
                splits[key] = nil
            } else if let splitCursor = page.splitCursor,
                page.wantsSplit || page.page.count > initialNumItems * 2
            {
                splits[key] = (
                    subscribe(cursor: subscription.cursor, endCursor: splitCursor, numItems: subscription.numItems),
                    subscribe(cursor: splitCursor, endCursor: page.continueCursor, numItems: subscription.numItems)
                )
            }
        }
    }

    private func refresh() {
        var items: [Item] = []
        var last: Page?
        var isComplete = true
        var failure: (any Error)?
        loop: for key in pages {
            switch subscriptions[key]?.state {
            case .success(let page):
                // The server couldn't read the whole page. It's being split,
                // and its halves will have everything.
                if page.pageStatus == "SplitRequired" {
                    isComplete = false
                    break loop
                }
                items += page.page
                last = page
            case .failure(let error):
                failure = error
                isComplete = false
                break loop
            case .loading, nil:
                isComplete = false
                break loop
            }
        }

        if let failure, Self.isInvalidCursor(failure) {
            // The data changed so much that the cursors are no good anymore.
            restart()
            return
        }
        error = failure
        results = items
        let status: PaginationStatus =
            if !isComplete || last == nil {
                nextPage == 1 ? .loadingFirstPage : .loadingMore
            } else if last?.isDone == true {
                .exhausted
            } else {
                .canLoadMore
            }
        if status != self.status { self.status = status }
    }

    private static func isInvalidCursor(_ error: any Error) -> Bool {
        if let error = error as? ConvexFunctionError { return error.message.contains("InvalidCursor") }
        if let error = error as? ConvexError, case .object(let data) = error.data {
            return data["paginationError"] == .string("InvalidCursor")
        }
        return false
    }

    /// Starts over from the first page.
    private func restart() {
        subscriptions = [:]
        splits = [:]
        nextPage = 0
        paginationID = PaginationID.next()
        results = []
        error = nil
        status = .loadingFirstPage
        pages = [subscribe(cursor: nil, endCursor: nil, numItems: initialNumItems)]
    }
}

private enum PaginationID {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last = 0

    static func next() -> Int {
        lock.withLock {
            last += 1
            return last
        }
    }
}

extension ConvexClient {
    /// Loads a paginated query for the UI, a page at a time.
    ///
    /// The first page has about `initialNumItems` items. Pass `nil` for
    /// `args` to skip the query. A skipped query stays loading.
    @MainActor
    public func paginate<Args, Item>(
        _ query: PaginatedQueryReference<Args, Item>, _ args: Args?, initialNumItems: Int
    ) -> PaginatedQuery<Item> {
        guard let args else { return PaginatedQuery() }
        do {
            return PaginatedQuery(
                client: self, name: query.name, args: try encodeArgs(args, for: query.name),
                initialNumItems: initialNumItems)
        } catch {
            warn("The arguments of \(query.name) couldn't be encoded, so it stays loading: \(error)")
            return PaginatedQuery()
        }
    }

    /// Loads a paginated query that takes no other arguments.
    @MainActor
    public func paginate<Item>(
        _ query: PaginatedQueryReference<NoArgs, Item>, initialNumItems: Int
    ) -> PaginatedQuery<Item> {
        paginate(query, NoArgs(), initialNumItems: initialNumItems)
    }
}

// MARK: - Optimistic updates

extension OptimisticLocalStore {
    /// Adds `item` at the start of a paginated query's results.
    ///
    /// Use this for a list that shows the newest items first. It does nothing
    /// until the first page has loaded. With `args`, only the paginated
    /// queries called with exactly those arguments change. Otherwise all of
    /// `query` do.
    public func insertAtTop<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>, matching args: Args? = nil, _ item: Item
    ) throws {
        let item = try ConvexEncoder().encode(item).ffi
        try updatePages(of: query.name, matching: args) { cursor, _, items in
            if cursor == nil { items.insert(item, at: 0) }
        }
    }

    /// Adds `item` at the start of every paginated query matching a subset of
    /// arguments (`argsToMatch`, ignoring `paginationOpts`).
    ///
    /// For each entry in `argsToMatch`:
    /// - A non-`nil` value requires the query's argument to equal that value.
    /// - A `nil` value requires the key to be absent from the query's arguments
    ///   (or explicitly `null`), which lets you match e.g. `["threadId": .string(id), "streamArgs": nil]`.
    /// - Keys not listed in `argsToMatch` may have any value.
    ///
    /// Sibling fields returned alongside `{ page, isDone, continueCursor }`
    /// (such as `streams`) are preserved unchanged.
    public func insertAtTop<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>,
        argsToMatch: [String: ConvexValue?],
        _ item: Item
    ) throws {
        let item = try ConvexEncoder().encode(item).ffi
        try updatePages(of: query.name, argsToMatch: argsToMatch) { cursor, _, items in
            if cursor == nil { items.insert(item, at: 0) }
        }
    }

    /// Adds `item` at the end of a paginated query's results, if the last
    /// page is loaded.
    ///
    /// Use this for a list that shows the newest items last. While there are
    /// more pages to load, the new item belongs to one of those, and this
    /// does nothing.
    public func insertAtBottomIfLoaded<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>, matching args: Args? = nil, _ item: Item
    ) throws {
        let item = try ConvexEncoder().encode(item).ffi
        try updatePages(of: query.name, matching: args) { _, isDone, items in
            if isDone { items.append(item) }
        }
    }

    /// Adds `item` at the end of every loaded last page whose query matches
    /// the subset `argsToMatch` (ignoring `paginationOpts`).
    public func insertAtBottomIfLoaded<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>,
        argsToMatch: [String: ConvexValue?],
        _ item: Item
    ) throws {
        let item = try ConvexEncoder().encode(item).ffi
        try updatePages(of: query.name, argsToMatch: argsToMatch) { _, isDone, items in
            if isDone { items.append(item) }
        }
    }

    /// Changes the items of every loaded page of a paginated query.
    ///
    /// `update` is called with the items of one page at a time. Use it to
    /// edit or remove items:
    ///
    /// ```swift
    /// try store.updateItems(of: API.messages.page) { messages in
    ///     messages.removeAll { $0.id == id }
    /// }
    /// ```
    public func updateItems<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>, matching args: Args? = nil,
        _ update: (inout [Item]) throws -> Void
    ) throws {
        try updatePages(of: query.name, matching: args) { _, _, items in
            var decoded = try items.map { try ConvexDecoder().decode(Item.self, from: ConvexValue($0)) }
            try update(&decoded)
            items = try decoded.map { try ConvexEncoder().encode($0).ffi }
        }
    }

    /// Changes the items of every loaded page whose query matches the subset
    /// `argsToMatch` (ignoring `paginationOpts`).
    public func updateItems<Args, Item: Encodable>(
        of query: PaginatedQueryReference<Args, Item>,
        argsToMatch: [String: ConvexValue?],
        _ update: (inout [Item]) throws -> Void
    ) throws {
        try updatePages(of: query.name, argsToMatch: argsToMatch) { _, _, items in
            var decoded = try items.map { try ConvexDecoder().decode(Item.self, from: ConvexValue($0)) }
            try update(&decoded)
            items = try decoded.map { try ConvexEncoder().encode($0).ffi }
        }
    }

    /// Returns the decoded `page` arrays of every loaded paginated subscription
    /// to `query` whose arguments match the subset `argsToMatch` (ignoring
    /// `paginationOpts`).
    public func paginatedPages<Args, Item>(
        of query: PaginatedQueryReference<Args, Item>,
        argsToMatch: [String: ConvexValue?]
    ) throws -> [[Item]] {
        var matched: [[Item]] = []
        for entry in store.getAllQueries(name: query.name) {
            var arguments = entry.args
            guard case .object = arguments.removeValue(forKey: "paginationOpts"),
                Self.matchesPartial(arguments: arguments, argsToMatch: argsToMatch),
                case .object(let result)? = entry.value,
                case .array(let items)? = result["page"]
            else { continue }
            matched.append(try items.map { try ConvexDecoder().decode(Item.self, from: ConvexValue($0)) })
        }
        return matched
    }

    private func updatePages(
        of name: String, matching args: (some Encodable)?,
        _ update: (_ cursor: String?, _ isDone: Bool, _ items: inout [FfiValue]) throws -> Void
    ) throws {
        let expected = try args.map { try encodeArgs($0, for: name) }
        try updatePages(of: name, where: { arguments in expected == nil || expected == arguments }, update)
    }

    private func updatePages(
        of name: String, argsToMatch: [String: ConvexValue?],
        _ update: (_ cursor: String?, _ isDone: Bool, _ items: inout [FfiValue]) throws -> Void
    ) throws {
        try updatePages(
            of: name,
            where: { arguments in Self.matchesPartial(arguments: arguments, argsToMatch: argsToMatch) },
            update
        )
    }

    private func updatePages(
        of name: String,
        where predicate: ([String: FfiValue]) -> Bool,
        _ update: (_ cursor: String?, _ isDone: Bool, _ items: inout [FfiValue]) throws -> Void
    ) throws {
        for entry in store.getAllQueries(name: name) {
            var arguments = entry.args
            guard case .object(let options)? = arguments.removeValue(forKey: "paginationOpts"),
                predicate(arguments),
                case .object(var result)? = entry.value,
                case .array(var items)? = result["page"]
            else { continue }
            let cursor: String? = if case .string(let cursor)? = options["cursor"] { cursor } else { nil }
            let isDone = result["isDone"] == .boolean(value: true)
            let before = items
            try update(cursor, isDone, &items)
            guard items != before else { continue }
            result["page"] = .array(values: items)
            store.setQuery(name: name, args: entry.args, value: .object(fields: result))
        }
    }

    private static func matchesPartial(
        arguments: [String: FfiValue],
        argsToMatch: [String: ConvexValue?]
    ) -> Bool {
        for (key, expected) in argsToMatch {
            if let expected {
                guard arguments[key] == expected.ffi else { return false }
            } else {
                if let existing = arguments[key], existing != .null {
                    return false
                }
            }
        }
        return true
    }
}
