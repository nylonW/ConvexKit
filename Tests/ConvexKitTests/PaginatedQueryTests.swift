import ConvexKit
import Foundation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct PaginatedQueryTests {
    let client: ConvexClient
    let channel = Backend.channel()
    var args: ChannelArgs { ChannelArgs(channel: channel) }

    init() throws {
        client = try Backend.client()
    }

    /// Adds messages "1" to "\(count)". The query lists the newest first.
    func send(_ range: ClosedRange<Int>) async throws {
        try await client.mutation(Functions.sendMany, SendManyArgs(channel: channel, bodies: range.map(String.init)))
    }

    func bodies(_ range: ClosedRange<Int>) -> [String] {
        range.reversed().map(String.init)
    }

    @Test func itLoadsAPageAtATimeUntilEverythingIsLoaded() async throws {
        try await send(1...12)
        let messages = client.paginate(Functions.page, args, initialNumItems: 5)
        #expect(messages.status == .loadingFirstPage)
        #expect(messages.isLoading)
        #expect(messages.results.isEmpty)
        // Not until there's something to continue from.
        #expect(!messages.loadMore(5))

        try await waitUntil { messages.status == .canLoadMore }
        #expect(messages.results.map(\.body) == bodies(8...12))

        #expect(messages.loadMore(5))
        #expect(messages.status == .loadingMore)
        // The pages loaded so far stay while the next one loads.
        #expect(messages.results.map(\.body) == bodies(8...12))
        try await waitUntil { messages.status == .canLoadMore }
        #expect(messages.results.map(\.body) == bodies(3...12))

        messages.loadMore(5)
        try await waitUntil { messages.status == .exhausted }
        #expect(messages.results.map(\.body) == bodies(1...12))
        #expect(!messages.isLoading)
        #expect(!messages.loadMore(5))
    }

    @Test func anEmptyQueryIsExhausted() async throws {
        let messages = client.paginate(Functions.page, args, initialNumItems: 5)
        try await waitUntil { messages.status == .exhausted }
        #expect(messages.results.isEmpty)
    }

    @Test func loadedPagesFollowTheData() async throws {
        try await send(1...8)
        let messages = client.paginate(Functions.page, args, initialNumItems: 3)
        try await waitUntil { messages.status == .canLoadMore }
        messages.loadMore(3)
        try await waitUntil { messages.results.count == 6 }
        #expect(messages.results.map(\.body) == bodies(3...8))

        // A new message lands in the first page, which grows. The second
        // page still starts where the first one ends.
        try await send(9...9)
        try await waitUntil { messages.results.count == 7 }
        #expect(messages.results.map(\.body) == bodies(3...9))

        // A message in the second page goes away.
        let removed = try #require(messages.results.first { $0.body == "4" })
        try await client.mutation(MutationReference<[String: Id<Message>], ConvexNull>("messages:remove"), ["id": removed._id])
        try await waitUntil { messages.results.count == 6 }
        #expect(messages.results.map(\.body) == ["9", "8", "7", "6", "5", "3"])
    }

    @Test func aPageThatGrewLargeIsSplitWithoutLosingItems() async throws {
        try await send(1...4)
        let messages = client.paginate(Functions.page, args, initialNumItems: 2)
        try await waitUntil { messages.status == .canLoadMore }
        messages.loadMore(2)
        try await waitUntil { messages.status == .exhausted || messages.results.count == 4 }

        // The first page takes in everything new, so it grows well past
        // twice its size, which is when it gets split.
        for batch in [5...9, 10...14, 15...20] {
            try await send(batch)
        }
        try await waitUntil { messages.results.count == 20 }
        // Give the split time to finish, and check after every change that
        // nothing is missing or shown twice.
        for _ in 0..<40 {
            #expect(messages.results.map(\.body) == bodies(1...20))
            try await Task.sleep(for: .milliseconds(10))
        }

        // Still live after the split.
        try await send(21...21)
        try await waitUntil { messages.results.count == 21 }
        #expect(messages.results.map(\.body) == bodies(1...21))
    }

    @Test func aSkippedQueryStaysLoading() async throws {
        let messages = client.paginate(Functions.page, nil as ChannelArgs?, initialNumItems: 5)
        try await Task.sleep(for: .milliseconds(200))
        #expect(messages.status == .loadingFirstPage)
        #expect(messages.results.isEmpty)
        #expect(!messages.loadMore(5))
    }

    @Test func twoQueriesWithTheSameArgumentsPageOnTheirOwn() async throws {
        try await send(1...6)
        let first = client.paginate(Functions.page, args, initialNumItems: 2)
        let second = client.paginate(Functions.page, args, initialNumItems: 2)
        try await waitUntil { first.status == .canLoadMore && second.status == .canLoadMore }
        first.loadMore(2)
        try await waitUntil { first.results.count == 4 }
        #expect(second.results.count == 2)
    }

    @Test func anOptimisticUpdateInsertsAtTheTop() async throws {
        try await send(1...3)
        let args = args
        let messages = client.paginate(Functions.page, args, initialNumItems: 2)
        try await waitUntil { messages.status == .canLoadMore }
        let other = client.paginate(Functions.page, ChannelArgs(channel: Backend.channel()), initialNumItems: 2)
        try await waitUntil { other.status == .exhausted }

        let seen = Seen()
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                seen.record(messages.results.map(\.body))
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { watcher.cancel() }

        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "4")) { store in
            try store.insertAtTop(of: Functions.page, matching: args, .placeholder(channel: args.channel, body: "made up"))
        }
        try await waitUntil { messages.results.map(\.body) == ["4", "3", "2"] }
        #expect(seen.values.contains(["made up", "3", "2"]))
        // The made-up message and the real one never showed together.
        #expect(!seen.values.contains { $0.contains("made up") && $0.contains("4") })
        // The other channel's list was left alone.
        #expect(other.results.isEmpty)
    }

    @Test func anOptimisticUpdateChangesItemsInEveryPage() async throws {
        try await send(1...4)
        let args = args
        let messages = client.paginate(Functions.page, args, initialNumItems: 2)
        try await waitUntil { messages.status == .canLoadMore }
        messages.loadMore(2)
        try await waitUntil { messages.results.count == 4 }

        // The mutation fails, so the update is all that happens, and then
        // it's undone.
        let seen = Seen()
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                seen.record(messages.results.map(\.body))
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { watcher.cancel() }
        await #expect(throws: ConvexError.self) {
            try await client.mutation(Functions.sendForbidden, SendArgs(channel: args.channel, body: "x")) { store in
                try store.updateItems(of: Functions.page, matching: args) { items in
                    items.removeAll { $0.body == "1" || $0.body == "4" }
                }
            }
        }
        try await waitUntil { seen.values.contains(["3", "2"]) }
        #expect(messages.results.map(\.body) == ["4", "3", "2", "1"])
    }
}

@MainActor
private final class Seen {
    private(set) var values: [[String]] = []
    func record(_ value: [String]) {
        if values.last != value { values.append(value) }
    }
}
