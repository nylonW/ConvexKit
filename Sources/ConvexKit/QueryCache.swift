import Foundation
internal import ConvexKitBindings

/// Controls how long idle query subscriptions stay alive in memory after their
/// last observer unsubscribes.
///
/// Keeping idle subscriptions warm avoids `.loading` flashes and redundant
/// round-trips when users navigate back, switch tabs, or toggle filters.
public struct QueryCacheConfiguration: Sendable, Hashable {
    /// How long an idle subscription stays subscribed before being torn down.
    public var expiration: Duration

    /// Maximum number of idle subscriptions kept alive at once. Least-recently
    /// used idle entries are evicted first when this limit is exceeded.
    public var maxIdleEntries: Int

    public init(expiration: Duration = .seconds(300), maxIdleEntries: Int = 100) {
        self.expiration = expiration
        self.maxIdleEntries = max(0, maxIdleEntries)
    }

    /// Keeps up to 100 idle subscriptions alive for 5 minutes.
    public static let `default` = QueryCacheConfiguration(expiration: .seconds(300), maxIdleEntries: 100)

    /// Disables keeping idle subscriptions alive.
    public static let disabled = QueryCacheConfiguration(expiration: .zero, maxIdleEntries: 0)

    var isEnabled: Bool {
        expiration > .zero && maxIdleEntries > 0
    }
}

/// Identifies one query call `(name, args)` in the query cache.
struct QueryKey: Hashable, Sendable {
    let name: String
    let args: [String: ConvexValue]
}

/// Keeps one observer attached to a ``QueryCache`` entry until deallocated or
/// cancelled.
final class SubscriptionLease: Sendable {
    private let releaseAction: @Sendable () -> Void
    private let lock = NSLock()
    private nonisolated(unsafe) var released = false

    init(release: @escaping @Sendable () -> Void) {
        self.releaseAction = release
    }

    func cancel() {
        let shouldRelease = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldRelease {
            releaseAction()
        }
    }

    deinit {
        cancel()
    }
}

/// Multiplexes observers onto shared core subscriptions and keeps idle
/// subscriptions alive for ``QueryCacheConfiguration/expiration``.
final class QueryCache: @unchecked Sendable {
    private final class Entry {
        let key: QueryKey
        let subscriptionId: UInt64
        var lastState: FfiQueryState = .loading
        var observers: [UInt64: Bridge.Handler] = [:]
        var idleTimer: Task<Void, Never>?
        var idleOrder: UInt64?

        init(key: QueryKey, subscriptionId: UInt64) {
            self.key = key
            self.subscriptionId = subscriptionId
        }
    }

    private let core: any ClientTransport
    private let bridge: Bridge
    let configuration: QueryCacheConfiguration

    private let lock = NSLock()
    private var entries: [QueryKey: Entry] = [:]
    private var nextObserverID: UInt64 = 1
    private var nextIdleOrder: UInt64 = 1

    init(core: any ClientTransport, bridge: Bridge, configuration: QueryCacheConfiguration) {
        self.core = core
        self.bridge = bridge
        self.configuration = configuration
    }

    deinit {
        let entriesToStop: [Entry] = lock.withLock {
            let all = Array(entries.values)
            entries.removeAll()
            return all
        }
        for entry in entriesToStop {
            entry.idleTimer?.cancel()
            bridge.removeHandler(entry.subscriptionId)
            core.unsubscribe(subscriptionId: entry.subscriptionId)
        }
    }

    /// Attaches `handler` to the cached subscription for `(name, args)`.
    ///
    /// Returns the lease keeping the observer registered and the latest known
    /// state (`.loading` if no result has arrived yet, or the live cached state
    /// immediately on a cache hit).
    func acquire(
        name: String,
        args: [String: ConvexValue],
        ffiArgs: [String: FfiValue],
        handler: Bridge.Handler
    ) -> (lease: SubscriptionLease, initialState: FfiQueryState) {
        let key = QueryKey(name: name, args: args)

        let (observerID, initialState, newSubscriptionID): (UInt64, FfiQueryState, UInt64?) = lock.withLock {
            let observerID = nextObserverID
            nextObserverID += 1

            if let existing = entries[key] {
                existing.idleTimer?.cancel()
                existing.idleTimer = nil
                existing.idleOrder = nil
                existing.observers[observerID] = handler
                return (observerID, existing.lastState, nil)
            }

            let subscriptionID = bridge.addHandler(.fanOut { [weak self] state in
                self?.deliver(state, for: key) ?? []
            })
            let entry = Entry(key: key, subscriptionId: subscriptionID)
            entry.observers[observerID] = handler
            entries[key] = entry
            return (observerID, .loading, subscriptionID)
        }

        if let newSubscriptionID {
            core.subscribe(subscriptionId: newSubscriptionID, name: name, args: ffiArgs)
        }

        let lease = SubscriptionLease { [weak self] in
            self?.release(observerID: observerID, for: key)
        }
        return (lease, initialState)
    }

    /// Evicts all currently idle cached subscriptions immediately. Active
    /// subscriptions are unaffected.
    func clearIdleEntries() {
        let evicted: [Entry] = lock.withLock {
            var removed: [Entry] = []
            for (key, entry) in entries where entry.observers.isEmpty {
                entry.idleTimer?.cancel()
                entry.idleTimer = nil
                entries.removeValue(forKey: key)
                removed.append(entry)
            }
            return removed
        }
        for entry in evicted {
            bridge.removeHandler(entry.subscriptionId)
            core.unsubscribe(subscriptionId: entry.subscriptionId)
        }
    }

    /// Number of idle entries currently kept warm in the cache (for diagnostics & tests).
    var idleEntryCount: Int {
        lock.withLock {
            entries.values.reduce(0) { $0 + ($1.observers.isEmpty ? 1 : 0) }
        }
    }

    /// Number of total live core subscriptions currently held by the cache.
    var activeEntryCount: Int {
        lock.withLock { entries.count }
    }

    private func deliver(_ state: FfiQueryState, for key: QueryKey) -> [@MainActor @Sendable () -> Void] {
        let handlers: [Bridge.Handler] = lock.withLock {
            guard let entry = entries[key] else { return [] }
            entry.lastState = state
            return Array(entry.observers.values)
        }
        var mainActorActions: [@MainActor @Sendable () -> Void] = []
        for handler in handlers {
            switch handler {
            case .direct(let handle):
                handle(state)
            case .mainActor(let prepare):
                mainActorActions.append(prepare(state))
            case .fanOut(let fanOut):
                mainActorActions.append(contentsOf: fanOut(state))
            }
        }
        return mainActorActions
    }

    private func release(observerID: UInt64, for key: QueryKey) {
        let evicted: [Entry] = lock.withLock {
            guard let entry = entries[key] else { return [] }
            entry.observers.removeValue(forKey: observerID)
            guard entry.observers.isEmpty else { return [] }

            if !configuration.isEnabled {
                entries.removeValue(forKey: key)
                return [entry]
            }

            let order = nextIdleOrder
            nextIdleOrder += 1
            entry.idleOrder = order
            let expiration = configuration.expiration
            entry.idleTimer = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: expiration)
                guard !Task.isCancelled else { return }
                self?.evictIfStillIdle(key: key, expectedOrder: order)
            }

            return evictExcessIdleLocked()
        }

        for entry in evicted {
            entry.idleTimer?.cancel()
            bridge.removeHandler(entry.subscriptionId)
            core.unsubscribe(subscriptionId: entry.subscriptionId)
        }
    }

    private func evictIfStillIdle(key: QueryKey, expectedOrder: UInt64) {
        let evicted: Entry? = lock.withLock {
            guard let entry = entries[key], entry.observers.isEmpty, entry.idleOrder == expectedOrder else {
                return nil
            }
            entry.idleTimer = nil
            entries.removeValue(forKey: key)
            return entry
        }
        if let evicted {
            bridge.removeHandler(evicted.subscriptionId)
            core.unsubscribe(subscriptionId: evicted.subscriptionId)
        }
    }

    private func evictExcessIdleLocked() -> [Entry] {
        let idle = entries.values.filter { $0.observers.isEmpty }
        let excess = idle.count - configuration.maxIdleEntries
        guard excess > 0 else { return [] }
        let oldest = idle.sorted { ($0.idleOrder ?? 0) < ($1.idleOrder ?? 0) }.prefix(excess)
        var removed: [Entry] = []
        for entry in oldest {
            entries.removeValue(forKey: entry.key)
            removed.append(entry)
        }
        return removed
    }
}
