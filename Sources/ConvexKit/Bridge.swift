import Foundation
internal import ConvexKitBindings

/// Receives what the Rust core reports and hands it to the Swift code that
/// asked for it.
///
/// The core calls in on its own threads. Stream subscriptions are fed right
/// there. Subscriptions that live on the main actor are fed from one task on
/// the main actor, a whole batch of updates at a time, so the UI never shows
/// some queries updated and others not.
final class Bridge: FfiQueryListener, FfiConnectionListener, @unchecked Sendable {
    /// What to do with a new state of one subscription.
    enum Handler {
        /// Called on a thread of the core.
        case direct(@Sendable (FfiQueryState) -> Void)
        /// Called on a thread of the core to do the decoding. What it returns
        /// runs on the main actor.
        case mainActor(@Sendable (FfiQueryState) -> @MainActor @Sendable () -> Void)
    }

    private typealias MainActorBatch = [@MainActor @Sendable () -> Void]

    private let lock = NSLock()
    private var handlers: [UInt64: Handler] = [:]
    private var nextSubscriptionID: UInt64 = 1
    private var connected = false
    private var connectionListeners: [UInt64: AsyncStream<ConnectionState>.Continuation] = [:]
    private var nextListenerID: UInt64 = 1
    private let mainActorBatches: AsyncStream<MainActorBatch>.Continuation

    init() {
        let (batches, continuation) = AsyncStream<MainActorBatch>.makeStream()
        mainActorBatches = continuation
        Task { @MainActor in
            for await batch in batches {
                for apply in batch {
                    apply()
                }
            }
        }
    }

    deinit {
        mainActorBatches.finish()
        for listener in connectionListeners.values {
            listener.finish()
        }
    }

    // MARK: Queries

    /// Registers `handler` and returns the ID to subscribe under.
    func addHandler(_ handler: Handler) -> UInt64 {
        lock.withLock {
            let id = nextSubscriptionID
            nextSubscriptionID += 1
            handlers[id] = handler
            return id
        }
    }

    func removeHandler(_ id: UInt64) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    func onUpdate(updates: [FfiQueryUpdate]) {
        let pairs = lock.withLock {
            updates.compactMap { update in handlers[update.subscriptionId].map { ($0, update.state) } }
        }
        var batch: MainActorBatch = []
        for (handler, state) in pairs {
            switch handler {
            case .direct(let handle): handle(state)
            case .mainActor(let prepare): batch.append(prepare(state))
            }
        }
        if !batch.isEmpty {
            mainActorBatches.yield(batch)
        }
    }

    // MARK: Connection

    var connectionState: ConnectionState {
        lock.withLock { connected ? .connected : .connecting }
    }

    func onStateChange(connected: Bool) {
        let listeners = lock.withLock {
            self.connected = connected
            return Array(connectionListeners.values)
        }
        for listener in listeners {
            listener.yield(connected ? .connected : .connecting)
        }
    }

    func connectionStates() -> AsyncStream<ConnectionState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = lock.withLock {
                let id = nextListenerID
                nextListenerID += 1
                connectionListeners[id] = continuation
                continuation.yield(connected ? .connected : .connecting)
                return id
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.connectionListeners.removeValue(forKey: id) }
            }
        }
    }
}

/// Keeps one query subscribed. The subscription ends when this goes away.
final class SubscriptionToken: Sendable {
    private let id: UInt64
    private let bridge: Bridge
    private let core: FfiClient

    init(core: FfiClient, bridge: Bridge, name: String, args: [String: FfiValue], handler: Bridge.Handler) {
        self.core = core
        self.bridge = bridge
        id = bridge.addHandler(handler)
        core.subscribe(subscriptionId: id, name: name, args: args)
    }

    deinit {
        bridge.removeHandler(id)
        core.unsubscribe(subscriptionId: id)
    }
}

/// Decodes the state of a query into the type its reference promises.
func decodeState<Output: Decodable>(_ state: FfiQueryState, as type: Output.Type) -> QueryState<Output> {
    switch state {
    case .loading:
        return .loading
    case .value(let value):
        do {
            return .success(try ConvexDecoder().decode(type, from: ConvexValue(value)))
        } catch {
            return .failure(error)
        }
    case .failed(let error):
        return .failure(error.error)
    }
}

/// Reports a problem the caller can't be told about by throwing.
func warn(_ message: String) {
    FileHandle.standardError.write(Data("[ConvexKit] \(message)\n".utf8))
}
