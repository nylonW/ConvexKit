import ConvexKit
import Foundation
import Observation

/// Manages the two-step `@convex-dev/agent` delta streaming protocol:
///
/// 1. Subscribes with `paginationOpts: { cursor: null, numItems: 0 }` and
///    `streamArgs: { kind: "list", startOrder }` (rounded down to a multiple of 10).
/// 2. Whenever active streams are reported, subscribes with
///    `streamArgs: { kind: "deltas", cursors }`, advancing per-stream cursors
///    incrementally while guarding against gaps and clearing finished streams.
@MainActor
@Observable
public final class AgentDeltaStreams {
    /// Current streaming messages built incrementally from received deltas.
    public private(set) var messages: [AgentUIMessage] = []

    /// Active stream descriptors reported by the `list` subscription.
    public private(set) var activeStreams: [AgentStreamMessage] = []

    /// Whether at least one stream is currently active.
    public var isStreaming: Bool { !activeStreams.isEmpty }

    @ObservationIgnored private let client: ConvexClient
    @ObservationIgnored private let queryName: String
    @ObservationIgnored private let baseArgs: [String: ConvexValue]
    @ObservationIgnored private let threadId: String?

    @ObservationIgnored private var isEnabled: Bool
    @ObservationIgnored private var requestedStartOrder: Int
    @ObservationIgnored private var roundedStartOrder: Int
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var deltasTask: Task<Void, Never>?
    @ObservationIgnored private var listGeneration: UInt64 = 0
    @ObservationIgnored private var deltasGeneration: UInt64 = 0
    @ObservationIgnored private var subscribedCursors: [AgentStreamCursor] = []
    @ObservationIgnored private var streamStates: [String: AgentStreamChunkState] = [:]

    var currentStartOrder: Int { roundedStartOrder }

    public init<Args: Encodable & Sendable>(
        client: ConvexClient,
        query: AgentMessageQueryReference<Args>,
        args: Args,
        startOrder: Int = 0,
        enabled: Bool = true
    ) throws {
        let encoded = try ConvexValue(encoding: args)
        guard case .object(let fields) = encoded else {
            throw ConvexClientError(message: "Agent query arguments for \(query.name) must encode to an object.")
        }
        self.client = client
        self.queryName = query.name
        self.baseArgs = fields
        if case .string(let threadId)? = fields["threadId"] {
            self.threadId = threadId
        } else {
            self.threadId = nil
        }
        self.isEnabled = enabled
        let initialRounded = Self.roundStartOrder(startOrder)
        self.requestedStartOrder = initialRounded
        self.roundedStartOrder = initialRounded
        if enabled {
            startListSubscription()
        }
    }

    deinit {
        listTask?.cancel()
        deltasTask?.cancel()
    }

    /// Enables or pauses streaming dynamically (for example, pausing when the
    /// app enters the background).
    public func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if enabled {
            startListSubscription()
        } else {
            stopAll()
        }
    }

    /// Updates the desired `startOrder` floor (rounded down to a multiple of 10
    /// for cache friendliness). The effective floor never advances past any
    /// currently active stream so in-flight replies are never dropped across
    /// multiple-of-10 boundaries.
    public func updateStartOrder(_ startOrder: Int) {
        requestedStartOrder = Self.roundStartOrder(startOrder)
        reconcileStartOrder()
    }

    /// Re-subscribes the active stream list and delta subscriptions without
    /// clearing other cached queries on the client.
    public func retry() {
        guard isEnabled else { return }
        let ref = QueryReference<[String: ConvexValue], AgentStreamQueryResponse>(queryName)
        let listArgs = makeStreamQueryArgs(.list(startOrder: roundedStartOrder))
        try? client.retry(ref, listArgs)
        if !subscribedCursors.isEmpty {
            let deltaArgs = makeStreamQueryArgs(.deltas(cursors: subscribedCursors))
            try? client.retry(ref, deltaArgs)
        }
    }

    /// Rounds `startOrder` down to the nearest multiple of 10 (clamped at 0)
    /// so stream list subscriptions stay cache-friendly across messages.
    public nonisolated static func roundStartOrder(_ startOrder: Int) -> Int {
        max(0, (startOrder / 10) * 10)
    }

    private func reconcileStartOrder() {
        let minActiveRounded = streamStates.values
            .map { Self.roundStartOrder($0.streamMessage.order) }
            .min()
        let effective = minActiveRounded.map { min(requestedStartOrder, $0) } ?? requestedStartOrder
        guard effective != roundedStartOrder else { return }
        roundedStartOrder = effective
        if isEnabled {
            startListSubscription()
        }
    }

    private func stopAll() {
        listTask?.cancel()
        listTask = nil
        listGeneration += 1
        deltasTask?.cancel()
        deltasTask = nil
        deltasGeneration += 1
        subscribedCursors = []
        activeStreams = []
        streamStates.removeAll()
        messages = []
    }

    private func startListSubscription() {
        listTask?.cancel()
        listGeneration += 1
        let generation = listGeneration
        let args = makeStreamQueryArgs(.list(startOrder: roundedStartOrder))
        let ref = QueryReference<[String: ConvexValue], AgentStreamQueryResponse>(queryName)
        let stream = client.watch(ref, args)
        listTask = Task { @MainActor [weak self] in
            for await state in stream {
                guard let self, !Task.isCancelled, self.listGeneration == generation else { return }
                if case .success(let response) = state,
                    case .list(let listMessages)? = response.streams
                {
                    self.handleStreamList(listMessages)
                }
            }
        }
    }

    private func handleStreamList(_ listMessages: [AgentStreamMessage]) {
        activeStreams = listMessages
        let activeIds = Set(listMessages.map(\.streamId))

        // Remove stale streams no longer reported by the server.
        for streamId in Array(streamStates.keys) where !activeIds.contains(streamId) {
            streamStates.removeValue(forKey: streamId)
        }

        // Add or update active streams.
        for streamMsg in listMessages {
            if var existing = streamStates[streamMsg.streamId] {
                existing.updateMetadata(streamMsg)
                streamStates[streamMsg.streamId] = existing
            } else {
                streamStates[streamMsg.streamId] = AgentStreamChunkState(
                    streamMessage: streamMsg,
                    threadId: threadId
                )
            }
        }

        rebuildMessages()
        syncDeltasSubscription()
        reconcileStartOrder()
    }

    private func syncDeltasSubscription() {
        guard isEnabled, !activeStreams.isEmpty else {
            deltasTask?.cancel()
            deltasTask = nil
            deltasGeneration += 1
            subscribedCursors = []
            return
        }

        let desiredCursors = activeStreams
            .map { stream in
                AgentStreamCursor(
                    streamId: stream.streamId,
                    cursor: streamStates[stream.streamId]?.cursor ?? 0
                )
            }
            .sorted { $0.streamId < $1.streamId }

        guard desiredCursors != subscribedCursors || deltasTask == nil else { return }
        subscribedCursors = desiredCursors

        deltasTask?.cancel()
        deltasGeneration += 1
        let generation = deltasGeneration
        let args = makeStreamQueryArgs(.deltas(cursors: desiredCursors))
        let ref = QueryReference<[String: ConvexValue], AgentStreamQueryResponse>(queryName)
        let stream = client.watch(ref, args)
        deltasTask = Task { @MainActor [weak self] in
            for await state in stream {
                guard let self, !Task.isCancelled, self.deltasGeneration == generation else { return }
                if case .success(let response) = state,
                    case .deltas(let deltas)? = response.streams
                {
                    self.handleDeltas(deltas)
                }
            }
        }
    }

    private func handleDeltas(_ deltas: [AgentStreamDelta]) {
        let grouped = Dictionary(grouping: deltas, by: \.streamId)
        var didAdvanceCursor = false
        var didMutate = false

        for (streamId, streamDeltas) in grouped {
            guard var state = streamStates[streamId] else { continue }
            let ordered = streamDeltas.sorted { $0.start < $1.start }
            let beforeCursor = state.cursor
            for delta in ordered {
                if state.applyDelta(delta) {
                    didMutate = true
                }
            }
            if state.cursor > beforeCursor {
                didAdvanceCursor = true
            }
            streamStates[streamId] = state
        }

        if didMutate {
            rebuildMessages()
        }
        if didAdvanceCursor {
            syncDeltasSubscription()
        }
    }

    private func rebuildMessages() {
        messages = streamStates.values
            .map { $0.buildMessage() }
            .sorted { lhs, rhs in
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.stepOrder < rhs.stepOrder
            }
    }

    private func makeStreamQueryArgs(_ streamArgs: AgentStreamArgs) -> [String: ConvexValue] {
        var args = baseArgs
        args["paginationOpts"] = .object([
            "numItems": .float64(0),
            "cursor": .null,
        ])
        if let encodedStreamArgs = try? ConvexValue(encoding: streamArgs) {
            args["streamArgs"] = encodedStreamArgs
        }
        return args
    }
}
