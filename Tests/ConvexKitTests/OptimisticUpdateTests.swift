import ConvexKit
import Foundation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
struct OptimisticUpdateTests {
    let client: ConvexClient
    let channel = Backend.channel()
    var args: ChannelArgs { ChannelArgs(channel: channel) }

    init() throws {
        client = try Backend.client()
    }

    /// An update that adds a made-up message to the list.
    func appendPlaceholder(_ body: String) -> @Sendable (OptimisticLocalStore) throws -> Void {
        { [args] store in
            guard var messages = try store.getQuery(Functions.list, args) else { return }
            messages.append(.placeholder(channel: args.channel, body: body))
            try store.setQuery(Functions.list, args, messages)
        }
    }

    @Test func theUpdateShowsUntilTheServerResultReplacesIt() async throws {
        let results = Recorder(client.subscribe(Functions.list, args))
        try await results.wait { $0.isEmpty }

        let id = try await client.mutation(
            Functions.send, SendArgs(channel: channel, body: "hello"), optimisticUpdate: appendPlaceholder("hello"))

        // First the made-up message, then the real one in its place. The list
        // was never empty in between, and never held both.
        let seen = try await results.wait { $0.first?._id == id }
        #expect(seen.map { $0.map(\._id) } == [[], [Id("placeholder")], [id]])
    }

    @Test func theUpdateIsUndoneWhenTheMutationFails() async throws {
        let results = Recorder(client.subscribe(Functions.list, args))
        try await results.wait { $0.isEmpty }

        await #expect(throws: ConvexError.self) {
            try await client.mutation(
                Functions.sendForbidden, SendArgs(channel: channel, body: "hello"),
                optimisticUpdate: appendPlaceholder("hello"))
        }
        let seen = try await results.wait(forCount: 3)
        #expect(seen.map { $0.map(\.body) } == [[], ["hello"], []])
    }

    @Test func updatesOfSeveralMutationsStack() async throws {
        let results = Recorder(client.subscribe(Functions.list, args))
        try await results.wait { $0.isEmpty }

        let client = client
        let channel = channel
        let first = appendPlaceholder("first")
        let failing = Task {
            try await client.mutation(
                Functions.sendForbidden, SendArgs(channel: channel, body: "first"), optimisticUpdate: first)
        }
        // The second mutation is requested once the first one's update shows,
        // and while the first is still in flight or already failed.
        try await results.wait { $0.map(\.body) == ["first"] }
        let id = try await client.mutation(
            Functions.send, SendArgs(channel: channel, body: "second"), optimisticUpdate: appendPlaceholder("second"))
        _ = await failing.result

        try await results.wait { $0.map(\._id) == [id] }
        // The first mutation was requested first, so its update comes first,
        // and it goes away alone when that mutation fails.
        let seen = results.elements.map { $0.map { $0._id == id ? "sent" : $0.body } }
        // Depending on whether the first mutation had failed by the time the
        // second was requested, both updates showed together or they didn't.
        let together: [[String]] = [[], ["first"], ["first", "second"], ["second"], ["sent"]]
        let apart: [[String]] = [[], ["first"], [], ["second"], ["sent"]]
        #expect(seen == together || seen == apart)
    }

    @Test func theUpdateCanChangeEverySubscriptionOfAQuery() async throws {
        let other = ChannelArgs(channel: Backend.channel())
        let here = Recorder(client.subscribe(Functions.count, args))
        let there = Recorder(client.subscribe(Functions.count, other))
        try await here.wait { $0 == 0 }
        try await there.wait { $0 == 0 }

        let args = args
        let update: @Sendable (OptimisticLocalStore) throws -> Void = { store in
            let counts = try store.getAllQueries(Functions.count)
            guard Set(counts.map(\.args)) == [args, other] else { return }
            for (args, count) in counts {
                try store.setQuery(Functions.count, args, (count ?? 0) + 100)
            }
        }
        await #expect(throws: ConvexError.self) {
            try await client.mutation(
                Functions.sendForbidden, SendArgs(channel: args.channel, body: "x"), optimisticUpdate: update)
        }
        let hereSeen = try await here.wait(forCount: 3)
        let thereSeen = try await there.wait(forCount: 3)
        #expect(hereSeen == [0, 100, 0])
        #expect(thereSeen == [0, 100, 0])
    }

    @Test func theUpdateShowsInAQuerySubscribedToLater() async throws {
        let client = client
        let args = args
        // Nothing is subscribed to the list while the mutation is requested.
        let mutation = Task {
            try await client.mutation(Functions.sendForbidden, SendArgs(channel: args.channel, body: "x")) { store in
                try store.setQuery(Functions.list, args, [.placeholder(channel: args.channel, body: "made up")])
            }
        }
        _ = await mutation.result
        // The mutation has failed by now, so the update is gone again.
        let results = Recorder(client.subscribe(Functions.list, args))
        try await results.wait { $0.isEmpty }
        #expect(results.elements.count == 1)
    }

    @Test func anUpdateThatThrowsIsSkipped() async throws {
        struct Failure: Error {}
        let results = Recorder(client.subscribe(Functions.count, args))
        try await results.wait { $0 == 0 }
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "x")) { _ in throw Failure() }
        try await results.wait { $0 == 1 }
        #expect(results.elements == [0, 1])
    }

    @Test func anUpdateThatThrowsLeavesNoChanges() async throws {
        struct Failure: Error {}
        let results = Recorder(client.subscribe(Functions.count, args))
        try await results.wait { $0 == 0 }
        let args = args
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "x")) { store in
            try store.setQuery(Functions.count, args, 500)
            throw Failure()
        }
        try await results.wait { $0 == 1 }
        #expect(results.elements == [0, 1])
    }

    @Test func theStoreDoesNothingAfterTheUpdateReturns() async throws {
        let escaped = Escaped()
        let results = Recorder(client.subscribe(Functions.count, args))
        try await results.wait { $0 == 0 }
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "x")) { store in
            escaped.store = store
        }
        let store = try #require(escaped.store)
        #expect(try store.getQuery(Functions.count, args) == nil)
        try store.setQuery(Functions.count, args, 500)
        #expect(try store.getAllQueries(Functions.count).isEmpty)
        try await results.wait { $0 == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(results.elements == [0, 1])
    }

    @Test func updatesShowWhileOffline() async throws {
        // Nothing listens on this port, so the client never connects.
        let client = try ConvexClient(deploymentURL: "http://127.0.0.1:9")
        let states = Recorder(client.watch(Functions.list, args))
        try await states.wait { $0.isLoading }

        let args = args
        // The mutation can't complete, so nothing waits for it.
        _ = Task {
            try await client.mutation(Functions.send, SendArgs(channel: args.channel, body: "offline")) { store in
                try store.setQuery(Functions.list, args, [.placeholder(channel: args.channel, body: "offline")])
            }
        }
        try await states.wait { $0.value?.map(\.body) == ["offline"] }
        #expect(client.connectionState == .connecting)
    }
}

private final class Escaped: @unchecked Sendable {
    var store: OptimisticLocalStore?
}
