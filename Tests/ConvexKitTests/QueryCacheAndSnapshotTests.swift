@testable import ConvexKit
import Foundation
import Observation
import Testing

// MARK: - DiskSnapshotStore Unit Tests (offline)

@Suite
struct SnapshotStoreTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("convexkit-snapshots-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func diskStoreSavesLoadsAndPersistsAcrossInstances() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store1 = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let value: ConvexValue = [
            "count": 42,
            "big": .int64(.max - 7),
            "inf": .float64(.infinity),
            "bytes": .bytes(Data([1, 2, 3, 255])),
            "text": "hello 🌍",
            "empty": nil,
        ]
        let key = SnapshotCodec.snapshotKey(namespace: "user-1", name: "messages:list", args: ["channel": "general"])
        let encoded = try #require(SnapshotCodec.encode(value))
        store1.save(encoded, forKey: key)
        store1.flush()

        let store2 = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let loadedData = try #require(store2.load(forKey: key))
        let decoded = try #require(SnapshotCodec.decode(loadedData))
        #expect(decoded == value)
    }

    @Test func diskStoreEvictsLeastRecentlyUsedEntries() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DiskSnapshotStore(directory: dir, maxEntries: 2, writeDebounce: .zero)
        store.save(Data("one".utf8), forKey: "ns::a")
        store.save(Data("two".utf8), forKey: "ns::b")
        // Touch "a" so "b" becomes least recently used.
        #expect(store.load(forKey: "ns::a") == Data("one".utf8))
        store.save(Data("three".utf8), forKey: "ns::c")
        store.flush()

        let reloaded = DiskSnapshotStore(directory: dir, maxEntries: 2, writeDebounce: .zero)
        #expect(reloaded.load(forKey: "ns::a") == Data("one".utf8))
        #expect(reloaded.load(forKey: "ns::b") == nil)
        #expect(reloaded.load(forKey: "ns::c") == Data("three".utf8))
    }

    @Test func diskStoreIsolatesAndClearsByNamespace() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        store.save(Data("alice".utf8), forKey: "alice::k1")
        store.save(Data("bob".utf8), forKey: "bob::k1")
        store.flush()

        store.removeAll(inNamespace: "alice")
        store.flush()

        let reloaded = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        #expect(reloaded.load(forKey: "alice::k1") == nil)
        #expect(reloaded.load(forKey: "bob::k1") == Data("bob".utf8))
    }

    @Test func snapshotKeyIsCanonicalRegardlessOfDictionaryOrder() {
        let k1 = SnapshotCodec.snapshotKey(namespace: "ns", name: "fn", args: ["a": 1, "b": "x"])
        let k2 = SnapshotCodec.snapshotKey(namespace: "ns", name: "fn", args: ["b": "x", "a": 1])
        let k3 = SnapshotCodec.snapshotKey(namespace: "other", name: "fn", args: ["a": 1, "b": "x"])
        #expect(k1 == k2)
        #expect(k1 != k3)
    }
}

// MARK: - Query Retry & Failed Cache Eviction Unit Tests (offline)

@Suite
@MainActor
struct QueryRetryUnitTests {
    private struct KeyArgs: Codable, Hashable, Sendable {
        var key: String
    }

    private struct PageArgs: Codable, Hashable, Sendable {
        var key: String
        var paginationOpts: PaginationOpts

        struct PaginationOpts: Codable, Hashable, Sendable {
            var cursor: String?
            var numItems: Int
            var id: Int?
        }
    }

    private struct PageResponse: Codable, Sendable {
        var page: [String]
        var isDone: Bool
        var continueCursor: String
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func next() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }

        var value: Int { lock.withLock { count } }
    }

    @Test func failedQueryIsEvictedOnReleaseAndNeverReplaysCachedError() async throws {
        let mock = MockConvexBackend()
        let healthy = QueryReference<KeyArgs, String>("test:healthy")
        let flaky = QueryReference<KeyArgs, String>("test:flaky")
        try mock.setQuery(healthy, KeyArgs(key: "keep"), value: "warm")

        let attempts = AtomicCounter()
        mock.setQueryHandler(flaky) { _ in
            if attempts.next() == 1 {
                throw ConvexFunctionError(message: "transient failure")
            }
            return "recovered"
        }

        let client = ConvexClient(
            mock: mock,
            queryCache: QueryCacheConfiguration(expiration: .seconds(60), maxIdleEntries: 10)
        )

        // Warm up an unrelated healthy query and let it go idle.
        let warm = client.observe(healthy, KeyArgs(key: "keep"))
        try await waitUntil { warm.value == "warm" }
        warm.cancel()
        #expect(client.queryCache.idleEntryCount == 1)

        // Subscribe to flaky query -> fails on attempt 1 -> drop observer.
        let firstAttempt = client.observe(flaky, KeyArgs(key: "target"))
        try await waitUntil { firstAttempt.error != nil }
        firstAttempt.cancel()

        // Failed entry was evicted immediately; healthy idle entry stays intact.
        #expect(client.queryCache.idleEntryCount == 1)
        #expect(attempts.value == 1)

        // Re-subscribing asks the backend again (attempt 2) instead of replaying cached failure.
        let secondAttempt = client.observe(flaky, KeyArgs(key: "target"))
        try await waitUntil { secondAttempt.value == "recovered" }
        #expect(secondAttempt.error == nil)
        #expect(attempts.value == 2)

        // Unrelated healthy query is still an instant warm cache hit.
        let warmAgain = client.observe(healthy, KeyArgs(key: "keep"))
        #expect(!warmAgain.isLoading)
        #expect(warmAgain.value == "warm")
    }

    @Test func observedRetryAndClientRetryRecoverActiveQueryWithoutEvictingOtherIdleEntries() async throws {
        let mock = MockConvexBackend()
        let healthy = QueryReference<KeyArgs, String>("test:healthy")
        let flaky = QueryReference<KeyArgs, String>("test:flaky")
        try mock.setQuery(healthy, KeyArgs(key: "keep"), value: "warm")

        let attempts = AtomicCounter()
        mock.setQueryHandler(flaky) { _ in
            let n = attempts.next()
            if n == 1 {
                throw ConvexFunctionError(message: "first attempt failed")
            }
            return "attempt-\(n)"
        }

        let client = ConvexClient(
            mock: mock,
            queryCache: QueryCacheConfiguration(expiration: .seconds(60), maxIdleEntries: 10)
        )

        // Warm up healthy idle entry.
        let warm = client.observe(healthy, KeyArgs(key: "keep"))
        try await waitUntil { warm.value == "warm" }
        warm.cancel()
        #expect(client.queryCache.idleEntryCount == 1)

        // Active observer hits initial failure.
        let observed = client.observe(flaky, KeyArgs(key: "target"))
        try await waitUntil { observed.error != nil }
        #expect(observed.value == nil)

        // 1. ObservedQuery.retry() tears down & re-subscribes ONLY this query.
        observed.retry()
        #expect(observed.isLoading)
        #expect(observed.error == nil)
        try await waitUntil { observed.value == "attempt-2" }
        #expect(observed.error == nil)
        #expect(client.queryCache.idleEntryCount == 1)

        // 2. ConvexClient.retry(_:_:) also refreshes active observers cleanly.
        try client.retry(flaky, KeyArgs(key: "target"))
        try await waitUntil { observed.value == "attempt-3" }
        #expect(client.queryCache.idleEntryCount == 1)

        // Unrelated idle entry stayed warm throughout!
        let warmAgain = client.observe(healthy, KeyArgs(key: "keep"))
        #expect(!warmAgain.isLoading)
        #expect(warmAgain.value == "warm")
    }

    @Test func clientRetryEvictsOnlyTargetedIdleEntry() async throws {
        let mock = MockConvexBackend()
        let ref = QueryReference<KeyArgs, Int>("test:counter")
        let aCalls = AtomicCounter()
        let bCalls = AtomicCounter()
        mock.setQueryHandler(ref) { args in
            if args.key == "a" { return aCalls.next() }
            return bCalls.next()
        }

        let client = ConvexClient(
            mock: mock,
            queryCache: QueryCacheConfiguration(expiration: .seconds(60), maxIdleEntries: 10)
        )

        let qa = client.observe(ref, KeyArgs(key: "a"))
        let qb = client.observe(ref, KeyArgs(key: "b"))
        try await waitUntil { qa.value == 1 && qb.value == 1 }
        qa.cancel()
        qb.cancel()
        #expect(client.queryCache.idleEntryCount == 2)

        // Retry only "a": evicts "a", keeps "b" warm.
        try client.retry(ref, KeyArgs(key: "a"))
        #expect(client.queryCache.idleEntryCount == 1)

        let qbAgain = client.observe(ref, KeyArgs(key: "b"))
        #expect(!qbAgain.isLoading)
        #expect(qbAgain.value == 1)
        #expect(bCalls.value == 1)

        let qaAgain = client.observe(ref, KeyArgs(key: "a"))
        try await waitUntil { qaAgain.value == 2 }
        #expect(aCalls.value == 2)
    }

    @Test func paginatedQueryRetryRecoversFailedSecondPageWithoutLosingFirstPage() async throws {
        let mock = MockConvexBackend()
        let rawPageRef = QueryReference<PageArgs, PageResponse>("test:paged")
        let pageRef = PaginatedQueryReference<KeyArgs, String>("test:paged")

        let page2Attempts = AtomicCounter()
        mock.setQueryHandler(rawPageRef) { args in
            if args.paginationOpts.cursor == nil {
                return PageResponse(page: ["p0-a", "p0-b"], isDone: false, continueCursor: "c1")
            }
            if page2Attempts.next() == 1 {
                throw ConvexFunctionError(message: "page 2 failed")
            }
            return PageResponse(page: ["p1-a", "p1-b"], isDone: true, continueCursor: "")
        }

        let client = ConvexClient(mock: mock)
        let paged = client.paginate(pageRef, KeyArgs(key: "feed"), initialNumItems: 2)
        try await waitUntil { paged.status == .canLoadMore && paged.results == ["p0-a", "p0-b"] }

        #expect(paged.loadMore(2))
        try await waitUntil { paged.error != nil }
        #expect(paged.results == ["p0-a", "p0-b"])

        paged.retry()
        #expect(paged.error == nil)
        try await waitUntil { paged.status == .exhausted && paged.results == ["p0-a", "p0-b", "p1-a", "p1-b"] }
        #expect(paged.error == nil)
        #expect(page2Attempts.value == 2)
    }
}

// MARK: - Query Cache, keepPrevious & Cold-Start Persistence (Integration)

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct QueryCacheIntegrationTests {
    @Test func keepAlivePreventsLoadingFlashAndStaysLiveWhileIdle() async throws {
        let url = try #require(Backend.url)
        let client = try ConvexClient(
            deploymentURL: url,
            queryCache: QueryCacheConfiguration(expiration: .seconds(10), maxIdleEntries: 10)
        )
        let channel = Backend.channel()
        let args = ChannelArgs(channel: channel)

        // First observer loads count == 0, then drops.
        do {
            let first = client.observe(Functions.count, args)
            try await waitUntil { first.value == 0 }
            first.cancel()
        }
        #expect(client.queryCache.idleEntryCount == 1)

        // Mutation happens while no observer is attached, yet the idle
        // keep-alive subscription continues tracking live updates!
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "while-idle"))

        // Re-subscribing immediately returns the live value on frame 1 with
        // zero `.loading` flash!
        let second = client.observe(Functions.count, args)
        #expect(!second.isLoading)
        #expect(!second.isStale)
        #expect(second.value == 1)
        #expect(client.queryCache.idleEntryCount == 0)
    }

    @Test func idleCacheEvictsLruBeyondMaxIdleEntries() async throws {
        let url = try #require(Backend.url)
        let client = try ConvexClient(
            deploymentURL: url,
            queryCache: QueryCacheConfiguration(expiration: .seconds(60), maxIdleEntries: 2)
        )
        let ch1 = ChannelArgs(channel: Backend.channel())
        let ch2 = ChannelArgs(channel: Backend.channel())
        let ch3 = ChannelArgs(channel: Backend.channel())

        let q1 = client.observe(Functions.count, ch1)
        let q2 = client.observe(Functions.count, ch2)
        let q3 = client.observe(Functions.count, ch3)
        try await waitUntil { q1.value == 0 && q2.value == 0 && q3.value == 0 }

        q1.cancel()
        q2.cancel()
        #expect(client.queryCache.idleEntryCount == 2)

        // Releasing q3 evicts the oldest idle entry (ch1).
        q3.cancel()
        #expect(client.queryCache.idleEntryCount == 2)

        // ch1 was evicted -> starts loading; ch2 & ch3 are still warm!
        let check1 = client.observe(Functions.count, ch1)
        let check2 = client.observe(Functions.count, ch2)
        let check3 = client.observe(Functions.count, ch3)
        #expect(check1.isLoading)
        #expect(check2.value == 0 && !check2.isLoading)
        #expect(check3.value == 0 && !check3.isLoading)
    }

    @Test func idleCacheExpiresAfterWindowAndClearsExplicitly() async throws {
        let url = try #require(Backend.url)
        let client = try ConvexClient(
            deploymentURL: url,
            queryCache: QueryCacheConfiguration(expiration: .milliseconds(120), maxIdleEntries: 10)
        )
        let args = ChannelArgs(channel: Backend.channel())
        let q = client.observe(Functions.count, args)
        try await waitUntil { q.value == 0 }
        q.cancel()
        #expect(client.queryCache.idleEntryCount == 1)

        try await waitUntil { client.queryCache.idleEntryCount == 0 }
        let again = client.observe(Functions.count, args)
        #expect(again.isLoading)

        try await waitUntil { again.value == 0 }
        again.cancel()
        #expect(client.queryCache.idleEntryCount == 1)
        client.clearQueryCache()
        #expect(client.queryCache.idleEntryCount == 0)
    }

    @Test func keepPreviousRetainsOldValueWhileSwitchingArguments() async throws {
        let url = try #require(Backend.url)
        let client = try ConvexClient(deploymentURL: url, queryCache: .disabled)
        let chA = Backend.channel()
        let chB = Backend.channel()

        try await client.mutation(Functions.send, SendArgs(channel: chA, body: "a1"))
        try await client.mutation(Functions.send, SendArgs(channel: chB, body: "b1"))
        try await client.mutation(Functions.send, SendArgs(channel: chB, body: "b2"))

        let observed = client.observe(Functions.count, ChannelArgs(channel: chA))
        try await waitUntil { observed.value == 1 }
        #expect(!observed.isStale)

        // Switch to chB with keepPrevious: true — retains 1 while loading.
        observed.update(Functions.count, ChannelArgs(channel: chB), keepPrevious: true)
        #expect(observed.isLoading)
        #expect(observed.isStale)
        #expect(observed.value == 1)
        #expect(observed.previousValue == 1)

        // Once chB loads, value becomes 2 and isStale clears.
        try await waitUntil { !observed.isLoading && observed.value == 2 }
        #expect(!observed.isStale)
        #expect(observed.previousValue == nil)
    }

    @Test func coldStartSnapshotRendersImmediatelyAndLiveDataWins() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("convexkit-coldstart-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = try #require(Backend.url)
        let channel = Backend.channel()
        let args = ChannelArgs(channel: channel)

        // Session 1: fetch live value = 1 and flush snapshot to disk.
        let store1 = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let client1 = try ConvexClient(
            deploymentURL: url,
            queryCache: .disabled,
            snapshotStore: store1,
            snapshotNamespace: "account-1"
        )
        try await client1.mutation(Functions.send, SendArgs(channel: channel, body: "first"))
        let q1 = client1.observe(Functions.count, args, persist: true)
        try await waitUntil { q1.value == 1 }
        q1.cancel()
        store1.flush()

        // Write a second message while app is "closed".
        try await client1.mutation(Functions.send, SendArgs(channel: channel, body: "second"))

        // Session 2 (cold offline client): immediately renders snapshot == 1 on frame 1!
        let store2 = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let offlineClient = try ConvexClient(
            deploymentURL: "http://127.0.0.1:9",
            queryCache: .disabled,
            snapshotStore: store2,
            snapshotNamespace: "account-1"
        )
        let coldQuery = offlineClient.observe(Functions.count, args, persist: true)
        #expect(coldQuery.value == 1)
        #expect(coldQuery.isStale)
        #expect(coldQuery.isLoading)

        // Different account namespace never sees account-1's snapshot.
        let otherAccount = try ConvexClient(
            deploymentURL: "http://127.0.0.1:9",
            queryCache: .disabled,
            snapshotStore: store2,
            snapshotNamespace: "account-2"
        )
        let otherQuery = otherAccount.observe(Functions.count, args, persist: true)
        #expect(otherQuery.value == nil)
        #expect(!otherQuery.isStale)

        // Session 3 (live client): starts with snapshot == 1, then live server value == 2 wins and refreshes disk.
        let liveClient = try ConvexClient(
            deploymentURL: url,
            queryCache: .disabled,
            snapshotStore: store2,
            snapshotNamespace: "account-1"
        )
        let liveQuery = liveClient.observe(Functions.count, args, persist: true)
        #expect(liveQuery.value == 1)
        #expect(liveQuery.isStale)
        try await waitUntil { !liveQuery.isLoading && liveQuery.value == 2 }
        #expect(!liveQuery.isStale)
        store2.flush()

        // Confirm snapshot was refreshed to 2 on disk.
        let store3 = DiskSnapshotStore(directory: dir, writeDebounce: .zero)
        let verifyOffline = try ConvexClient(
            deploymentURL: "http://127.0.0.1:9",
            queryCache: .disabled,
            snapshotStore: store3,
            snapshotNamespace: "account-1"
        )
        let refreshed = verifyOffline.observe(Functions.count, args, persist: true)
        #expect(refreshed.value == 2)
    }

    @Test func failedQueryIsNotCachedIdleAndRetryWorksAgainstBackend() async throws {
        let url = try #require(Backend.url)
        let client = try ConvexClient(
            deploymentURL: url,
            queryCache: QueryCacheConfiguration(expiration: .seconds(30), maxIdleEntries: 10)
        )

        let healthyArgs = ChannelArgs(channel: Backend.channel())
        let emptyChannel = Backend.channel()
        let emptyArgs = ChannelArgs(channel: emptyChannel)
        let failIfEmpty = QueryReference<ChannelArgs, Int>("messages:failIfEmpty")

        // Warm up an unrelated healthy query and release it into the idle cache.
        let warm = client.observe(Functions.count, healthyArgs)
        try await waitUntil { warm.value == 0 }
        warm.cancel()
        #expect(client.queryCache.idleEntryCount == 1)

        // Subscribe to a query that fails, then release it: it must NOT stay in the idle cache.
        let failed = client.observe(failIfEmpty, emptyArgs)
        try await waitUntil { failed.error is ConvexError }
        failed.cancel()
        #expect(client.queryCache.idleEntryCount == 1)

        // Mutate backend so failIfEmpty will now succeed, then re-subscribe.
        try await client.mutation(Functions.send, SendArgs(channel: emptyChannel, body: "now-valid"))
        let recovered = client.observe(failIfEmpty, emptyArgs)
        try await waitUntil { recovered.value == 1 }
        #expect(recovered.error == nil)

        // Active retry re-subscribes cleanly and leaves unrelated healthy idle entry intact.
        try client.retry(failIfEmpty, emptyArgs)
        try await waitUntil { recovered.value == 1 && !recovered.isLoading }
        #expect(client.queryCache.idleEntryCount == 1)

        let warmHit = client.observe(Functions.count, healthyArgs)
        #expect(!warmHit.isLoading)
        #expect(warmHit.value == 0)

        // PaginatedQuery.retry() also recovers cleanly from an initial page failure.
        let pagedChannel = Backend.channel()
        let failIfEmptyPage = PaginatedQueryReference<ChannelArgs, Message>("messages:failIfEmptyPage")
        let paged = client.paginate(failIfEmptyPage, ChannelArgs(channel: pagedChannel), initialNumItems: 5)
        try await waitUntil { paged.error is ConvexError }

        try await client.mutation(Functions.send, SendArgs(channel: pagedChannel, body: "page-item"))
        paged.retry()
        try await waitUntil { paged.status == .exhausted && paged.results.map(\.body) == ["page-item"] }
        #expect(paged.error == nil)
    }
}

// MARK: - Priority 2: Partial Argument Matching & Extra Sibling Page Fields

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct OptimisticPartialMatchTests {
    struct StreamPageArgs: Codable, Hashable, Sendable {
        var channel: String
        var author: String?
        var streamArgs: StreamKind?

        struct StreamKind: Codable, Hashable, Sendable {
            var kind: String
        }
    }

    struct RawStreamPageResult: Decodable, Sendable {
        var page: [Message]
        var isDone: Bool
        var continueCursor: String
        var streams: StreamsInfo

        struct StreamsInfo: Decodable, Hashable, Sendable {
            var kind: String
            var tag: String
        }
    }

    @Test func argsToMatchFiltersSubsetAndNilKeysWhilePreservingSiblingFields() async throws {
        let client = try Backend.client()
        let channel = Backend.channel()
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "initial", author: "ada"))

        let pageRef = PaginatedQueryReference<StreamPageArgs, Message>("messages:pageWithStreams")

        // 1. Paginated query with streamArgs == nil and author == nil
        let mainList = client.paginate(pageRef, StreamPageArgs(channel: channel), initialNumItems: 5)
        // 2. Paginated query with streamArgs == nil and author == "ada" (extra arg not in argsToMatch)
        let adaList = client.paginate(pageRef, StreamPageArgs(channel: channel, author: "ada"), initialNumItems: 5)
        // 3. Paginated query WITH streamArgs set (must be EXCLUDED by "streamArgs": nil)
        let streamList = client.paginate(
            pageRef,
            StreamPageArgs(channel: channel, streamArgs: .init(kind: "list")),
            initialNumItems: 5
        )
        // 4. Raw query subscription to the exact same page to verify sibling `streams` field survives optimistic update!
        struct RawArgs: Encodable, Sendable {
            var channel: String
            var paginationOpts: PaginationOpts
            struct PaginationOpts: Encodable, Sendable {
                var numItems: Int
                var cursor: ConvexNull = ConvexNull()
            }
        }
        let rawPageRef = QueryReference<RawArgs, RawStreamPageResult>("messages:pageWithStreams")
        let rawObserved = client.observe(rawPageRef, RawArgs(channel: channel, paginationOpts: .init(numItems: 5)))

        try await waitUntil {
            mainList.status == .exhausted
                && adaList.status == .exhausted
                && streamList.status == .exhausted
                && rawObserved.value != nil
        }

        let matchedPageCount = MatchedCountBox()

        let seen = ObservationCapture {
            (
                main: mainList.results.map(\.body),
                ada: adaList.results.map(\.body),
                stream: streamList.results.map(\.body),
                rawTag: rawObserved.value?.streams.tag,
                rawBodies: rawObserved.value?.page.map(\.body) ?? []
            )
        }
        defer { seen.stop() }

        await #expect(throws: ConvexError.self) {
            try await client.mutation(Functions.sendForbidden, SendArgs(channel: channel, body: "x")) { store in
                let pages = try store.paginatedPages(
                    of: pageRef,
                    argsToMatch: ["channel": .string(channel), "streamArgs": nil]
                )
                // mainList + adaList + rawObserved (3 queries without streamArgs), NOT streamList!
                matchedPageCount.set(pages.count)
                try store.insertAtTop(
                    of: pageRef,
                    argsToMatch: ["channel": .string(channel), "streamArgs": nil],
                    .placeholder(channel: channel, body: "optimistic")
                )
            }
        }

        try await waitUntil {
            seen.snapshots.contains { $0.main == ["optimistic", "initial"] }
        }
        let hit = try #require(seen.snapshots.first { $0.main == ["optimistic", "initial"] })

        #expect(matchedPageCount.value == 3)
        // Both mainList and adaList matched subset `channel == channel && streamArgs == nil`.
        #expect(hit.main == ["optimistic", "initial"])
        #expect(hit.ada == ["optimistic", "initial"])
        // streamList had `streamArgs` set, so it was skipped!
        #expect(hit.stream == ["initial"])
        // Sibling field `streams.tag` was preserved on the optimistically updated page!
        #expect(hit.rawBodies == ["optimistic", "initial"])
        #expect(hit.rawTag == "preserved-sibling")
    }
}

private final class MatchedCountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func set(_ value: Int) { lock.withLock { count = value } }
}

@MainActor
private final class ObservationCapture<Snapshot: Sendable> {
    private(set) var snapshots: [Snapshot] = []
    private var active = true
    private let read: @MainActor () -> Snapshot

    init(_ read: @escaping @MainActor () -> Snapshot) {
        self.read = read
        track()
    }

    func stop() { active = false }

    private func track() {
        guard active else { return }
        let snapshot = withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.track()
            }
        }
        snapshots.append(snapshot)
    }
}
