#if canImport(SwiftUI)
import ConvexKit
import ConvexKitSwiftUI
import SwiftUI

/// Live persisted + streaming `@convex-dev/agent` messages as a SwiftUI view
/// property (equivalent to `@convex-dev/agent/react`'s `useUIMessages`).
///
/// ```swift
/// struct ChatView: View {
///     @ConvexUIMessages private var messages: AgentUIMessages?
///
///     init(threadId: String, stream: Bool = true) {
///         _messages = ConvexUIMessages(
///             API.chat.listMessages,
///             .init(threadId: threadId),
///             initialNumItems: 20,
///             stream: stream
///         )
///     }
///
///     var body: some View {
///         List(messages?.results ?? []) { message in
///             Text(message.text)
///         }
///     }
/// }
/// ```
///
/// Toggling `stream` dynamically pauses or resumes delta streaming without
/// restarting the underlying paginated query.
@MainActor
@propertyWrapper
public struct ConvexUIMessages: DynamicProperty {
    @Environment(\.convexClient) private var client
    @State private var storage = Storage()

    private let key: AnyHashable?
    private let stream: Bool
    private let subscribe: @MainActor (ConvexClient) -> AgentUIMessages

    @MainActor
    private final class Storage {
        var key: AnyHashable?
        var client: ConvexClient?
        var messages: AgentUIMessages?
    }

    public init<Args: Encodable & Hashable & Sendable>(
        _ query: AgentMessageQueryReference<Args>,
        _ args: Args?,
        initialNumItems: Int = 20,
        stream: Bool = true
    ) {
        self.key = args.map { AnyHashable(Key(name: query.name, args: $0, initialNumItems: initialNumItems)) }
        self.stream = stream
        self.subscribe = { client in
            client.agentMessages(query, args, initialNumItems: initialNumItems, stream: stream)
        }
    }

    /// The live ``AgentUIMessages`` controller, or `nil` if no client is in the environment.
    public var wrappedValue: AgentUIMessages? { storage.messages }

    public nonisolated func update() {
        MainActor.assumeIsolated {
            if storage.messages == nil || storage.key != key || storage.client !== client {
                storage.key = key
                storage.client = client
                storage.messages = client.map(subscribe)
            } else if let existing = storage.messages, existing.stream != stream {
                existing.stream = stream
            }
        }
    }
}

private struct Key<Args: Hashable>: Hashable {
    var name: String
    var args: Args
    var initialNumItems: Int
}
#endif
