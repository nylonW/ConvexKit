import ConvexKit
import Foundation

/// Incremental state machine reducing `@convex-dev/agent` / AI SDK UI message
/// chunks into an ``AgentUIMessage``.
public struct AgentStreamChunkState: Sendable {
    public private(set) var streamMessage: AgentStreamMessage
    public let threadId: String?
    public private(set) var parts: [AgentMessagePart] = []
    public private(set) var status: AgentMessageStatus
    public private(set) var cursor: Int = 0
    public let createdAt: Date

    private var activeTextIndices: [String: Int] = [:]
    private var activeReasoningIndices: [String: Int] = [:]
    private var activeToolIndices: [String: Int] = [:]
    private var toolInputBuffers: [String: String] = [:]

    public init(streamMessage: AgentStreamMessage, threadId: String? = nil, createdAt: Date = Date()) {
        self.streamMessage = streamMessage
        self.threadId = threadId ?? streamMessage.threadId
        self.status = streamMessage.status.messageStatus
        self.createdAt = createdAt
    }

    /// Updates stream metadata (such as status transitions from the stream list).
    public mutating func updateMetadata(_ message: AgentStreamMessage) {
        self.streamMessage = message
        if message.status.messageStatus.priority > status.priority {
            status = message.status.messageStatus
        }
    }

    /// Applies an ``AgentStreamDelta`` if it extends the current cursor without
    /// introducing a gap. Returns `true` if any new chunks were applied.
    @discardableResult
    public mutating func applyDelta(_ delta: AgentStreamDelta) -> Bool {
        guard delta.streamId == streamMessage.streamId else { return false }
        // Guard against cursor gaps: wait for the missing delta range first.
        guard delta.start <= cursor else { return false }
        // Already fully consumed.
        guard delta.end > cursor else { return false }

        let skip = cursor - delta.start
        let remaining: [ConvexValue]
        if skip == 0 {
            remaining = delta.parts
        } else if skip < delta.parts.count {
            remaining = Array(delta.parts[skip...])
        } else {
            remaining = []
        }

        applyUIMessageChunksIncremental(remaining)
        cursor = delta.end
        return true
    }

    /// Incrementally reduces UI message chunks into `parts` and `status`.
    public mutating func applyUIMessageChunksIncremental(_ chunks: [ConvexValue]) {
        for chunk in chunks {
            switch chunk {
            case .string(let text):
                appendTextDelta(id: "__default__", delta: text)
            case .object(let fields):
                applyObjectChunk(fields)
            default:
                continue
            }
        }
    }

    /// Materializes the current accumulated stream state as an ``AgentUIMessage``.
    public func buildMessage() -> AgentUIMessage {
        let resolvedThreadId = threadId ?? streamMessage.threadId
        let key =
            if let resolvedThreadId {
                "\(resolvedThreadId)-\(streamMessage.order)-\(streamMessage.stepOrder)"
            } else {
                "\(streamMessage.order)-\(streamMessage.stepOrder)"
            }
        return AgentUIMessage(
            id: "stream:\(streamMessage.streamId)",
            key: key,
            order: streamMessage.order,
            stepOrder: streamMessage.stepOrder,
            status: status,
            role: .assistant,
            parts: parts,
            agentName: streamMessage.agentName,
            _creationTime: createdAt
        )
    }

    private mutating func applyObjectChunk(_ fields: [String: ConvexValue]) {
        guard case .string(let type)? = fields["type"] else { return }

        switch type {
        case "text-start":
            let id = stringField("id", in: fields) ?? "__default__"
            let index = parts.count
            parts.append(.text(.init(text: "", state: "streaming")))
            activeTextIndices[id] = index

        case "text-delta":
            let id = stringField("id", in: fields) ?? "__default__"
            let delta =
                stringField("delta", in: fields)
                ?? stringField("textDelta", in: fields)
                ?? stringField("text", in: fields)
                ?? ""
            appendTextDelta(id: id, delta: delta)

        case "text-end":
            let id = stringField("id", in: fields) ?? "__default__"
            if let index = activeTextIndices[id], case .text(var part) = parts[index] {
                part.state = "done"
                parts[index] = .text(part)
            }
            activeTextIndices.removeValue(forKey: id)

        case "reasoning-start":
            let id = stringField("id", in: fields) ?? "__default__"
            let index = parts.count
            parts.append(.reasoning(.init(text: "", state: "streaming")))
            activeReasoningIndices[id] = index

        case "reasoning-delta":
            let id = stringField("id", in: fields) ?? "__default__"
            let delta =
                stringField("delta", in: fields)
                ?? stringField("reasoningDelta", in: fields)
                ?? stringField("text", in: fields)
                ?? ""
            appendReasoningDelta(id: id, delta: delta)

        case "reasoning-end":
            let id = stringField("id", in: fields) ?? "__default__"
            if let index = activeReasoningIndices[id], case .reasoning(var part) = parts[index] {
                part.state = "done"
                parts[index] = .reasoning(part)
            }
            activeReasoningIndices.removeValue(forKey: id)

        case "tool-input-start":
            let toolCallId = stringField("toolCallId", in: fields) ?? UUID().uuidString
            let toolName = stringField("toolName", in: fields) ?? "unknown"
            let isDynamic = boolField("dynamic", in: fields) ?? false
            let index = parts.count
            parts.append(
                .tool(
                    .init(
                        toolName: toolName,
                        toolCallId: toolCallId,
                        state: .inputStreaming,
                        isDynamic: isDynamic
                    )
                )
            )
            activeToolIndices[toolCallId] = index
            toolInputBuffers[toolCallId] = ""

        case "tool-input-delta":
            guard let toolCallId = stringField("toolCallId", in: fields) else { return }
            let delta =
                stringField("inputTextDelta", in: fields)
                ?? stringField("delta", in: fields)
                ?? ""
            let accumulated = (toolInputBuffers[toolCallId] ?? "") + delta
            toolInputBuffers[toolCallId] = accumulated
            if let index = activeToolIndices[toolCallId], case .tool(var part) = parts[index] {
                if let parsed = try? JSONDecoder().decode(ConvexValue.self, from: Data(accumulated.utf8)) {
                    part.input = parsed
                } else {
                    part.input = .string(accumulated)
                }
                parts[index] = .tool(part)
            }

        case "tool-input-available":
            let toolCallId = stringField("toolCallId", in: fields) ?? UUID().uuidString
            let toolName = stringField("toolName", in: fields) ?? "unknown"
            let isDynamic = boolField("dynamic", in: fields) ?? false
            let input = fields["input"]
            if let index = activeToolIndices[toolCallId], case .tool(var part) = parts[index] {
                part.state = .inputAvailable
                part.input = input
                parts[index] = .tool(part)
            } else {
                let index = parts.count
                parts.append(
                    .tool(
                        .init(
                            toolName: toolName,
                            toolCallId: toolCallId,
                            state: .inputAvailable,
                            input: input,
                            isDynamic: isDynamic
                        )
                    )
                )
                activeToolIndices[toolCallId] = index
            }
            toolInputBuffers.removeValue(forKey: toolCallId)

        case "tool-output-available":
            guard let toolCallId = stringField("toolCallId", in: fields) else { return }
            let output = fields["output"]
            if let index = activeToolIndices[toolCallId], case .tool(var part) = parts[index] {
                part.state = .outputAvailable
                part.output = output
                parts[index] = .tool(part)
            } else {
                let toolName = stringField("toolName", in: fields) ?? "unknown"
                let isDynamic = boolField("dynamic", in: fields) ?? false
                let index = parts.count
                parts.append(
                    .tool(
                        .init(
                            toolName: toolName,
                            toolCallId: toolCallId,
                            state: .outputAvailable,
                            output: output,
                            isDynamic: isDynamic
                        )
                    )
                )
                activeToolIndices[toolCallId] = index
            }

        case "tool-output-error":
            guard let toolCallId = stringField("toolCallId", in: fields) else { return }
            let errorText = stringField("errorText", in: fields) ?? "Tool execution failed"
            if let index = activeToolIndices[toolCallId], case .tool(var part) = parts[index] {
                part.state = .outputError
                part.errorText = errorText
                parts[index] = .tool(part)
            } else {
                let toolName = stringField("toolName", in: fields) ?? "unknown"
                let isDynamic = boolField("dynamic", in: fields) ?? false
                let index = parts.count
                parts.append(
                    .tool(
                        .init(
                            toolName: toolName,
                            toolCallId: toolCallId,
                            state: .outputError,
                            errorText: errorText,
                            isDynamic: isDynamic
                        )
                    )
                )
                activeToolIndices[toolCallId] = index
            }

        case "file":
            if let mediaType = stringField("mediaType", in: fields),
                let url = stringField("url", in: fields)
            {
                parts.append(
                    .file(
                        .init(
                            mediaType: mediaType,
                            url: url,
                            filename: stringField("filename", in: fields)
                        )
                    )
                )
            }

        case "source-url":
            if let sourceId = stringField("sourceId", in: fields),
                let url = stringField("url", in: fields)
            {
                parts.append(
                    .sourceURL(
                        .init(
                            sourceId: sourceId,
                            url: url,
                            title: stringField("title", in: fields)
                        )
                    )
                )
            }

        case "source-document":
            if let sourceId = stringField("sourceId", in: fields),
                let mediaType = stringField("mediaType", in: fields),
                let title = stringField("title", in: fields)
            {
                parts.append(
                    .sourceDocument(
                        .init(
                            sourceId: sourceId,
                            mediaType: mediaType,
                            title: title,
                            filename: stringField("filename", in: fields)
                        )
                    )
                )
            }

        case "start-step":
            parts.append(.stepStart)

        case "finish":
            if status != .failed {
                status = .success
            }

        case "error":
            status = .failed

        default:
            break
        }
    }

    private mutating func appendTextDelta(id: String, delta: String) {
        if let index = activeTextIndices[id], case .text(var part) = parts[index] {
            part.text += delta
            parts[index] = .text(part)
        } else {
            let index = parts.count
            parts.append(.text(.init(text: delta, state: "streaming")))
            activeTextIndices[id] = index
        }
    }

    private mutating func appendReasoningDelta(id: String, delta: String) {
        if let index = activeReasoningIndices[id], case .reasoning(var part) = parts[index] {
            part.text += delta
            parts[index] = .reasoning(part)
        } else {
            let index = parts.count
            parts.append(.reasoning(.init(text: delta, state: "streaming")))
            activeReasoningIndices[id] = index
        }
    }

    private func stringField(_ key: String, in fields: [String: ConvexValue]) -> String? {
        if case .string(let value)? = fields[key] { value } else { nil }
    }

    private func boolField(_ key: String, in fields: [String: ConvexValue]) -> Bool? {
        if case .bool(let value)? = fields[key] { value } else { nil }
    }
}

/// Deduplicates messages by `(order, stepOrder)` (preferring finalized over
/// streaming over pending) and combines multi-step assistant messages sharing
/// the same `order` (including across pagination boundaries): their parts in
/// order, with one part for each tool call, the text of all of them, and the
/// newest step's status.
///
/// Matches `@convex-dev/agent/react`'s `combineUIMessages`.
public func combineUIMessages(_ messages: [AgentUIMessage]) -> [AgentUIMessage] {
    struct StepKey: Hashable {
        let order: Int
        let stepOrder: Int
    }

    // 1. Deduplicate by (order, stepOrder), preferring higher status priority.
    var byStep: [StepKey: AgentUIMessage] = [:]
    for message in messages {
        let key = StepKey(order: message.order, stepOrder: message.stepOrder)
        if let existing = byStep[key] {
            if shouldReplace(existing: existing, candidate: message) {
                byStep[key] = message
            }
        } else {
            byStep[key] = message
        }
    }

    // 2. Sort chronologically by (order, stepOrder).
    let sorted = byStep.values.sorted { lhs, rhs in
        if lhs.order != rhs.order { return lhs.order < rhs.order }
        return lhs.stepOrder < rhs.stepOrder
    }

    // 3. Re-combine assistant messages sharing the same `order` (multi-step or
    //    split across pagination page boundaries).
    var combined: [AgentUIMessage] = []
    for message in sorted {
        if var last = combined.last,
            last.order == message.order,
            last.role == .assistant,
            message.role == .assistant
        {
            // As in JS: the parts one after the other, except that a tool
            // call already there is updated (and moved to the end) rather
            // than shown twice, as when its call and result were split.
            var mergedParts = last.parts
            for part in message.parts {
                guard case .tool(let tool) = part,
                    let index = mergedParts.firstIndex(where: { $0.toolCallId == tool.toolCallId }),
                    case .tool(let previous) = mergedParts.remove(at: index)
                else {
                    mergedParts.append(part)
                    continue
                }
                mergedParts.append(.tool(previous.merged(with: tool)))
            }

            let mergedText: String
            if !mergedParts.isEmpty {
                mergedText = AgentUIMessage.joinText(from: mergedParts)
            } else {
                // Messages made without parts (JS always has them).
                mergedText = [last.text, message.text].filter { !$0.isEmpty }.joined(separator: " ")
            }

            last.stepOrder = max(last.stepOrder, message.stepOrder)
            last.parts = mergedParts
            last.text = mergedText
            // The newer step's status and agent, as in JS
            // (`...pick(message, ["status", "metadata", "agentName"])`): a
            // step that failed and was retried is a success.
            last.status = message.status
            last.agentName = message.agentName ?? last.agentName
            combined[combined.count - 1] = last
        } else {
            combined.append(message)
        }
    }
    return combined
}

extension AgentMessagePart {
    fileprivate var toolCallId: String? {
        if case .tool(let tool) = self { tool.toolCallId } else { nil }
    }
}

extension AgentMessagePart.ToolPart {
    /// `newer`, with what it doesn't have taken from this part (JS
    /// `mergeParts`: the newer part's defined fields over the older's).
    fileprivate func merged(with newer: Self) -> Self {
        var merged = newer
        merged.input = newer.input ?? input
        merged.output = newer.output ?? output
        merged.errorText = newer.errorText ?? errorText
        return merged
    }
}

private func shouldReplace(existing: AgentUIMessage, candidate: AgentUIMessage) -> Bool {
    if candidate.status.priority != existing.status.priority {
        return candidate.status.priority > existing.status.priority
    }
    if candidate.parts.count != existing.parts.count {
        return candidate.parts.count > existing.parts.count
    }
    return candidate.text.count >= existing.text.count
}
