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
