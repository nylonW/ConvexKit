import ConvexKit
import Foundation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
struct LifecycleAndConnectionTests {
    @Test func connectionDetailsTracksConnectionAndInflightRequests() async throws {
        let client = try Backend.client()

        // Wait until connected.
        try await withTimeout {
            for await details in client.connectionDetailsStream() where details.isWebSocketConnected {
                return
            }
        }

        let connected = client.connectionDetails
        #expect(connected.isWebSocketConnected)
        #expect(connected.hasEverConnected)
        #expect(connected.connectionRetries == 0)
        #expect(!connected.isPaused)
        #expect(!connected.hasInflightRequests)

        // Calling a query completes cleanly and leaves hasInflightRequests == false.
        let value = try await client.query(Functions.noArgs)
        #expect(value == "no arguments")
        #expect(!client.connectionDetails.hasInflightRequests)
    }

    @Test func pauseDisconnectsKeepsLocalOptimisticUpdatesAndResumeReconnects() async throws {
        let client = try Backend.client()
        let channel = Backend.channel()
        let args = ChannelArgs(channel: channel)

        let count = await MainActor.run { client.observe(Functions.count, args) }
        try await waitUntil { count.value == 0 }
        try await withTimeout {
            for await details in client.connectionDetailsStream() where details.isWebSocketConnected {
                return
            }
        }

        // Pause: WebSocket closes cleanly and isPaused flips to true.
        client.pause()
        try await withTimeout {
            for await details in client.connectionDetailsStream()
                where details.isPaused && !details.isWebSocketConnected
            {
                return
            }
        }

        // While paused, an optimistic mutation still updates the UI immediately
        // and queues for delivery upon resume.
        let sendTask = Task {
            try await client.mutation(Functions.send, SendArgs(channel: channel, body: "queued-while-paused")) { store in
                try store.setQuery(Functions.count, args, 99)
            }
        }
        try await waitUntil { count.value == 99 }
        #expect(client.connectionDetails.hasInflightRequests)
        #expect(client.connectionDetails.isPaused)

        // Resume: reconnects immediately and flushes the queued mutation!
        client.resume()
        _ = try await sendTask.value
        try await waitUntil { count.value == 1 }
        try await withTimeout {
            for await details in client.connectionDetailsStream()
                where details.isWebSocketConnected && !details.isPaused
            {
                return
            }
        }
        #expect(!client.connectionDetails.hasInflightRequests)
    }

    @Test func reconnectIfNeededTriggersForceRefreshOnAuthProvider() async throws {
        let client = try Backend.client()
        let calls = RefreshCalls()

        await client.setAuth { forceRefresh in
            calls.record(forceRefresh)
            return nil
        }

        try await withTimeout {
            while calls.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await withTimeout {
            for await details in client.connectionDetailsStream() where details.isWebSocketConnected {
                return
            }
        }
        #expect(calls.values == [false])

        // Trigger explicit reconnect: auth provider must be called again with forceRefresh == true!
        client.reconnectIfNeeded(reason: "TestRecovery")
        try await withTimeout {
            while !calls.values.contains(true) { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await withTimeout {
            for await details in client.connectionDetailsStream() where details.isWebSocketConnected {
                return
            }
        }
        #expect(calls.values.contains(true))
        #expect(try await client.query(Functions.noArgs) == "no arguments")
    }

    @Test func offlineClientIncrementsConnectionRetries() async throws {
        let client = try ConvexClient(
            deploymentURL: "http://127.0.0.1:9",
            autoReconnectOnNetworkChange: false
        )
        try await withTimeout(5) {
            for await details in client.connectionDetailsStream() where details.connectionRetries >= 1 {
                return
            }
        }
        let details = client.connectionDetails
        #expect(!details.isWebSocketConnected)
        #expect(!details.hasEverConnected)
        #expect(details.connectionRetries >= 1)
    }
}

private final class RefreshCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record(_ value: Bool) { lock.withLock { recorded.append(value) } }
}
