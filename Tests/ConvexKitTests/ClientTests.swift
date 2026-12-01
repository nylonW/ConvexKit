import ConvexKit
import Foundation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
struct ClientTests {
    let client: ConvexClient
    let channel = Backend.channel()
    var args: ChannelArgs { ChannelArgs(channel: channel) }

    init() throws {
        client = try Backend.client()
    }

    @Test func queryFetchesAResultOnce() async throws {
        let id = try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello", author: "ada"))
        let messages = try await client.query(Functions.list, args)
        #expect(messages.map(\.body) == ["hello"])
        #expect(messages[0]._id == id)
        #expect(messages[0].author == "ada")
        // Convex set the creation time, to about now.
        #expect(abs(messages[0]._creationTime.timeIntervalSinceNow) < 60)
    }

    @Test func queryWithoutArguments() async throws {
        #expect(try await client.query(Functions.noArgs) == "no arguments")
    }

    @Test func subscribeProducesEachNewResult() async throws {
        let results = Recorder(client.subscribe(Functions.list, args))
        try await results.wait { $0.isEmpty }

        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "first"))
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "second"))
        let seen = try await results.wait { $0.count == 2 }
        #expect(seen.map { $0.map(\.body) } == [[], ["first"], ["first", "second"]])
    }

    @Test func mutationReturnsOnceSubscriptionsReflectIt() async throws {
        let results = Recorder(client.subscribe(Functions.count, args))
        try await results.wait { $0 == 0 }
        try await client.mutation(Functions.send, SendArgs(channel: channel, body: "hello"))
        // No waiting: the result is already there.
        #expect(results.elements.last == 1)
    }

    @Test func subscribingToTheSameQueryTwiceGivesBothTheResult() async throws {
        let first = Recorder(client.subscribe(Functions.count, args))
        try await first.wait { $0 == 0 }
        // The query has a result by now, which the second subscription gets
        // without anything new from the server.
        let second = Recorder(client.subscribe(Functions.count, args))
        try await second.wait { $0 == 0 }
    }

    @Test func aFailingQueryEndsSubscribeAndKeepsWatchGoing() async throws {
        let missing = QueryReference<ChannelArgs, Int>("messages:doesNotExist")
        let error = try await Recorder(client.subscribe(missing, args)).waitForFailure()
        #expect(error is ConvexFunctionError)

        let states = Recorder(client.watch(missing, args))
        let seen = try await states.wait { $0.error != nil }
        #expect(seen.last?.error is ConvexFunctionError)
    }

    @Test func aResultOfTheWrongTypeIsAnError() async throws {
        let wrong = QueryReference<ChannelArgs, String>("messages:count")
        await #expect(throws: DecodingError.self) { try await client.query(wrong, args) }
        let error = try await Recorder(client.subscribe(wrong, args)).waitForFailure()
        #expect(error is DecodingError)
    }

    @Test func argumentsThatArentAnObjectAreRejected() async throws {
        let bad = QueryReference<[String], Int>("messages:count")
        await #expect(throws: ConvexClientError.self) { try await client.query(bad, ["x"]) }
    }

    @Test func aConvexErrorCarriesItsData() async throws {
        struct Forbidden: Decodable, Equatable {
            var code: String
            var channel: String
        }
        do {
            try await client.mutation(Functions.sendForbidden, SendArgs(channel: channel, body: "x"))
            Issue.record("The mutation should have failed")
        } catch let error as ConvexError {
            #expect(try error.decodeData(Forbidden.self) == Forbidden(code: "forbidden", channel: channel))
        }
    }

    @Test func anyOtherFailureIsAFunctionError() async throws {
        do {
            try await client.mutation(Functions.sendBroken, SendArgs(channel: channel, body: "x"))
            Issue.record("The mutation should have failed")
        } catch let error as ConvexFunctionError {
            #expect(error.message.contains("this mutation is broken"))
        }
    }

    @Test func actionsRun() async throws {
        struct GreetArgs: Encodable, Sendable { var name: String }
        let greet = ActionReference<GreetArgs, String>("types:greet")
        #expect(try await client.action(greet, GreetArgs(name: "Ada")) == "Hello, Ada!")
    }

    @Test func int64sStayExact() async throws {
        struct IncrementArgs: Encodable, Sendable {
            var name: String
            var by: Int64
        }
        let increment = MutationReference<IncrementArgs, Int64>("types:increment")
        let big: Int64 = (1 << 60) + 1
        #expect(try await client.mutation(increment, IncrementArgs(name: channel, by: big)) == big)
        #expect(try await client.mutation(increment, IncrementArgs(name: channel, by: 1)) == big + 1)
    }

    @Test func everyKindOfValueRoundTrips() async throws {
        let echo = QueryReference<[String: ConvexValue], ConvexValue>("types:echoAny")
        let value: ConvexValue = [
            "null": nil,
            "int64": .int64(.min),
            "number": 1.5,
            "infinity": .float64(.infinity),
            "boolean": true,
            "string": "żółć 🎉",
            "bytes": .bytes(Data([0, 255, 127])),
            "array": [1, [2, [3]]],
            "object": ["nested": ["deeper": "value"]],
        ]
        #expect(try await client.query(echo, ["value": value]) == value)
    }

    @Test func connectionStateBecomesConnected() async throws {
        let client = client
        try await withTimeout {
            for await state in client.connectionStates() where state == .connected { return }
        }
        #expect(client.connectionState == .connected)
    }

    @Test func theTokenProviderIsAskedForAToken() async throws {
        let calls = Calls()
        // Returning nil means signed out, which this deployment accepts.
        await client.setAuth { forceRefresh in
            calls.add(forceRefresh)
            return nil
        }
        let calls2 = calls
        try await withTimeout {
            while calls2.values.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(calls.values == [false])
        #expect(try await client.query(Functions.noArgs) == "no arguments")
        await client.clearAuth()
        #expect(try await client.query(Functions.noArgs) == "no arguments")
    }

    @Test func anInvalidURLIsRejected() {
        #expect(throws: ConvexClientError.self) { try ConvexClient(deploymentURL: "not a url") }
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func add(_ value: Bool) { lock.withLock { recorded.append(value) } }
}
