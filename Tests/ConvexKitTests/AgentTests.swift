import ConvexKit
import ConvexKitAgent
import Foundation
import Observation
import Testing

// MARK: - Unit Tests (offline)

@Suite
struct AgentModelAndReducerTests {
    @Test func streamArgsEncodesAndDecodesBothKinds() throws {
        let listArgs = AgentStreamArgs.list(startOrder: 20)
        let listValue = try ConvexValue(encoding: listArgs)
        #expect(listValue == ["kind": "list", "startOrder": 20])
        #expect(try listValue.decode(AgentStreamArgs.self) == listArgs)

        let deltaArgs = AgentStreamArgs.deltas(cursors: [
            AgentStreamCursor(streamId: "s1", cursor: 3),
            AgentStreamCursor(streamId: "s2", cursor: 0),
        ])
        let deltaValue = try ConvexValue(encoding: deltaArgs)
        #expect(try deltaValue.decode(AgentStreamArgs.self) == deltaArgs)
    }

    @Test func messagePartsDecodeAllStandardAndUnknownVariants() throws {
        let partsValue: ConvexValue = [
            ["type": "text", "text": "Hello", "state": "done"],
            ["type": "reasoning", "text": "Thinking...", "state": "done"],
            ["type": "file", "mediaType": "image/png", "url": "https://example.com/a.png", "filename": "a.png"],
            ["type": "source-url", "sourceId": "u1", "url": "https://convex.dev", "title": "Convex"],
            ["type": "source-document", "sourceId": "d1", "mediaType": "application/pdf", "title": "Spec"],
            ["type": "step-start"],
            [
                "type": "tool-weather",
                "toolCallId": "tc1",
                "state": "output-available",
                "input": ["city": "Warsaw"],
                "output": ["tempC": 18],
            ],
            [
                "type": "dynamic-tool",
                "toolName": "lookup",
                "toolCallId": "tc2",
                "state": "output-error",
                "errorText": "timeout",
            ],
            ["type": "custom-future-part", "foo": "bar"],
        ]

        let parts = try partsValue.decode([AgentMessagePart].self)
        #expect(parts.count == 9)
        #expect(parts[0] == .text(.init(text: "Hello", state: "done")))
        #expect(parts[1] == .reasoning(.init(text: "Thinking...", state: "done")))
        #expect(parts[2] == .file(.init(mediaType: "image/png", url: "https://example.com/a.png", filename: "a.png")))
        #expect(parts[3] == .sourceURL(.init(sourceId: "u1", url: "https://convex.dev", title: "Convex")))
        #expect(parts[4] == .sourceDocument(.init(sourceId: "d1", mediaType: "application/pdf", title: "Spec")))
        #expect(parts[5] == .stepStart)
        #expect(
            parts[6]
                == .tool(
                    .init(
                        toolName: "weather",
                        toolCallId: "tc1",
                        state: .outputAvailable,
                        input: ["city": "Warsaw"],
                        output: ["tempC": 18],
                        isDynamic: false
                    )
                )
        )
        #expect(
            parts[7]
                == .tool(
                    .init(
                        toolName: "lookup",
                        toolCallId: "tc2",
                        state: .outputError,
                        errorText: "timeout",
                        isDynamic: true
                    )
                )
        )
        if case .unknown(let type, let payload) = parts[8] {
            #expect(type == "custom-future-part")
            #expect(payload["foo"] == "bar")
        } else {
            Issue.record("Expected unknown part variant")
        }
    }

    @Test func incrementalChunkReducerHandlesTextReasoningToolsSourcesAndCursorGaps() {
        let meta = AgentStreamMessage(streamId: "s1", order: 1, stepOrder: 0, status: .streaming, agentName: "helper")
        var state = AgentStreamChunkState(streamMessage: meta)

        // Gap delta (start=2 while cursor=0) must be ignored until 0..2 arrives!
        let gapped = AgentStreamDelta(
            streamId: "s1",
            start: 2,
            end: 3,
            parts: [["type": "text-delta", "id": "t1", "delta": " world"]]
        )
        let appliedGap = state.applyDelta(gapped)
        #expect(!appliedGap)
        #expect(state.cursor == 0)

        // Apply 0..2
        let first = AgentStreamDelta(
            streamId: "s1",
            start: 0,
            end: 2,
            parts: [
                ["type": "reasoning-start", "id": "r1"],
                ["type": "reasoning-delta", "id": "r1", "delta": "plan"],
            ]
        )
        let appliedFirst = state.applyDelta(first)
        #expect(appliedFirst)
        #expect(state.cursor == 2)

        // Overlapping delta 1..5 slices off already-consumed part at index 0.
        let second = AgentStreamDelta(
            streamId: "s1",
            start: 1,
            end: 5,
            parts: [
                ["type": "reasoning-delta", "id": "r1", "delta": "DUPLICATE-SHOULD-SKIP"],
                ["type": "reasoning-end", "id": "r1"],
                ["type": "text-start", "id": "t1"],
                ["type": "text-delta", "id": "t1", "delta": "Hello"],
            ]
        )
        let appliedSecond = state.applyDelta(second)
        #expect(appliedSecond)
        #expect(state.cursor == 5)

        // Tool + source + file + text finish
        let third = AgentStreamDelta(
            streamId: "s1",
            start: 5,
            end: 11,
            parts: [
                ["type": "text-delta", "id": "t1", "delta": " world"],
                ["type": "text-end", "id": "t1"],
                ["type": "start-step"],
                ["type": "tool-input-start", "toolCallId": "c1", "toolName": "search"],
                ["type": "tool-input-available", "toolCallId": "c1", "toolName": "search", "input": ["q": "swift"]],
                ["type": "tool-output-available", "toolCallId": "c1", "output": ["hits": 3]],
            ]
        )
        let appliedThird = state.applyDelta(third)
        #expect(appliedThird)

        let fourth = AgentStreamDelta(
            streamId: "s1",
            start: 11,
            end: 13,
            parts: [
                ["type": "source-url", "sourceId": "src1", "url": "https://swift.org", "title": "Swift"],
                ["type": "finish"],
            ]
        )
        let appliedFourth = state.applyDelta(fourth)
        #expect(appliedFourth)

        let msg = state.buildMessage()
        #expect(msg.text == "Hello world")
        #expect(msg.status == .success)
        #expect(msg.agentName == "helper")
        #expect(msg.parts.count == 5)
        #expect(msg.parts[0] == .reasoning(.init(text: "plan", state: "done")))
        #expect(msg.parts[1] == .text(.init(text: "Hello world", state: "done")))
        #expect(msg.parts[2] == .stepStart)
        #expect(
            msg.parts[3]
                == .tool(
                    .init(
                        toolName: "search",
                        toolCallId: "c1",
                        state: .outputAvailable,
                        input: ["q": "swift"],
                        output: ["hits": 3]
                    )
                )
        )
        #expect(msg.parts[4] == .sourceURL(.init(sourceId: "src1", url: "https://swift.org", title: "Swift")))
    }

    @Test func combineUIMessagesDeduplicatesAndMergesMultiStepAssistantMessages() {
        let pendingUser = AgentUIMessage(id: "opt-1", order: 0, stepOrder: 0, status: .pending, role: .user, text: "Hi")
        let savedUser = AgentUIMessage(id: "db-1", order: 0, stepOrder: 0, status: .success, role: .user, text: "Hi")
        let streamingStep0 = AgentUIMessage(
            id: "stream-1",
            order: 1,
            stepOrder: 0,
            status: .streaming,
            role: .assistant,
            parts: [.text(.init(text: "Part 1"))]
        )
        let savedStep0 = AgentUIMessage(
            id: "db-2",
            order: 1,
            stepOrder: 0,
            status: .success,
            role: .assistant,
            parts: [.text(.init(text: "Part 1 final"))]
        )
        let streamingStep1 = AgentUIMessage(
            id: "stream-2",
            order: 1,
            stepOrder: 1,
            status: .streaming,
            role: .assistant,
            parts: [.text(.init(text: " Part 2"))]
        )

        let combined = combineUIMessages([streamingStep1, pendingUser, streamingStep0, savedUser, savedStep0])
        #expect(combined.count == 2)
        // User message deduplicated: saved (.success) wins over pending.
        #expect(combined[0].id == "db-1")
        #expect(combined[0].status == .success)
        // Assistant steps 0 and 1 merged into one message with stepStart divider and streaming status.
        #expect(combined[1].order == 1)
        #expect(combined[1].stepOrder == 1)
        #expect(combined[1].status == .streaming)
        #expect(combined[1].text == "Part 1 final Part 2")
        #expect(combined[1].parts == [
            .text(.init(text: "Part 1 final")),
            .stepStart,
            .text(.init(text: " Part 2")),
        ])
    }

    @Test func startOrderRoundsDownToMultiplesOfTen() {
        #expect(AgentDeltaStreams.roundStartOrder(-5) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(0) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(9) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(10) == 10)
        #expect(AgentDeltaStreams.roundStartOrder(27) == 20)
    }

    @MainActor
    @Test func smoothTextRevealsIncrementallyAndSnapsWhenFinished() async throws {
        let smooth = SmoothTextState(text: "", startStreaming: true, charsPerSecond: 600)
        smooth.update(text: "Hello smooth world!", isStreaming: true)
        #expect(smooth.isAnimating)
        try await waitUntil { !smooth.isAnimating && smooth.visibleText == "Hello smooth world!" }
        #expect(smooth.visibleText == "Hello smooth world!")

        smooth.update(text: "Hello smooth world! Done.", isStreaming: false)
        #expect(!smooth.isAnimating)
        #expect(smooth.visibleText == "Hello smooth world! Done.")
    }
}

// MARK: - Integration Tests against TestBackend/convex/agent.ts

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct AgentIntegrationTests {
    struct ThreadArgs: Codable, Hashable, Sendable {
        var threadId: String
    }

    struct SendPromptArgs: Encodable, Sendable {
        var threadId: String
        var prompt: String
    }

    struct StartStreamArgs: Encodable, Sendable {
        var threadId: String
        var streamId: String
        var order: Int
        var stepOrder: Int?
        var agentName: String?
    }

    struct AppendDeltaArgs: Encodable, Sendable {
        var streamId: String
        var start: Int
        var end: Int
        var parts: [ConvexValue]
    }

    struct FinishStreamArgs: Encodable, Sendable {
        var threadId: String
        var streamId: String
        var order: Int
        var stepOrder: Int?
        var text: String
        var parts: [ConvexValue]
        var agentName: String?
    }

    let listMessages = AgentMessageQueryReference<ThreadArgs>("agent:listMessages")
    let sendMessage = MutationReference<SendPromptArgs, Int>("agent:sendMessage")
    let startStream = MutationReference<StartStreamArgs, ConvexNull>("agent:startStream")
    let appendDelta = MutationReference<AppendDeltaArgs, ConvexNull>("agent:appendDelta")
    let finishStream = MutationReference<FinishStreamArgs, ConvexNull>("agent:finishStream")

    @Test func paginatedMessagesStreamDeltasToggleAndOptimisticSendEndToEnd() async throws {
        let client = try Backend.client()
        let threadId = "thread-\(UUID().uuidString)"
        let ui = client.agentMessages(listMessages, ThreadArgs(threadId: threadId), initialNumItems: 10, stream: true)

        try await waitUntil { ui.status == .exhausted }
        #expect(ui.results.isEmpty)

        // 1. Optimistically send user message (computes maxOrder + 1 == 0, skips streamArgs subscriptions).
        let seen = AgentResultsCapture { ui.results }
        defer { seen.stop() }

        let listRef = listMessages
        let order0 = try await client.mutation(
            sendMessage,
            SendPromptArgs(threadId: threadId, prompt: "What is Convex?")
        ) { store in
            try store.optimisticallySendMessage(to: listRef, threadId: threadId, prompt: "What is Convex?")
        }
        #expect(order0 == 0)
        try await waitUntil { ui.results.first?.status == .success && ui.results.first?.text == "What is Convex?" }
        #expect(seen.snapshots.contains { $0.first?.status == .pending && $0.first?.order == 0 })

        // 2. Start an assistant stream at order 1 and push incremental deltas.
        let streamId = "stream-\(UUID().uuidString)"
        try await client.mutation(
            startStream,
            StartStreamArgs(threadId: threadId, streamId: streamId, order: 1, stepOrder: 0, agentName: "tutor")
        )
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 0,
                end: 2,
                parts: [
                    ["type": "text-start", "id": "t1"],
                    ["type": "text-delta", "id": "t1", "delta": "Convex is "],
                ]
            )
        )
        try await waitUntil {
            ui.isStreaming && ui.results.count == 2 && ui.results[1].text == "Convex is "
        }
        #expect(ui.results[1].status == .streaming)
        #expect(ui.results[1].agentName == "tutor")

        // Push a second delta advancing the cursor incrementally.
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 2,
                end: 4,
                parts: [
                    ["type": "text-delta", "id": "t1", "delta": "realtime!"],
                    ["type": "text-end", "id": "t1"],
                ]
            )
        )
        try await waitUntil { ui.results.count == 2 && ui.results[1].text == "Convex is realtime!" }

        // 3. Dynamically pause and resume streaming without dropping persisted messages.
        ui.stream = false
        #expect(!ui.isStreaming)
        #expect(ui.results.count == 1) // Only persisted user message while streaming is paused.

        ui.stream = true
        try await waitUntil { ui.isStreaming && ui.results.count == 2 && ui.results[1].text == "Convex is realtime!" }

        // 4. Finalize the stream: persisted assistant message replaces stream cleanly and clears isStreaming.
        try await client.mutation(
            finishStream,
            FinishStreamArgs(
                threadId: threadId,
                streamId: streamId,
                order: 1,
                stepOrder: 0,
                text: "Convex is realtime!",
                parts: [["type": "text", "text": "Convex is realtime!"]],
                agentName: "tutor"
            )
        )
        try await waitUntil {
            !ui.isStreaming && ui.results.count == 2 && ui.results[1].status == .success
        }
        #expect(ui.results[1].text == "Convex is realtime!")

        // 5. Second optimistic send computes maxOrder + 1 == 2.
        let order2 = try await client.mutation(
            sendMessage,
            SendPromptArgs(threadId: threadId, prompt: "Follow-up")
        ) { store in
            let pending = try store.optimisticallySendMessage(to: listRef, threadId: threadId, prompt: "Follow-up")
            #expect(pending.order == 2)
        }
        #expect(order2 == 2)
        try await waitUntil { ui.results.count == 3 && ui.results[2].order == 2 && ui.results[2].status == .success }
    }
}

@MainActor
private final class AgentResultsCapture {
    private(set) var snapshots: [[AgentUIMessage]] = []
    private var active = true
    private let read: @MainActor () -> [AgentUIMessage]

    init(_ read: @escaping @MainActor () -> [AgentUIMessage]) {
        self.read = read
        track()
    }

    func stop() { active = false }

    private func track() {
        guard active else { return }
        let value = withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.track()
            }
        }
        snapshots.append(value)
    }
}

#if canImport(SwiftUI) && canImport(AppKit)
import AppKit
import ConvexKitSwiftUI
import SwiftUI

@Suite(.enabled(if: !Backend.isAvailable))
@MainActor
struct ConvexUIMessagesSwiftUITests {
    struct ThreadArgs: Codable, Hashable, Sendable {
        var threadId: String
    }

    @Test func togglesStreamDynamicallyWithoutRestartingQuery() throws {
        let client = try ConvexClient(deploymentURL: "http://127.0.0.1:9")
        let box = Box()
        let host = NSHostingView(rootView: AgentHostRoot(client: client, threadId: "t1", stream: true, box: box))
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        host.layoutSubtreeIfNeeded()

        let first = try #require(box.messages)
        #expect(first.stream == true)

        // Toggling stream keeps the same AgentUIMessages instance and updates `stream`.
        host.rootView = AgentHostRoot(client: client, threadId: "t1", stream: false, box: box)
        host.layoutSubtreeIfNeeded()
        #expect(box.messages === first)
        #expect(first.stream == false)

        // Switching threadId creates a new AgentUIMessages instance.
        host.rootView = AgentHostRoot(client: client, threadId: "t2", stream: true, box: box)
        host.layoutSubtreeIfNeeded()
        #expect(box.messages !== first)
        #expect(box.messages?.stream == true)
    }

    @MainActor
    private final class Box {
        var messages: AgentUIMessages?
    }

    private struct AgentHostRoot: View {
        var client: ConvexClient
        var threadId: String
        var stream: Bool
        var box: Box

        var body: some View {
            AgentChild(threadId: threadId, stream: stream, box: box)
                .convexClient(client)
        }
    }

    private struct AgentChild: View {
        @ConvexUIMessages private var messages: AgentUIMessages?
        let box: Box

        init(threadId: String, stream: Bool, box: Box) {
            _messages = ConvexUIMessages(
                AgentMessageQueryReference<ThreadArgs>("agent:listMessages"),
                ThreadArgs(threadId: threadId),
                initialNumItems: 20,
                stream: stream
            )
            self.box = box
        }

        var body: some View {
            box.messages = messages
            return Text("\(messages?.results.count ?? 0)")
        }
    }
}
#endif
