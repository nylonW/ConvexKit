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
        /// Called on a thread of the core for a shared cached subscription.
        /// Runs direct observers immediately and returns all main-actor updates
        /// so they stay in the same atomic batch.
        case fanOut(@Sendable (FfiQueryState) -> [@MainActor @Sendable () -> Void])
    }

    private typealias MainActorBatch = [@MainActor @Sendable () -> Void]

    private let lock = NSLock()
    private var handlers: [UInt64: Handler] = [:]
    private var nextSubscriptionID: UInt64 = 1
    private var connected = false
    private var connectionRetries = 0
    private var hasEverConnected = false
    private var isPaused = false
    private var inflightRequests = 0
    private var connectionListeners: [UInt64: AsyncStream<ConnectionState>.Continuation] = [:]
    private var connectionDetailListeners: [UInt64: AsyncStream<ConnectionDetails>.Continuation] = [:]
    private var nextListenerID: UInt64 = 1
    private let mainActorBatches: AsyncStream<MainActorBatch>.Continuation
    private let mainActorBacklog = Backlog()

    /// Counts the batches the main actor hasn't applied yet.
    private final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var isEmpty: Bool { lock.withLock { count == 0 } }
        func add() { lock.withLock { count += 1 } }
        func remove() { lock.withLock { count -= 1 } }
    }

    init() {
        let (batches, continuation) = AsyncStream<MainActorBatch>.makeStream()
        mainActorBatches = continuation
        Task { @MainActor [mainActorBacklog] in
            for await batch in batches {
                for apply in batch {
                    apply()
                }
                mainActorBacklog.remove()
            }
        }
    }

    deinit {
        mainActorBatches.finish()
        for listener in connectionListeners.values {
            listener.finish()
        }
        for listener in connectionDetailListeners.values {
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
            case .fanOut(let fanOut): batch.append(contentsOf: fanOut(state))
            }
        }
        if !batch.isEmpty {
            yieldToMainActor(batch)
        }
    }

    func enqueueMainActor(_ batch: [@MainActor @Sendable () -> Void]) {
        guard !batch.isEmpty else { return }
        yieldToMainActor(batch)
    }

    private func yieldToMainActor(_ batch: MainActorBatch) {
        mainActorBacklog.add()
        mainActorBatches.yield(batch)
    }

    /// Waits until the main actor has applied every update the core has
    /// reported so far.
    ///
    /// Returns right away when there's nothing left to apply, as in a
    /// program that has no subscriptions on the main actor, where the main
    /// actor may not be running at all.
    func mainActorCaughtUp() async {
        guard !mainActorBacklog.isEmpty else { return }
        // Batches are applied in order, so this one runs after all of those.
        await withCheckedContinuation { continuation in
            yieldToMainActor([{ continuation.resume() }])
        }
    }

    // MARK: Connection

    var connectionState: ConnectionState {
        lock.withLock { connected ? .connected : .connecting }
    }

    var connectionDetails: ConnectionDetails {
        lock.withLock { currentDetailsLocked() }
    }

    var isPausedState: Bool {
        lock.withLock { isPaused }
    }

    func onStateChange(status: FfiConnectionStatus) {
        let (stateListeners, detailListeners, state, details): (
            [AsyncStream<ConnectionState>.Continuation],
            [AsyncStream<ConnectionDetails>.Continuation],
            ConnectionState,
            ConnectionDetails
        ) = lock.withLock {
            let stateChanged = (self.connected != status.isWebsocketConnected)
            self.connected = status.isWebsocketConnected
            self.connectionRetries = Int(status.connectionRetries)
            self.hasEverConnected = status.hasEverConnected
            self.isPaused = status.isPaused
            let newState: ConnectionState = self.connected ? .connected : .connecting
            let newDetails = currentDetailsLocked()
            return (
                stateChanged ? Array(connectionListeners.values) : [],
                Array(connectionDetailListeners.values),
                newState,
                newDetails
            )
        }
        for listener in stateListeners {
            listener.yield(state)
        }
        for listener in detailListeners {
            listener.yield(details)
        }
    }

    func beginInflightRequest() {
        let (detailListeners, details): ([AsyncStream<ConnectionDetails>.Continuation], ConnectionDetails?) =
            lock.withLock {
                let wasInflight = inflightRequests > 0
                inflightRequests += 1
                guard !wasInflight else { return ([], nil) }
                return (Array(connectionDetailListeners.values), currentDetailsLocked())
            }
        if let details {
            for listener in detailListeners {
                listener.yield(details)
            }
        }
    }

    func endInflightRequest() {
        let (detailListeners, details): ([AsyncStream<ConnectionDetails>.Continuation], ConnectionDetails?) =
            lock.withLock {
                inflightRequests = max(0, inflightRequests - 1)
                guard inflightRequests == 0 else { return ([], nil) }
                return (Array(connectionDetailListeners.values), currentDetailsLocked())
            }
        if let details {
            for listener in detailListeners {
                listener.yield(details)
            }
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

    func connectionDetailsStream() -> AsyncStream<ConnectionDetails> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = lock.withLock {
                let id = nextListenerID
                nextListenerID += 1
                connectionDetailListeners[id] = continuation
                continuation.yield(currentDetailsLocked())
                return id
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.connectionDetailListeners.removeValue(forKey: id) }
            }
        }
    }

    private func currentDetailsLocked() -> ConnectionDetails {
        ConnectionDetails(
            isWebSocketConnected: connected,
            hasInflightRequests: inflightRequests > 0,
            connectionRetries: connectionRetries,
            hasEverConnected: hasEverConnected,
            isPaused: isPaused
        )
    }
}

/// Keeps one query subscribed. The subscription ends when this goes away.
final class SubscriptionToken: Sendable {
    private let id: UInt64
    private let bridge: Bridge
    private let core: any ClientTransport

    init(core: any ClientTransport, bridge: Bridge, name: String, args: [String: FfiValue], handler: Bridge.Handler) {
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
