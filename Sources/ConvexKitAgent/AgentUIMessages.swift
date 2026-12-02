import ConvexKit
import Foundation
import Observation

/// Unified live view of persisted paginated messages and live streaming
/// assistant messages for a `@convex-dev/agent` thread.
///
/// Mirrors `@convex-dev/agent/react`'s `useUIMessages`:
/// - Loads persisted messages page-by-page via ``PaginatedQuery``.
/// - Streams in-flight assistant messages via ``AgentDeltaStreams`` when
///   ``stream`` is `true`.
/// - Deduplicates and combines messages split across steps or pagination
///   boundaries in chronological order (`order`, `stepOrder`).
@MainActor
@Observable
public final class AgentUIMessages {
    /// Whether live delta streaming is currently enabled.
    ///
    /// Toggle this dynamically (for example, set to `false` when backgrounded)
    /// without restarting the underlying paginated query.
    public var stream: Bool {
        didSet {
            deltaStreams?.setEnabled(stream)
        }
    }

    /// Chronological list of persisted, streaming, and optimistic messages.
    public var results: [AgentUIMessage] {
        let persisted = paginated.results
        let streaming = stream ? (deltaStreams?.messages ?? []) : []
        return combineUIMessages(persisted + streaming)
    }

    /// Pagination status of the underlying persisted messages query.
    public var status: PaginationStatus { paginated.status }

    /// Whether the first page or an additional page is currently loading.
    public var isLoading: Bool { paginated.isLoading }

    /// Error from the underlying paginated query, if any.
    public var error: (any Error)? { paginated.error }

    /// Whether any assistant stream is currently active.
    public var isStreaming: Bool {
        stream && (deltaStreams?.isStreaming == true)
    }

    @ObservationIgnored private let paginated: PaginatedQuery<AgentUIMessage>
    @ObservationIgnored private let deltaStreams: AgentDeltaStreams?
    @ObservationIgnored private var trackingActive = true

    init<Args: Encodable & Sendable>(
        client: ConvexClient,
        query: AgentMessageQueryReference<Args>,
        args: Args,
        initialNumItems: Int,
        stream: Bool
    ) {
        self.stream = stream
        let paginated = client.paginate(query.paginated, args, initialNumItems: initialNumItems)
        self.paginated = paginated
        self.deltaStreams = try? AgentDeltaStreams(
            client: client,
            query: query,
            args: args,
            startOrder: 0,
            enabled: stream
        )
        observeStartOrder()
    }

    init(skippedPaginated: PaginatedQuery<AgentUIMessage>, stream: Bool) {
        self.stream = stream
        self.paginated = skippedPaginated
        self.deltaStreams = nil
    }

    deinit {
        trackingActive = false
    }

    var currentStreamStartOrder: Int? { deltaStreams?.currentStartOrder }

    /// Loads another page of persisted messages.
    @discardableResult
    public func loadMore(_ numItems: Int) -> Bool {
        paginated.loadMore(numItems)
    }

    /// Retries failed page subscriptions and refreshes active delta streams
    /// without affecting other cached queries on the client.
    public func retry() {
        paginated.retry()
        if stream {
            deltaStreams?.retry()
        }
    }

    private func observeStartOrder() {
        guard trackingActive else { return }
        let items = withObservationTracking {
            paginated.results
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeStartOrder()
            }
        }
        if let minOrder = items.map(\.order).min() {
            deltaStreams?.updateStartOrder(minOrder)
        }
    }
}

extension ConvexClient {
    /// Observes persisted paginated messages and live streaming messages for a
    /// `@convex-dev/agent` query.
    ///
    /// Pass `nil` for `args` to skip subscribing (stays in `.loadingFirstPage`).
    @MainActor
    public func agentMessages<Args: Encodable & Sendable>(
        _ query: AgentMessageQueryReference<Args>,
        _ args: Args?,
        initialNumItems: Int = 20,
        stream: Bool = true
    ) -> AgentUIMessages {
        guard let args else {
            return AgentUIMessages(
                skippedPaginated: paginate(query.paginated, nil as Args?, initialNumItems: 0),
                stream: stream
            )
        }
        return AgentUIMessages(
            client: self,
            query: query,
            args: args,
            initialNumItems: initialNumItems,
            stream: stream
        )
    }
}
