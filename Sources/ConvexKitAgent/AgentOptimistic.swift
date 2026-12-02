import ConvexKit
import Foundation

extension OptimisticLocalStore {
    /// Optimistically inserts a `pending` user message into all loaded
    /// paginated message queries for `threadId` (skipping `streamArgs`
    /// subscriptions).
    ///
    /// Computes `maxOrder + 1` across every matching paginated page for
    /// `threadId`, then calls `insertAtTop` with
    /// `argsToMatch: ["threadId": .string(threadId), "streamArgs": nil]`
    /// (plus any `extraArgsToMatch` supplied).
    ///
    /// Mirrors `@convex-dev/agent/react`'s `optimisticallySendMessage`.
    @discardableResult
    public func optimisticallySendMessage<Args>(
        to query: AgentMessageQueryReference<Args>,
        threadId: String,
        prompt: String,
        parts: [AgentMessagePart]? = nil,
        extraArgsToMatch: [String: ConvexValue?] = [:],
        id: String = "optimistic-\(UUID().uuidString)"
    ) throws -> AgentUIMessage {
        var matchArgs = extraArgsToMatch
        matchArgs["threadId"] = .string(threadId)
        matchArgs["streamArgs"] = .some(nil)

        let pages = try paginatedPages(of: query.paginated, argsToMatch: matchArgs)
        let maxOrder = pages.flatMap { $0 }.map(\.order).max() ?? -1
        let nextOrder = maxOrder + 1

        let messageParts = parts ?? [.text(.init(text: prompt))]
        let pending = AgentUIMessage(
            id: id,
            key: "\(threadId)-\(nextOrder)-0",
            order: nextOrder,
            stepOrder: 0,
            status: .pending,
            role: .user,
            text: prompt,
            parts: messageParts,
            _creationTime: Date()
        )
        try insertAtTop(of: query.paginated, argsToMatch: matchArgs, pending)
        return pending
    }
}
