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
            parts: [.text(.init(text: "Part 2"))]
        )

        let combined = combineUIMessages([streamingStep1, pendingUser, streamingStep0, savedUser, savedStep0])
        #expect(combined.count == 2)
        // User message deduplicated: saved (.success) wins over pending.
        #expect(combined[0].id == "db-1")
        #expect(combined[0].status == .success)
        // Assistant steps 0 and 1 merged into one message with the newest step's status.
        #expect(combined[1].order == 1)
        #expect(combined[1].stepOrder == 1)
        #expect(combined[1].status == .streaming)
        #expect(combined[1].text == "Part 1 final Part 2")
        #expect(combined[1].parts == [
            .text(.init(text: "Part 1 final")),
            .text(.init(text: "Part 2")),
        ])
    }

    /// `@convex-dev/agent`'s `joinText`: the non-empty text parts, joined
    /// with a space.
    @Test func textJoinsTextPartsWithASpaceLikeTheAgent() throws {
        let parts: [AgentMessagePart] = [
            .text(.init(text: "Let me check.")),
            .stepStart,
            .reasoning(.init(text: "hidden")),
            .text(.init(text: "")),
            .text(.init(text: "It's harmless.")),
        ]
        #expect(AgentUIMessage.joinText(from: parts) == "Let me check. It's harmless.")
        #expect(AgentUIMessage(id: "a", order: 0, status: .success, role: .assistant, parts: parts).text
            == "Let me check. It's harmless.")
        #expect(AgentUIMessage.joinText(from: [.stepStart]) == "")

        let saved: ConvexValue = [
            "order": 0, "role": "assistant",
            "parts": [["type": "text", "text": "One."], ["type": "text", "text": "Two."]],
        ]
        #expect(try saved.decode(AgentUIMessage.self).text == "One. Two.")

        // The steps of one answer, combined.
        let combined = combineUIMessages([
            AgentUIMessage(id: "s0", order: 1, stepOrder: 0, status: .success, role: .assistant,
                parts: [.text(.init(text: "Let me check."))]),
            AgentUIMessage(id: "s1", order: 1, stepOrder: 1, status: .success, role: .assistant,
                parts: [.tool(.init(toolName: "search", toolCallId: "c1", state: .outputAvailable))]),
            AgentUIMessage(id: "s2", order: 1, stepOrder: 2, status: .success, role: .assistant,
                parts: [.stepStart, .text(.init(text: "It's harmless."))]),
        ])
        #expect(combined.map(\.text) == ["Let me check. It's harmless."])
    }

    /// A stream's status is `streaming`, `finished` or `aborted`
    /// (`vStreamMessage`), which `statusFromStreamStatus` maps to a
    /// message status.
    @Test func streamsDecodeEveryStreamStatus() throws {
        let payload: ConvexValue = [
            "kind": "list",
            "messages": [
                ["streamId": "a", "order": 1, "stepOrder": 0, "status": "streaming"],
                ["streamId": "b", "order": 2, "stepOrder": 0, "status": "finished"],
                ["streamId": "c", "order": 3, "stepOrder": 0, "status": "aborted"],
                ["streamId": "d", "order": 4, "stepOrder": 0, "status": "paused"],
            ],
        ]
        guard case .list(let streams) = try payload.decode(AgentStreamsPayload.self) else {
            Issue.record("Expected a list of streams")
            return
        }
        #expect(streams.map(\.status) == [.streaming, .finished, .aborted, .other("paused")])
        #expect(streams.map(\.status.messageStatus) == [.streaming, .success, .failed, .pending])
        #expect(try ConvexValue(encoding: streams[1]).decode(AgentStreamMessage.self) == streams[1])

        // A stream message takes its status from the stream's.
        #expect(AgentStreamChunkState(streamMessage: streams[1]).buildMessage().status == .success)
        #expect(AgentStreamChunkState(streamMessage: streams[2]).buildMessage().status == .failed)
        var state = AgentStreamChunkState(streamMessage: streams[0])
        #expect(state.status == .streaming)
        var aborted = streams[0]
        aborted.status = .aborted
        state.updateMetadata(aborted)
        #expect(state.buildMessage().status == .failed)
    }

    /// The AI SDK has tool states past the first four (approvals, denied),
    /// and may add more. One part with a state this version doesn't know
    /// must not fail the whole page.
    @Test func toolPartsWithAnyStateDecode() throws {
        let states = [
            "input-streaming", "input-available", "approval-requested", "approval-responded",
            "output-available", "output-error", "output-denied", "something-new",
        ]
        let page: ConvexValue = .array(
            states.enumerated().map { index, state in
                ["type": "tool-search", "toolCallId": .string("c\(index)"), "state": .string(state)]
            })
        let parts = try page.decode([AgentMessagePart].self)
        let decoded = parts.compactMap { part -> AgentMessagePart.ToolState? in
            if case .tool(let tool) = part { tool.state } else { nil }
        }
        #expect(
            decoded == [
                .inputStreaming, .inputAvailable, .approvalRequested, .approvalResponded,
                .outputAvailable, .outputError, .outputDenied, .other("something-new"),
            ])
        #expect(decoded.map(\.rawValue) == states)
        // And it's written back as it came.
        #expect(try ConvexValue(encoding: parts) == page)
    }

    /// `combineUIMessages` in JS gives the combined message the status of
    /// its newest step, whatever the earlier ones had.
    @Test func combinedStepsHaveTheStatusOfTheNewestStep() {
        func combinedStatus(_ first: AgentMessageStatus, _ second: AgentMessageStatus) -> AgentMessageStatus? {
            let steps = [
                AgentUIMessage(id: "a", order: 1, stepOrder: 0, status: first, role: .assistant,
                    parts: [.text(.init(text: "a"))], agentName: "first"),
                AgentUIMessage(id: "b", order: 1, stepOrder: 1, status: second, role: .assistant,
                    parts: [.text(.init(text: "b"))]),
            ]
            let combined = combineUIMessages(steps.reversed())
            #expect(combined.count == 1)
            // An agent name a newer step doesn't have stays.
            #expect(combined.first?.agentName == "first")
            return combined.first?.status
        }
        #expect(combinedStatus(.failed, .success) == .success)
        #expect(combinedStatus(.success, .failed) == .failed)
        #expect(combinedStatus(.success, .streaming) == .streaming)
        #expect(combinedStatus(.streaming, .pending) == .pending)
        #expect(combinedStatus(.failed, .streaming) == .streaming)
    }

    /// JS `combineUIMessages` adds no step boundary of its own, and merges
    /// the parts of a tool call split across steps into one.
    @Test func combinedStepsHaveOnePartForEachToolCall() {
        let call = AgentUIMessage(
            id: "a", order: 1, stepOrder: 0, status: .success, role: .assistant,
            parts: [
                .text(.init(text: "Looking.")),
                .stepStart,
                .tool(.init(toolName: "search", toolCallId: "c1", state: .inputAvailable, input: ["q": "ant"])),
            ])
        let result = AgentUIMessage(
            id: "b", order: 1, stepOrder: 1, status: .success, role: .assistant,
            parts: [
                .tool(.init(toolName: "search", toolCallId: "c1", state: .outputAvailable, output: ["hits": 2])),
                .text(.init(text: "Found it.")),
            ])
        let combined = combineUIMessages([call, result])
        #expect(combined.count == 1)
        #expect(
            combined.first?.parts == [
                .text(.init(text: "Looking.")),
                .stepStart,
                .tool(
                    .init(
                        toolName: "search", toolCallId: "c1", state: .outputAvailable, input: ["q": "ant"],
                        output: ["hits": 2])),
                .text(.init(text: "Found it.")),
            ])
        #expect(combined.first?.text == "Looking. Found it.")
    }

    @Test func startOrderRoundsDownToMultiplesOfTen() {
        #expect(AgentDeltaStreams.roundStartOrder(-5) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(0) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(9) == 0)
        #expect(AgentDeltaStreams.roundStartOrder(10) == 10)
        #expect(AgentDeltaStreams.roundStartOrder(27) == 20)
    }

    @Test func streamChunkStateUsesThreadIdKeyMatchingPersistedMessages() {
        let meta = AgentStreamMessage(streamId: "s1", order: 9, stepOrder: 0, status: .streaming, agentName: "helper")

        var withThread = AgentStreamChunkState(streamMessage: meta, threadId: "thread-abc")
        withThread.applyUIMessageChunksIncremental([["type": "text-delta", "id": "t1", "delta": "hi"]])
        let streamingMsg = withThread.buildMessage()
        #expect(streamingMsg.key == "thread-abc-9-0")

        // Fallback when threadId is omitted.
        let withoutThread = AgentStreamChunkState(streamMessage: meta)
        #expect(withoutThread.buildMessage().key == "9-0")

        // Stream metadata threadId is used when init threadId is nil.
        let metaWithThread = AgentStreamMessage(
            streamId: "s2",
            order: 9,
            stepOrder: 1,
            status: .streaming,
            threadId: "thread-xyz"
        )
        let fromMeta = AgentStreamChunkState(streamMessage: metaWithThread)
        #expect(fromMeta.buildMessage().key == "thread-xyz-9-1")

        // Key remains stable across streaming -> persisted and multi-step combine.
        let persistedStep0 = AgentUIMessage(
            id: "db-9-0",
            key: "thread-abc-9-0",
            order: 9,
            stepOrder: 0,
            status: .success,
            role: .assistant,
            parts: [.text(.init(text: "hi"))]
        )
        let streamingStep1 = AgentUIMessage(
            id: "stream:s3",
            key: "thread-abc-9-1",
            order: 9,
            stepOrder: 1,
            status: .streaming,
            role: .assistant,
            parts: [.text(.init(text: "more"))]
        )
        let combined = combineUIMessages([streamingMsg, persistedStep0, streamingStep1])
        #expect(combined.count == 1)
        #expect(combined[0].key == "thread-abc-9-0")
        #expect(combined[0].text == "hi more")
    }

    @MainActor
    @Test func deltaStreamsNeverAdvancesStartOrderPastActiveStream() async throws {
        struct ThreadArgs: Codable, Hashable, Sendable { var threadId: String }
        struct StreamQueryArgs: Codable, Hashable, Sendable {
            var threadId: String
            var streamArgs: AgentStreamArgs?
        }

        let mock = MockConvexBackend()
        let activeBox = ActiveStreamToggle()
        let observedStartOrders = RecordedInts()
        let rawRef = QueryReference<StreamQueryArgs, ConvexValue>("agent:listMessages")
        mock.setQueryHandler(rawRef) { args in
            if case .list(let startOrder)? = args.streamArgs {
                observedStartOrders.append(startOrder)
                let messages: [ConvexValue] =
                    if activeBox.isActive && startOrder <= 9 {
                        [[
                            "streamId": "s9",
                            "order": 9,
                            "stepOrder": 0,
                            "status": "streaming",
                        ]]
                    } else {
                        []
                    }
                return [
                    "page": [],
                    "isDone": true,
                    "continueCursor": "",
                    "streams": ["kind": "list", "messages": .array(messages)],
                ]
            }
            if case .deltas? = args.streamArgs {
                return [
                    "page": [],
                    "isDone": true,
                    "continueCursor": "",
                    "streams": ["kind": "deltas", "deltas": []],
                ]
            }
            return ["page": [], "isDone": true, "continueCursor": ""]
        }

        let client = ConvexClient(mock: mock)
        let ref = AgentMessageQueryReference<ThreadArgs>("agent:listMessages")
        let streams = try AgentDeltaStreams(
            client: client,
            query: ref,
            args: ThreadArgs(threadId: "t-clamp"),
            startOrder: 0,
            enabled: true
        )
        try await waitUntil { streams.isStreaming && streams.messages.first?.key == "t-clamp-9-0" }

        // Requesting startOrder 10 while order 9 is active MUST keep list startOrder at 0.
        streams.updateStartOrder(10)
        try await Task.sleep(for: .milliseconds(30))
        #expect(observedStartOrders.values == [0])
        #expect(streams.isStreaming)
        #expect(streams.messages.first?.order == 9)

        // Once stream 9 finishes, effective startOrder advances to 10 automatically.
        activeBox.setActive(false)
        mock.setQueryHandler(rawRef) { args in
            if case .list(let startOrder)? = args.streamArgs {
                observedStartOrders.append(startOrder)
                return [
                    "page": [],
                    "isDone": true,
                    "continueCursor": "",
                    "streams": ["kind": "list", "messages": []],
                ]
            }
            return ["page": [], "isDone": true, "continueCursor": ""]
        }
        try await waitUntil { !streams.isStreaming && observedStartOrders.values.contains(10) }
        #expect(observedStartOrders.values.last == 10)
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

    struct InsertMessageArgs: Encodable, Sendable {
        var threadId: String
        var order: Int
        var stepOrder: Int?
        var role: String
        var text: String
        var agentName: String?
    }

    let listMessages = AgentMessageQueryReference<ThreadArgs>("agent:listMessages")
    let sendMessage = MutationReference<SendPromptArgs, Int>("agent:sendMessage")
    let startStream = MutationReference<StartStreamArgs, ConvexNull>("agent:startStream")
    let appendDelta = MutationReference<AppendDeltaArgs, ConvexNull>("agent:appendDelta")
    let finishStream = MutationReference<FinishStreamArgs, ConvexNull>("agent:finishStream")
    let insertMessage = MutationReference<InsertMessageArgs, ConvexNull>("agent:insertMessage")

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
        #expect(
            seen.snapshots.contains {
                $0.first?.status == .pending && $0.first?.order == 0 && $0.first?.key == "\(threadId)-0-0"
            }
        )
        #expect(ui.results.first?.key == "\(threadId)-0-0")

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
        #expect(ui.results[1].key == "\(threadId)-1-0")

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

        // 4. Finalize the stream: persisted assistant message replaces stream cleanly and preserves `key`.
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
        #expect(ui.results[1].key == "\(threadId)-1-0")

        // 5. Second optimistic send computes maxOrder + 1 == 2 with matching thread-scoped key.
        let order2 = try await client.mutation(
            sendMessage,
            SendPromptArgs(threadId: threadId, prompt: "Follow-up")
        ) { store in
            let pending = try store.optimisticallySendMessage(to: listRef, threadId: threadId, prompt: "Follow-up")
            #expect(pending.order == 2)
            #expect(pending.key == "\(threadId)-2-0")
        }
        #expect(order2 == 2)
        try await waitUntil { ui.results.count == 3 && ui.results[2].order == 2 && ui.results[2].status == .success }
        #expect(ui.results[2].key == "\(threadId)-2-0")
    }

    @Test func streamingReplySurvivesConcurrentTurnAcrossTenOrderBoundaryAndReconnect() async throws {
        let client = try Backend.client()
        let threadId = "thread-\(UUID().uuidString)"

        // Seed orders 0...8 so the next assistant stream sits at order 9 (just below 10).
        for order in 0...8 {
            try await client.mutation(
                insertMessage,
                InsertMessageArgs(
                    threadId: threadId,
                    order: order,
                    stepOrder: 0,
                    role: order % 2 == 0 ? "user" : "assistant",
                    text: "msg-\(order)"
                )
            )
        }

        let ui = client.agentMessages(listMessages, ThreadArgs(threadId: threadId), initialNumItems: 20, stream: true)
        try await waitUntil { ui.status == .exhausted && ui.results.count == 9 }

        // Start streaming reply at order 9.
        let streamId = "stream-order9-\(UUID().uuidString)"
        try await client.mutation(
            startStream,
            StartStreamArgs(threadId: threadId, streamId: streamId, order: 9, stepOrder: 0, agentName: "tutor")
        )
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 0,
                end: 2,
                parts: [
                    ["type": "text-start", "id": "t1"],
                    ["type": "text-delta", "id": "t1", "delta": "Reply 9"],
                ]
            )
        )
        try await waitUntil {
            ui.isStreaming && ui.results.contains { $0.order == 9 && $0.text == "Reply 9" }
        }
        let streaming9 = try #require(ui.results.first { $0.order == 9 })
        #expect(streaming9.key == "\(threadId)-9-0")
        #expect(streaming9.status == .streaming)

        // Persist a concurrent newer turn at order 10 (crossing the multiple-of-10 boundary).
        try await client.mutation(
            insertMessage,
            InsertMessageArgs(
                threadId: threadId,
                order: 10,
                stepOrder: 0,
                role: "user",
                text: "New turn at order 10"
            )
        )
        try await waitUntil {
            ui.results.contains { $0.order == 10 && $0.text == "New turn at order 10" }
        }

        // Order-9 stream MUST remain visible and active!
        #expect(ui.isStreaming)
        let stillStreaming9 = try #require(ui.results.first { $0.order == 9 })
        #expect(stillStreaming9.status == .streaming)
        #expect(stillStreaming9.text == "Reply 9")
        #expect(stillStreaming9.key == "\(threadId)-9-0")

        // Additional deltas on order-9 continue arriving while order-10 is persisted.
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 2,
                end: 3,
                parts: [["type": "text-delta", "id": "t1", "delta": " keeps going"]]
            )
        )
        try await waitUntil {
            ui.results.first { $0.order == 9 }?.text == "Reply 9 keeps going"
        }

        // Reconnect while in this cross-boundary state: order-9 stream stays visible and keeps receiving deltas.
        client.reconnectIfNeeded(reason: "TestCrossBoundaryReconnect")
        try await waitUntil { client.connectionState == .connected }
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 3,
                end: 5,
                parts: [
                    ["type": "text-delta", "id": "t1", "delta": " after reconnect!"],
                    ["type": "text-end", "id": "t1"],
                ]
            )
        )
        try await waitUntil {
            ui.results.first { $0.order == 9 }?.text == "Reply 9 keeps going after reconnect!"
        }
        #expect(ui.isStreaming)

        // Finalize order-9 stream: transitions cleanly to persisted message with the exact same `key`.
        try await client.mutation(
            finishStream,
            FinishStreamArgs(
                threadId: threadId,
                streamId: streamId,
                order: 9,
                stepOrder: 0,
                text: "Reply 9 keeps going after reconnect!",
                parts: [["type": "text", "text": "Reply 9 keeps going after reconnect!"]],
                agentName: "tutor"
            )
        )
        try await waitUntil {
            !ui.isStreaming && ui.results.first { $0.order == 9 }?.status == .success
        }
        let persisted9 = try #require(ui.results.first { $0.order == 9 })
        #expect(persisted9.key == "\(threadId)-9-0")
        #expect(persisted9.text == "Reply 9 keeps going after reconnect!")
        #expect(ui.results.contains { $0.order == 10 && $0.key == "\(threadId)-10-0" })
    }

    @Test func loadingOlderPageWhileStreamingKeepsActiveStreamIntact() async throws {
        let client = try Backend.client()
        let threadId = "thread-\(UUID().uuidString)"

        // Seed 15 messages (orders 0...14) so initialNumItems: 5 loads orders 10...14 (minOrder == 10).
        for order in 0...14 {
            try await client.mutation(
                insertMessage,
                InsertMessageArgs(
                    threadId: threadId,
                    order: order,
                    stepOrder: 0,
                    role: order % 2 == 0 ? "user" : "assistant",
                    text: "history-\(order)"
                )
            )
        }

        let ui = client.agentMessages(listMessages, ThreadArgs(threadId: threadId), initialNumItems: 5, stream: true)
        try await waitUntil { ui.status == .canLoadMore && ui.results.count == 5 }
        #expect(ui.results.first?.order == 10)

        // Start a live stream at order 15.
        let streamId = "stream-order15-\(UUID().uuidString)"
        try await client.mutation(
            startStream,
            StartStreamArgs(threadId: threadId, streamId: streamId, order: 15, stepOrder: 0, agentName: "tutor")
        )
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 0,
                end: 2,
                parts: [
                    ["type": "text-start", "id": "t1"],
                    ["type": "text-delta", "id": "t1", "delta": "Live "],
                ]
            )
        )
        try await waitUntil {
            ui.isStreaming && ui.results.last?.order == 15 && ui.results.last?.text == "Live "
        }

        // Load older pages while the order-15 stream is active (lowers startOrder from 10 -> 0).
        #expect(ui.loadMore(20))
        try await waitUntil {
            ui.status == .exhausted && ui.results.contains { $0.order == 0 }
        }
        #expect(ui.isStreaming)
        #expect(ui.results.last?.order == 15)
        #expect(ui.results.last?.text == "Live ")
        #expect(ui.results.last?.key == "\(threadId)-15-0")

        // Subsequent delta on the active stream arrives seamlessly after loading older pages.
        try await client.mutation(
            appendDelta,
            AppendDeltaArgs(
                streamId: streamId,
                start: 2,
                end: 4,
                parts: [
                    ["type": "text-delta", "id": "t1", "delta": "after loadMore!"],
                    ["type": "text-end", "id": "t1"],
                ]
            )
        )
        try await waitUntil { ui.results.last?.text == "Live after loadMore!" }

        try await client.mutation(
            finishStream,
            FinishStreamArgs(
                threadId: threadId,
                streamId: streamId,
                order: 15,
                stepOrder: 0,
                text: "Live after loadMore!",
                parts: [["type": "text", "text": "Live after loadMore!"]],
                agentName: "tutor"
            )
        )
        try await waitUntil { !ui.isStreaming && ui.results.count == 16 && ui.results.last?.status == .success }
        #expect(ui.results.last?.key == "\(threadId)-15-0")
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

private final class ActiveStreamToggle: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    var isActive: Bool { lock.withLock { active } }
    func setActive(_ value: Bool) { lock.withLock { active = value } }
}

private final class RecordedInts: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    var values: [Int] { lock.withLock { items } }
    func append(_ value: Int) { lock.withLock { items.append(value) } }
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
