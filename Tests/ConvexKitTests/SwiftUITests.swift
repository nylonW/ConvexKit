// The SwiftUI property wrappers, in views hosted the way an app hosts them.
//
// Only on macOS: a test host on iOS has no scene for a window, and without
// one UIKit doesn't run the bodies of views as an app would. What's tested
// here doesn't depend on the platform.
//
// And only without a backend. Some integration tests catch states that last a
// moment by checking on the main actor every millisecond, and SwiftUI holds
// the main actor while it loads, long enough for them to miss one. Offline,
// queries stay loading, and optimistic updates still show.
#if canImport(SwiftUI) && canImport(AppKit)
import AppKit
@testable import ConvexKit
import ConvexKitSwiftUI
import SwiftUI
import Testing

@Suite(.enabled(if: !Backend.isAvailable))
@MainActor
struct ConvexQueryTests {
    /// Nothing listens on this port, so queries stay loading.
    let offline = try! ConvexClient(deploymentURL: "http://127.0.0.1:9")

    @Test func withoutAClientThereIsNoQuery() {
        let seen = Seen<Int>()
        _ = Host(QueryRoot(client: nil, channel: "a", seen: seen))
        #expect(seen.renders > 0)
        #expect(seen.query == nil)
        #expect(seen.value == nil)
    }

    @Test func withAClientTheQueryLoads() {
        let seen = Seen<Int>()
        _ = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        #expect(seen.query?.isLoading == true)
        #expect(seen.value == nil)
    }

    @Test func theQueryIsKeptWhileTheViewUpdates() throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        let first = try #require(seen.query)
        let renders = seen.renders
        // Nothing changed, so the body doesn't run. Bodies that run in the
        // other tests ran because something did.
        host.render()
        #expect(seen.renders == renders)

        host.rootView = QueryRoot(client: offline, channel: "a", tick: 1, seen: seen)
        #expect(seen.renders > renders)
        #expect(seen.query === first)
    }

    @Test func otherArgumentsSubscribeAgain() throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        weak var first: ObservedQuery<Int>?
        first = seen.query
        #expect(first != nil)

        host.rootView = QueryRoot(client: offline, channel: "b", seen: seen)
        let second = try #require(seen.query)
        #expect(second !== first)
        #expect(second.isLoading)
        // The old subscription isn't kept alive.
        #expect(first == nil)
    }

    @Test func nilArgumentsSkipTheQuery() async throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: nil, seen: seen))
        let skipped = try #require(seen.query)
        #expect(skipped.isLoading)

        // Setting a result for the empty-args or "a" query doesn't wake up the
        // skipped query, because no subscription was opened.
        let client = offline
        let probe = Task {
            try await client.mutation(Functions.send, SendArgs(channel: "a", body: "hello")) { store in
                try store.setQuery(Functions.count, ChannelArgs(channel: "a"), 5)
            }
        }
        defer { probe.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        host.render()
        #expect(skipped.isLoading)
        #expect(seen.value == nil)

        // Switching to real arguments opens a subscription, which immediately
        // reflects the optimistic value.
        host.rootView = QueryRoot(client: offline, channel: "a", seen: seen)
        #expect(seen.query !== skipped)
        try await waitUntil {
            host.render()
            return seen.value == 5
        }
    }

    @Test func anotherClientSubscribesAgain() throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        let first = try #require(seen.query)

        let other = try ConvexClient(deploymentURL: "http://127.0.0.1:9")
        host.rootView = QueryRoot(client: other, channel: "a", seen: seen)
        #expect(seen.query != nil)
        #expect(seen.query !== first)

        host.rootView = QueryRoot(client: nil, channel: "a", seen: seen)
        #expect(seen.query == nil)
    }

    @Test func theQueryEndsWithTheView() throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        weak var query: ObservedQuery<Int>?
        query = seen.query
        #expect(query != nil)

        host.rootView = QueryRoot(client: offline, channel: "a", isShown: false, seen: seen)
        seen.query = nil
        #expect(query == nil)
    }

    @Test func theViewFollowsTheResult() async throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", seen: seen))
        #expect(seen.value == nil)
        let renders = seen.renders

        // The mutation can't complete offline, but its update shows, and
        // the view runs its body again because the query changed.
        let client = offline
        let mutation = Task {
            try await client.mutation(Functions.send, SendArgs(channel: "a", body: "hello")) { store in
                try store.setQuery(Functions.count, ChannelArgs(channel: "a"), 5)
            }
        }
        defer { mutation.cancel() }
        try await waitUntil {
            host.render()
            return seen.value == 5
        }
        #expect(seen.renders > renders)
    }

    @Test func keepPreviousRetainsValueAcrossArgumentChanges() async throws {
        let seen = Seen<Int>()
        let host = Host(QueryRoot(client: offline, channel: "a", keepPrevious: true, seen: seen))

        let client = offline
        let mutation = Task {
            try await client.mutation(Functions.send, SendArgs(channel: "a", body: "hello")) { store in
                try store.setQuery(Functions.count, ChannelArgs(channel: "a"), 7)
            }
        }
        defer { mutation.cancel() }
        try await waitUntil {
            host.render()
            return seen.value == 7
        }

        // Switch to channel "b" (offline, still loading) with keepPrevious: true.
        host.rootView = QueryRoot(client: offline, channel: "b", keepPrevious: true, seen: seen)
        #expect(seen.value == 7)
        #expect(seen.query?.isStale == true)
        #expect(seen.query?.isLoading == true)
    }

    @Test func persistedRendersSnapshotOnFirstFrame() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("convexkit-swiftui-snap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let client = try ConvexClient(
            deploymentURL: "http://127.0.0.1:9",
            queryCache: .disabled,
            snapshotStore: store,
            snapshotNamespace: "swiftui"
        )
        let key = SnapshotCodec.snapshotKey(
            namespace: "swiftui",
            name: Functions.count.name,
            args: ["channel": .string("a")]
        )
        store.save(try #require(SnapshotCodec.encode(.float64(42))), forKey: key)

        let seen = Seen<Int>()
        _ = Host(QueryRoot(client: client, channel: "a", persisted: true, seen: seen))
        #expect(seen.value == 42)
        #expect(seen.query?.isStale == true)
        #expect(seen.query?.isLoading == true)
    }
}

@Suite(.enabled(if: !Backend.isAvailable))
@MainActor
struct ConvexPaginatedQueryTests {
    let offline = try! ConvexClient(deploymentURL: "http://127.0.0.1:9")

    @Test func withoutAClientThereIsNoQuery() {
        let seen = Seen<Message>()
        _ = Host(PageRoot(client: nil, channel: "a", seen: seen))
        #expect(seen.renders > 0)
        #expect(seen.pages == nil)
    }

    @Test func theQueryIsKeptWhileTheViewUpdates() throws {
        let seen = Seen<Message>()
        let host = Host(PageRoot(client: offline, channel: "a", seen: seen))
        let first = try #require(seen.pages)
        #expect(first.status == .loadingFirstPage)

        host.rootView = PageRoot(client: offline, channel: "a", tick: 1, seen: seen)
        #expect(seen.pages === first)
    }

    @Test func otherArgumentsOrPageSizesStartOver() throws {
        let seen = Seen<Message>()
        let host = Host(PageRoot(client: offline, channel: "a", seen: seen))
        weak var first: PaginatedQuery<Message>?
        first = seen.pages
        #expect(first != nil)

        host.rootView = PageRoot(client: offline, channel: "b", seen: seen)
        let second = try #require(seen.pages)
        #expect(second !== first)
        #expect(first == nil)

        host.rootView = PageRoot(client: offline, channel: "b", initialNumItems: 20, seen: seen)
        #expect(seen.pages != nil)
        #expect(seen.pages !== second)
    }

    @Test func nilArgumentsSkipTheQuery() throws {
        let seen = Seen<Message>()
        _ = Host(PageRoot(client: offline, channel: nil, seen: seen))
        let skipped = try #require(seen.pages)
        #expect(skipped.status == .loadingFirstPage)
        #expect(!skipped.loadMore(10))
    }
}

// MARK: Views

/// What the views below saw, the last time their body ran.
@MainActor
private final class Seen<Item: Decodable & Sendable> {
    var renders = 0
    var value: Int?
    var query: ObservedQuery<Int>?
    var pages: PaginatedQuery<Item>?
}

private struct QueryRoot: View {
    var client: ConvexClient?
    var channel: String?
    var tick = 0
    var isShown = true
    var keepPrevious = false
    var persisted = false
    let seen: Seen<Int>

    var body: some View {
        VStack {
            if isShown {
                CountView(
                    channel: channel,
                    tick: tick,
                    keepPrevious: keepPrevious,
                    persisted: persisted,
                    seen: seen
                )
            }
        }
        .environment(\.convexClient, client)
    }
}

private struct CountView: View {
    @ConvexQuery private var count: Int?
    let tick: Int
    let seen: Seen<Int>

    init(channel: String?, tick: Int, keepPrevious: Bool = false, persisted: Bool = false, seen: Seen<Int>) {
        _count = ConvexQuery(
            Functions.count,
            channel.map { ChannelArgs(channel: $0) },
            keepPrevious: keepPrevious,
            persisted: persisted
        )
        self.tick = tick
        self.seen = seen
    }

    var body: some View {
        seen.renders += 1
        seen.value = count
        seen.query = $count
        return Text("\(count ?? -1) \(tick)")
    }
}

private struct PageRoot: View {
    var client: ConvexClient?
    var channel: String?
    var initialNumItems = 10
    var tick = 0
    let seen: Seen<Message>

    var body: some View {
        PageView(channel: channel, initialNumItems: initialNumItems, tick: tick, seen: seen)
            .environment(\.convexClient, client)
    }
}

private struct PageView: View {
    @ConvexPaginatedQuery private var messages: PaginatedQuery<Message>?
    let tick: Int
    let seen: Seen<Message>

    init(channel: String?, initialNumItems: Int, tick: Int, seen: Seen<Message>) {
        _messages = ConvexPaginatedQuery(
            Functions.page, channel.map { ChannelArgs(channel: $0) }, initialNumItems: initialNumItems)
        self.tick = tick
        self.seen = seen
    }

    var body: some View {
        seen.renders += 1
        seen.pages = messages
        return Text("\(messages?.results.count ?? -1) \(tick)")
    }
}

// MARK: Hosting

/// Shows a view the way an app does, and runs its body when asked.
@MainActor
private final class Host<Content: View> {
    private let host: NSHostingView<Content>

    init(_ content: Content) {
        host = NSHostingView(rootView: content)
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        render()
    }

    /// Replacing it updates the view, as when a parent's body runs again.
    var rootView: Content {
        get { host.rootView }
        set {
            host.rootView = newValue
            render()
        }
    }

    /// Runs the body of every view that needs it.
    func render() {
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
    }
}
#endif
