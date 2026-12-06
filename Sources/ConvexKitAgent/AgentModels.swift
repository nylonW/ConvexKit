import ConvexKit
import Foundation

/// A typed reference to an agent message query that supports both
/// `paginationOpts` and `streamArgs` (matching `@convex-dev/agent`).
public struct AgentMessageQueryReference<Args: Encodable & Sendable>: Sendable, Hashable {
    /// The function's name, like `"chat:listMessages"`.
    public let name: String

    public init(_ name: String) {
        self.name = name
    }

    /// The underlying paginated query reference for reading persisted message pages.
    public var paginated: PaginatedQueryReference<Args, AgentUIMessage> {
        PaginatedQueryReference(name)
    }
}

/// Cursor tracking how many delta parts have already been consumed for a stream.
public struct AgentStreamCursor: Codable, Hashable, Sendable {
    public var streamId: String
    public var cursor: Int

    public init(streamId: String, cursor: Int) {
        self.streamId = streamId
        self.cursor = cursor
    }
}

/// Wire argument passed as `streamArgs` to `@convex-dev/agent` message queries.
public enum AgentStreamArgs: Codable, Hashable, Sendable {
    /// Lists active streams at or after `startOrder`.
    case list(startOrder: Int)
    /// Fetches incremental deltas for each stream starting at its cursor.
    case deltas(cursors: [AgentStreamCursor])

    private enum CodingKeys: String, CodingKey {
        case kind, startOrder, cursors
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "list":
            self = .list(startOrder: try container.decode(Int.self, forKey: .startOrder))
        case "deltas":
            self = .deltas(cursors: try container.decode([AgentStreamCursor].self, forKey: .cursors))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown AgentStreamArgs kind \"\(kind)\"."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .list(let startOrder):
            try container.encode("list", forKey: .kind)
            try container.encode(startOrder, forKey: .startOrder)
        case .deltas(let cursors):
            try container.encode("deltas", forKey: .kind)
            try container.encode(cursors, forKey: .cursors)
        }
    }
}

/// Role of a message in an agent thread.
public enum AgentMessageRole: RawRepresentable, Codable, Hashable, Sendable {
    case user
    case assistant
    case system
    case tool
    case other(String)

    public var rawValue: String {
        switch self {
        case .user: "user"
        case .assistant: "assistant"
        case .system: "system"
        case .tool: "tool"
        case .other(let raw): raw
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "user": self = .user
        case "assistant": self = .assistant
        case "system": self = .system
        case "tool": self = .tool
        default: self = .other(rawValue)
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Delivery / lifecycle status of an ``AgentUIMessage``. A stream has an
/// ``AgentStreamStatus``, mapped to this by ``AgentStreamStatus/messageStatus``.
public enum AgentMessageStatus: String, Codable, Hashable, Sendable {
    case pending
    case streaming
    case success
    case failed

    /// Precedence used when deduplicating persisted, streaming, and optimistic messages.
    var priority: Int {
        switch self {
        case .pending: 0
        case .streaming: 1
        case .success, .failed: 2
        }
    }
}

/// Status of a stream in `@convex-dev/agent` (`vStreamMessage.status`).
///
/// `syncStreams` lists only `streaming` streams unless it's asked for more
/// with `includeStatuses`. A status this version doesn't know decodes as
/// ``other(_:)``.
public enum AgentStreamStatus: RawRepresentable, Codable, Hashable, Sendable {
    case streaming
    case finished
    case aborted
    case other(String)

    public var rawValue: String {
        switch self {
        case .streaming: "streaming"
        case .finished: "finished"
        case .aborted: "aborted"
        case .other(let raw): raw
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "streaming": self = .streaming
        case "finished": self = .finished
        case "aborted": self = .aborted
        default: self = .other(rawValue)
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The status of the message the stream makes, as
    /// `@convex-dev/agent`'s `statusFromStreamStatus` maps it.
    public var messageStatus: AgentMessageStatus {
        switch self {
        case .streaming: .streaming
        case .finished: .success
        case .aborted: .failed
        case .other: .pending
        }
    }
}

/// One structured part of an ``AgentUIMessage``.
public enum AgentMessagePart: Codable, Hashable, Sendable {
    public struct TextPart: Codable, Hashable, Sendable {
        public var text: String
        public var state: String?

        public init(text: String, state: String? = nil) {
            self.text = text
            self.state = state
        }
    }

    public struct ReasoningPart: Codable, Hashable, Sendable {
        public var text: String
        public var state: String?

        public init(text: String, state: String? = nil) {
            self.text = text
            self.state = state
        }
    }

    public struct FilePart: Codable, Hashable, Sendable {
        public var mediaType: String
        public var url: String
        public var filename: String?

        public init(mediaType: String, url: String, filename: String? = nil) {
            self.mediaType = mediaType
            self.url = url
            self.filename = filename
        }
    }

    public struct SourceURLPart: Codable, Hashable, Sendable {
        public var sourceId: String
        public var url: String
        public var title: String?

        public init(sourceId: String, url: String, title: String? = nil) {
            self.sourceId = sourceId
            self.url = url
            self.title = title
        }
    }

    public struct SourceDocumentPart: Codable, Hashable, Sendable {
        public var sourceId: String
        public var mediaType: String
        public var title: String
        public var filename: String?

        public init(sourceId: String, mediaType: String, title: String, filename: String? = nil) {
            self.sourceId = sourceId
            self.mediaType = mediaType
            self.title = title
            self.filename = filename
        }
    }

    /// The state of a tool call, as the AI SDK's `ToolUIPart` has it. A
    /// state this version doesn't know decodes as ``other(_:)``, so a newer
    /// server's messages still load.
    public enum ToolState: RawRepresentable, Codable, Hashable, Sendable {
        case inputStreaming
        case inputAvailable
        case approvalRequested
        case approvalResponded
        case outputAvailable
        case outputError
        case outputDenied
        case other(String)

        public var rawValue: String {
            switch self {
            case .inputStreaming: "input-streaming"
            case .inputAvailable: "input-available"
            case .approvalRequested: "approval-requested"
            case .approvalResponded: "approval-responded"
            case .outputAvailable: "output-available"
            case .outputError: "output-error"
            case .outputDenied: "output-denied"
            case .other(let raw): raw
            }
        }

        public init(rawValue: String) {
            switch rawValue {
            case "input-streaming": self = .inputStreaming
            case "input-available": self = .inputAvailable
            case "approval-requested": self = .approvalRequested
            case "approval-responded": self = .approvalResponded
            case "output-available": self = .outputAvailable
            case "output-error": self = .outputError
            case "output-denied": self = .outputDenied
            default: self = .other(rawValue)
            }
        }

        public init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public struct ToolPart: Codable, Hashable, Sendable {
        public var toolName: String
        public var toolCallId: String
        public var state: ToolState
        public var input: ConvexValue?
        public var output: ConvexValue?
        public var errorText: String?
        public var isDynamic: Bool

        public init(
            toolName: String,
            toolCallId: String,
            state: ToolState,
            input: ConvexValue? = nil,
            output: ConvexValue? = nil,
            errorText: String? = nil,
            isDynamic: Bool = false
        ) {
            self.toolName = toolName
            self.toolCallId = toolCallId
            self.state = state
            self.input = input
            self.output = output
            self.errorText = errorText
            self.isDynamic = isDynamic
        }
    }

    case text(TextPart)
    case reasoning(ReasoningPart)
    case file(FilePart)
    case sourceURL(SourceURLPart)
    case sourceDocument(SourceDocumentPart)
    case tool(ToolPart)
    case stepStart
    case unknown(type: String, payload: [String: ConvexValue])

    private enum CodingKeys: String, CodingKey {
        case type, text, state, mediaType, url, filename, sourceId, title
        case toolName, toolCallId, input, output, errorText
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(
                TextPart(
                    text: try container.decodeIfPresent(String.self, forKey: .text) ?? "",
                    state: try container.decodeIfPresent(String.self, forKey: .state)
                )
            )
        case "reasoning":
            self = .reasoning(
                ReasoningPart(
                    text: try container.decodeIfPresent(String.self, forKey: .text) ?? "",
                    state: try container.decodeIfPresent(String.self, forKey: .state)
                )
            )
        case "file":
            self = .file(
                FilePart(
                    mediaType: try container.decode(String.self, forKey: .mediaType),
                    url: try container.decode(String.self, forKey: .url),
                    filename: try container.decodeIfPresent(String.self, forKey: .filename)
                )
            )
        case "source-url":
            self = .sourceURL(
                SourceURLPart(
                    sourceId: try container.decode(String.self, forKey: .sourceId),
                    url: try container.decode(String.self, forKey: .url),
                    title: try container.decodeIfPresent(String.self, forKey: .title)
                )
            )
        case "source-document":
            self = .sourceDocument(
                SourceDocumentPart(
                    sourceId: try container.decode(String.self, forKey: .sourceId),
                    mediaType: try container.decode(String.self, forKey: .mediaType),
                    title: try container.decode(String.self, forKey: .title),
                    filename: try container.decodeIfPresent(String.self, forKey: .filename)
                )
            )
        case "step-start":
            self = .stepStart
        case "dynamic-tool":
            self = .tool(
                ToolPart(
                    toolName: try container.decode(String.self, forKey: .toolName),
                    toolCallId: try container.decode(String.self, forKey: .toolCallId),
                    state: try container.decode(ToolState.self, forKey: .state),
                    input: try container.decodeIfPresent(ConvexValue.self, forKey: .input),
                    output: try container.decodeIfPresent(ConvexValue.self, forKey: .output),
                    errorText: try container.decodeIfPresent(String.self, forKey: .errorText),
                    isDynamic: true
                )
            )
        default:
            if type.hasPrefix("tool-") {
                let derivedName = String(type.dropFirst("tool-".count))
                self = .tool(
                    ToolPart(
                        toolName: try container.decodeIfPresent(String.self, forKey: .toolName) ?? derivedName,
                        toolCallId: try container.decode(String.self, forKey: .toolCallId),
                        state: try container.decode(ToolState.self, forKey: .state),
                        input: try container.decodeIfPresent(ConvexValue.self, forKey: .input),
                        output: try container.decodeIfPresent(ConvexValue.self, forKey: .output),
                        errorText: try container.decodeIfPresent(String.self, forKey: .errorText),
                        isDynamic: false
                    )
                )
            } else {
                let payload = (try? decoder.singleValueContainer().decode([String: ConvexValue].self)) ?? [:]
                self = .unknown(type: type, payload: payload)
            }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .text(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("text", forKey: .type)
            try container.encode(part.text, forKey: .text)
            try container.encodeIfPresent(part.state, forKey: .state)
        case .reasoning(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("reasoning", forKey: .type)
            try container.encode(part.text, forKey: .text)
            try container.encodeIfPresent(part.state, forKey: .state)
        case .file(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("file", forKey: .type)
            try container.encode(part.mediaType, forKey: .mediaType)
            try container.encode(part.url, forKey: .url)
            try container.encodeIfPresent(part.filename, forKey: .filename)
        case .sourceURL(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("source-url", forKey: .type)
            try container.encode(part.sourceId, forKey: .sourceId)
            try container.encode(part.url, forKey: .url)
            try container.encodeIfPresent(part.title, forKey: .title)
        case .sourceDocument(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("source-document", forKey: .type)
            try container.encode(part.sourceId, forKey: .sourceId)
            try container.encode(part.mediaType, forKey: .mediaType)
            try container.encode(part.title, forKey: .title)
            try container.encodeIfPresent(part.filename, forKey: .filename)
        case .stepStart:
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("step-start", forKey: .type)
        case .tool(let part):
            var container = encoder.container(keyedBy: CodingKeys.self)
            if part.isDynamic {
                try container.encode("dynamic-tool", forKey: .type)
                try container.encode(part.toolName, forKey: .toolName)
            } else {
                try container.encode("tool-\(part.toolName)", forKey: .type)
            }
            try container.encode(part.toolCallId, forKey: .toolCallId)
            try container.encode(part.state, forKey: .state)
            try container.encodeIfPresent(part.input, forKey: .input)
            try container.encodeIfPresent(part.output, forKey: .output)
            try container.encodeIfPresent(part.errorText, forKey: .errorText)
        case .unknown(let type, let payload):
            var merged = payload
            merged["type"] = .string(type)
            var container = encoder.singleValueContainer()
            try container.encode(merged)
        }
    }
}

/// A UI message in an agent conversation, matching `@convex-dev/agent`'s `UIMessage`.
public struct AgentUIMessage: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    /// Stable UI identity key (`"\(threadId)-\(order)-\(stepOrder)"` when
    /// `threadId` is known). Matches `@convex-dev/agent` and stays unchanged
    /// as a message transitions from optimistic or streaming to persisted.
    public var key: String
    public var order: Int
    public var stepOrder: Int
    public var status: AgentMessageStatus
    public var role: AgentMessageRole
    public var text: String
    public var parts: [AgentMessagePart]
    public var agentName: String?
    public var _creationTime: Date

    public init(
        id: String,
        key: String? = nil,
        order: Int,
        stepOrder: Int = 0,
        status: AgentMessageStatus,
        role: AgentMessageRole,
        text: String? = nil,
        parts: [AgentMessagePart] = [],
        agentName: String? = nil,
        _creationTime: Date = Date()
    ) {
        self.id = id
        self.key = key ?? "\(order)-\(stepOrder)"
        self.order = order
        self.stepOrder = stepOrder
        self.status = status
        self.role = role
        self.parts = parts
        self.text = text ?? Self.joinText(from: parts)
        self.agentName = agentName
        self._creationTime = _creationTime
    }

    private enum CodingKeys: String, CodingKey {
        case id, _id, key, order, stepOrder, status, role, text, parts, agentName, _creationTime
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let order = try container.decode(Int.self, forKey: .order)
        let stepOrder = try container.decodeIfPresent(Int.self, forKey: .stepOrder) ?? 0
        let key = try container.decodeIfPresent(String.self, forKey: .key) ?? "\(order)-\(stepOrder)"
        let id =
            try container.decodeIfPresent(String.self, forKey: .id)
            ?? container.decodeIfPresent(String.self, forKey: ._id)
            ?? key
        let status = try container.decodeIfPresent(AgentMessageStatus.self, forKey: .status) ?? .success
        let role = try container.decode(AgentMessageRole.self, forKey: .role)
        let parts = try container.decodeIfPresent([AgentMessagePart].self, forKey: .parts) ?? []
        let text = try container.decodeIfPresent(String.self, forKey: .text) ?? Self.joinText(from: parts)
        let agentName = try container.decodeIfPresent(String.self, forKey: .agentName)
        let creationTime = try container.decodeIfPresent(Date.self, forKey: ._creationTime) ?? Date(timeIntervalSince1970: 0)

        self.id = id
        self.key = key
        self.order = order
        self.stepOrder = stepOrder
        self.status = status
        self.role = role
        self.text = text
        self.parts = parts
        self.agentName = agentName
        self._creationTime = creationTime
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(key, forKey: .key)
        try container.encode(order, forKey: .order)
        try container.encode(stepOrder, forKey: .stepOrder)
        try container.encode(status, forKey: .status)
        try container.encode(role, forKey: .role)
        try container.encode(text, forKey: .text)
        try container.encode(parts, forKey: .parts)
        try container.encodeIfPresent(agentName, forKey: .agentName)
        try container.encode(_creationTime, forKey: ._creationTime)
    }

    /// The text of a message's parts: its non-empty text parts joined with
    /// a space, as `@convex-dev/agent`'s `joinText` does (so the text of two
    /// steps doesn't run together).
    public static func joinText(from parts: [AgentMessagePart]) -> String {
        parts.compactMap { part in
            if case .text(let t) = part, !t.text.isEmpty { t.text } else { nil }
        }.joined(separator: " ")
    }
}

/// Metadata for one active stream returned by `streamArgs: { kind: "list" }`.
public struct AgentStreamMessage: Codable, Hashable, Sendable {
    public var streamId: String
    public var order: Int
    public var stepOrder: Int
    public var status: AgentStreamStatus
    public var agentName: String?
    public var format: String?
    public var threadId: String?

    public init(
        streamId: String,
        order: Int,
        stepOrder: Int = 0,
        status: AgentStreamStatus = .streaming,
        agentName: String? = nil,
        format: String? = "UIMessageChunk",
        threadId: String? = nil
    ) {
        self.streamId = streamId
        self.order = order
        self.stepOrder = stepOrder
        self.status = status
        self.agentName = agentName
        self.format = format
        self.threadId = threadId
    }
}

/// One incremental chunk batch returned by `streamArgs: { kind: "deltas" }`.
public struct AgentStreamDelta: Codable, Hashable, Sendable {
    public var streamId: String
    public var start: Int
    public var end: Int
    public var parts: [ConvexValue]

    public init(streamId: String, start: Int, end: Int, parts: [ConvexValue]) {
        self.streamId = streamId
        self.start = start
        self.end = end
        self.parts = parts
    }
}

/// The `streams` sibling payload returned by `@convex-dev/agent`'s message query.
public enum AgentStreamsPayload: Decodable, Sendable {
    case list(messages: [AgentStreamMessage])
    case deltas(deltas: [AgentStreamDelta])

    private enum CodingKeys: String, CodingKey {
        case kind, messages, deltas
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "list":
            self = .list(messages: try container.decodeIfPresent([AgentStreamMessage].self, forKey: .messages) ?? [])
        case "deltas":
            self = .deltas(deltas: try container.decodeIfPresent([AgentStreamDelta].self, forKey: .deltas) ?? [])
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown AgentStreamsPayload kind \"\(kind)\"."
            )
        }
    }
}

/// Wrapper decoded by stream list/delta subscriptions (`paginationOpts: { numItems: 0 }`).
struct AgentStreamQueryResponse: Decodable, Sendable {
    var streams: AgentStreamsPayload?
}
