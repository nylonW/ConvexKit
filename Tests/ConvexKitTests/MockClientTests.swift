import ConvexKit
import Foundation
import Testing

@Suite
@MainActor
struct MockClientTests {
    @Test func previewClientServesQueriesErrorsLoadingAndLiveUpdates() async throws {
        let mock = MockConvexBackend()
        let args = ChannelArgs(channel: "preview")
        try mock.setQuery(Functions.count, args, value: 3)
        try mock.setQueryError(
            Functions.list,
            args,
            error: ConvexError(message: "forbidden", data: ["code": "denied"])
        )
        let loadingArgs = ChannelArgs(channel: "still-loading")
        try mock.setQueryLoading(Functions.count, loadingArgs)

        let client = ConvexClient(mock: mock)
        #expect(client.connectionDetails.isWebSocketConnected)
        #expect(client.connectionDetails.hasEverConnected)

        // One-shot query
        #expect(try await client.query(Functions.count, args) == 3)

        // ObservedQuery gets cached/mocked value and tracks live updates
        let observed = await MainActor.run { client.observe(Functions.count, args) }
        try await waitUntil { observed.value == 3 }

        try mock.setQuery(Functions.count, args, value: 4)
        try await waitUntil { observed.value == 4 }

        // Loading state stays loading
        let loading = await MainActor.run { client.observe(Functions.count, loadingArgs) }
        #expect(loading.isLoading)
        #expect(loading.value == nil)

        // Error state delivers ConvexError with decoded data
        let failing = await MainActor.run { client.observe(Functions.list, args) }
        try await waitUntil { failing.error != nil }
        let convexError = try #require(failing.error as? ConvexError)
        #expect(convexError.message == "forbidden")
        #expect(convexError.data == ["code": "denied"])
    }

    @Test func mockBackendSupportsPaginatedPagesMutationsActionsAndLifecycle() async throws {
        let mock = MockConvexBackend()
        let args = ChannelArgs(channel: "chat")
        let page1 = [
            Message.placeholder(channel: "chat", body: "m3"),
            Message.placeholder(channel: "chat", body: "m2"),
        ]
        let page2 = [
            Message.placeholder(channel: "chat", body: "m1"),
        ]
        try mock.setPaginatedQuery(Functions.page, args, pages: [page1, page2])

        mock.setMutation(Functions.send) { sendArgs in
            Id<Message>("mock-\(sendArgs.body)")
        }

        struct GreetArgs: Codable, Sendable { var name: String }
        let greet = ActionReference<GreetArgs, String>("types:greet")
        mock.setAction(greet) { "Preview hello, \($0.name)!" }

        let client = ConvexClient(mock: mock)
        let paginated = await MainActor.run { client.paginate(Functions.page, args, initialNumItems: 2) }
        try await waitUntil { paginated.status == .canLoadMore }
        #expect(paginated.results.map(\.body) == ["m3", "m2"])

        let didLoadMore = await MainActor.run { paginated.loadMore(2) }
        #expect(didLoadMore)
        try await waitUntil { paginated.status == .exhausted }
        #expect(paginated.results.map(\.body) == ["m3", "m2", "m1"])

        let id = try await client.mutation(Functions.send, SendArgs(channel: "chat", body: "hi"))
        #expect(id == Id("mock-hi"))
        #expect(mock.recordedMutations.count == 1)
        #expect(mock.recordedMutations[0].name == "messages:send")

        let greeting = try await client.action(greet, GreetArgs(name: "Ada"))
        #expect(greeting == "Preview hello, Ada!")
        #expect(mock.recordedActions.count == 1)

        client.pause()
        #expect(client.connectionDetails.isPaused)
        #expect(!client.connectionDetails.isWebSocketConnected)
        client.resume()
        #expect(!client.connectionDetails.isPaused)
        #expect(client.connectionDetails.isWebSocketConnected)
    }

    @Test func previewConvenienceFactoryWorksWithoutBackend() async throws {
        let client = ConvexClient.preview { mock in
            try mock.setQuery(Functions.noArgs, value: "instant preview")
        }
        #expect(try await client.query(Functions.noArgs) == "instant preview")
    }
}

#if canImport(SwiftUI) && canImport(AppKit)
import AppKit
import ConvexKitSwiftUI
import SwiftUI

@Suite(.enabled(if: !Backend.isAvailable))
@MainActor
struct PreviewSwiftUITests {
    @Test func swiftUIViewRendersConvexClientPreviewDataDeterministically() async throws {
        let mock = MockConvexBackend()
        try mock.setQuery(Functions.count, ChannelArgs(channel: "preview"), value: 12)
        let client = ConvexClient(mock: mock)

        let box = PreviewBox()
        let host = NSHostingView(rootView: PreviewRoot(client: client, box: box))
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        host.layoutSubtreeIfNeeded()

        try await waitUntil {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return box.value == 12
        }
        #expect(box.value == 12)

        // Live mock update flows into the SwiftUI view!
        try mock.setQuery(Functions.count, ChannelArgs(channel: "preview"), value: 13)
        try await waitUntil {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            return box.value == 13
        }
        #expect(box.value == 13)
    }

    @MainActor
    private final class PreviewBox {
        var value: Int?
    }

    private struct PreviewRoot: View {
        let client: ConvexClient
        let box: PreviewBox

        var body: some View {
            PreviewChild(box: box).convexClient(client)
        }
    }

    private struct PreviewChild: View {
        @ConvexQuery private var count: Int?
        let box: PreviewBox

        init(box: PreviewBox) {
            _count = ConvexQuery(Functions.count, ChannelArgs(channel: "preview"))
            self.box = box
        }

        var body: some View {
            box.value = count
            return Text("\(count ?? -1)")
        }
    }
}
#endif
