import ConvexKit
import Foundation
import Observation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct ObservedQueryTests {
    let client: ConvexClient
    let channel = Backend.channel()
    var args: ChannelArgs { ChannelArgs(channel: channel) }

    init() throws {
        client = try Backend.client()
    }

    @Test func itLoadsAndThenFollowsTheResult() async throws {
        let messages = client.observe(Functions.list, args)
        #expect(messages.isLoading)
        #expect(messages.value == nil)

        try await waitUntil { messages.value != nil }
        #expect(messages.value == [])
        #expect(!messages.isLoading)

        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
        try await waitUntil { messages.value?.count == 1 }
        #expect(messages.value?.first?.body == "hello")
    }

    @Test func itTellsObserversAboutChanges() async throws {
        let count = client.observe(Functions.count, args)
        try await waitUntil { count.value == 0 }

        let changed = Flag()
        withObservationTracking {
            _ = count.value
        } onChange: {
            changed.set()
        }
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
        try await waitUntil { changed.isSet }
        try await waitUntil { count.value == 1 }
    }

    @Test func aSkippedQueryStaysLoading() async throws {
        let skipped = client.observe(Functions.count, nil as ChannelArgs?)
        try await Task.sleep(for: .milliseconds(200))
        #expect(skipped.isLoading)
        #expect(skipped.value == nil)
        #expect(skipped.error == nil)
    }

    @Test func aFailedQueryHasAnError() async throws {
        let missing = client.observe(QueryReference<ChannelArgs, Int>("messages:doesNotExist"), args)
        try await waitUntil { missing.error != nil }
        #expect(missing.error is ConvexFunctionError)
        #expect(missing.value == nil)
        #expect(!missing.isLoading)
    }

    @Test func itStopsFollowingWhenCancelled() async throws {
        let count = client.observe(Functions.count, args)
        try await waitUntil { count.value == 0 }
        count.cancel()
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(count.value == 0)
    }

    @Test func aChangeOnItsWayWhenItIsCancelledIsDropped() async throws {
        let count = client.observe(Functions.count, args)
        // Fed on a thread of the core, so it shows what has arrived while
        // the main actor is busy.
        let arrived = Recorder(client.subscribe(Functions.count, args))
        try await waitUntil { count.value == 0 }
        try await arrived.wait { $0 == 0 }

        let client = client
        let channel = channel
        let mutation = Task.detached {
            try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
        }
        // The main actor stays busy until the new count has arrived and is
        // waiting for it. Then the query is cancelled, before the main actor
        // gets to apply the change.
        block { arrived.elements.last == 1 }
        count.cancel()
        _ = try await mutation.value
        #expect(count.value == 0)
    }

    @Test func aMutationReturnsOnceObservedQueriesHaveChanged() async throws {
        let count = client.observe(Functions.count, args)
        try await waitUntil { count.value == 0 }
        let changed = Latch()
        withObservationTracking {
            _ = count.value
        } onChange: {
            changed.set()
        }

        let client = client
        let channel = channel
        let mutation = Task.detached {
            try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
            return changed.isSet
        }
        // The main actor can't apply the change for a while, long after the
        // server has answered. The mutation has to wait for it.
        let start = ContinuousClock.now
        block { ContinuousClock.now - start > .milliseconds(300) }
        #expect(try await mutation.value)
        #expect(count.value == 1)
    }

    /// Two queries that always agree on the server must agree in the UI too,
    /// whenever the main actor gets to look at them.
    @Test func queriesChangeTogether() async throws {
        let messages = client.observe(Functions.list, args)
        let count = client.observe(Functions.count, args)
        try await waitUntil { messages.value != nil && count.value != nil }

        let checker = AgreementChecker(messages: messages, count: count)
        checker.check()

        let args = args
        for index in 0..<20 {
            // The update changes both queries, like the mutation does.
            try await client.mutation(Functions.send, SendArgs(channel: channel, body: "\(index)")) { store in
                guard var messages = try store.getQuery(Functions.list, args),
                    let count = try store.getQuery(Functions.count, args)
                else { return }
                messages.append(.placeholder(channel: args.channel, body: "\(index)"))
                try store.setQuery(Functions.list, args, messages)
                try store.setQuery(Functions.count, args, count + 1)
            }
        }
        try await waitUntil { count.value == 20 && messages.value?.count == 20 }
        #expect(checker.disagreements == 0)
        // Both the updates and the server results were observed.
        #expect(checker.observations > 20)
    }
}

@MainActor
private final class Flag {
    private(set) var isSet = false
    nonisolated init() {}
    nonisolated func set() { Task { @MainActor in isSet = true } }
}

/// Keeps the calling thread busy until `condition` holds, for ten seconds at
/// most. Unlike `waitUntil`, it doesn't let anything else run on the actor.
private func block(until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(10)
    while !condition(), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.001)
    }
}

/// A flag that can be set and read from any thread.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Looks at two queries every time either changes, and counts how often the
/// number of messages and the count disagree.
@MainActor
private final class AgreementChecker {
    let messages: ObservedQuery<[Message]>
    let count: ObservedQuery<Int>
    private(set) var observations = 0
    private(set) var disagreements = 0

    init(messages: ObservedQuery<[Message]>, count: ObservedQuery<Int>) {
        self.messages = messages
        self.count = count
    }

    func check() {
        observations += 1
        if messages.value?.count != count.value { disagreements += 1 }
        withObservationTracking {
            _ = messages.value
            _ = count.value
        } onChange: {
            // Called just before a change. Look again once the main actor is
            // done with what it's doing.
            Task { @MainActor in self.check() }
        }
    }
}
