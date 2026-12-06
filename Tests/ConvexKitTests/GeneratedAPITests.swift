import ConvexKit
import Foundation
import Testing

/// Calls the test backend through the generated declarations in
/// Generated/API.swift.
@Suite(.enabled(if: Backend.isAvailable))
struct GeneratedAPITests {
    let client: ConvexClient
    let channel = Backend.channel()

    init() throws {
        client = try Backend.client()
    }

    @Test func functionsAreCalledWithTheirGeneratedTypes() async throws {
        let id = try await client.mutation(API.messages.send, .init(author: "ada", body: "hello", channel: channel))
        let messages: [API.Doc.messages] = try await client.query(API.messages.list, .init(channel: channel))
        #expect(messages.map(\.id) == [id])
        #expect(messages[0].author == "ada")
        #expect(try await client.query(API.messages.count, .init(channel: channel)) == 1)

        try await client.mutation(API.messages.remove, .init(id: id))
        #expect(try await client.query(API.messages.list, .init(channel: channel)).isEmpty)

        #expect(try await client.query(API.types.noArgs) == "no arguments")
        #expect(try await client.action(API.types.greet, .init(name: "Ada")) == "Hello, Ada!")
        #expect(try await client.mutation(API.types.increment, .init(by: 5, name: channel)) == 5)
    }

    @Test func everyKindOfValidatorRoundTrips() async throws {
        typealias Value = API.types.EchoArgs.Value
        for (nullable, optional, shape) in [
            ("set", "set", Value.Shape.circle(.init(radius: 2))),
            (nil, nil, Value.Shape.square(.init(side: 3))),
        ] {
            let value = Value(
                anything: ["free": [1, "form", nil]],
                array: [1, 2.5],
                boolean: true,
                bytes: Data([1, 2, 3]),
                int64: .max,
                null: ConvexNull(),
                nullable: nullable,
                number: -0.5,
                object: .init(nested: "inner"),
                optional: optional,
                record: ["a": 1, "b": 2],
                shape: shape,
                status: .archived,
                string: "text"
            )
            // The server validates the arguments and what it returns, so
            // this also checks that the generated types encode what the
            // validators expect: a null where a field must be present, and
            // nothing where it's optional.
            let echoed = try await client.query(API.types.echo, .init(value: value))
            #expect(try ConvexValue(encoding: echoed) == ConvexValue(encoding: value))
            #expect(echoed.int64 == .max)
            #expect(echoed.status == .archived)
            #expect(echoed.nullable == nullable)
            #expect(echoed.optional == optional)
            switch (echoed.shape, shape) {
            case (.circle(let a), .circle(let b)): #expect(a.radius == b.radius)
            case (.square(let a), .square(let b)): #expect(a.side == b.side)
            default: Issue.record("The shape changed: \(echoed.shape)")
            }
        }
    }

    @Test func taggedUnionsAndNumberLiteralsRoundTrip() async throws {
        typealias Value = API.types.EchoTaggedArgs.Value
        let values: [Value] = [
            .init(level: ._1, result: .okFalse(.init(error: .init(message: "Down"))), sent: .okTrue(.init())),
            .init(level: ._2_5, result: .cancelled(.init()), sent: .okFalse(.init(message: "No"))),
            .init(level: .minus1, result: .found(.init(name: "Ladybird")), sent: .okTrue(.init())),
        ]
        for value in values {
            // The server checks the arguments, `contract: 2` among them, and
            // what it returns against the validators.
            let echoed = try await client.query(API.types.echoTagged, .init(value: value))
            #expect(try ConvexValue(encoding: echoed) == ConvexValue(encoding: value))
        }
    }

    @Test func optimisticUpdatesUseTheGeneratedTypes() async throws {
        let args = API.messages.ListArgs(channel: channel)
        let results = Recorder(client.subscribe(API.messages.list, args))
        try await results.wait { $0.isEmpty }

        let id = try await client.mutation(API.messages.send, .init(body: "hello", channel: channel)) { store in
            guard var messages = try store.getQuery(API.messages.list, args) else { return }
            messages.append(.init(_id: Id("made up"), _creationTime: 0, body: "hello", channel: args.channel))
            try store.setQuery(API.messages.list, args, messages)
        }
        let seen = try await results.wait { $0.first?.id == id }
        #expect(seen.map { $0.map(\.id) } == [[], [Id("made up")], [id]])
    }
}

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct GeneratedPaginationTests {
    @Test func aPaginatedQueryHasTypedItemsAndNoPaginationOptions() async throws {
        let client = try Backend.client()
        let channel = Backend.channel()
        try await client.mutation(API.messages.sendMany, .init(bodies: ["a", "b", "c"], channel: channel))

        let messages = client.paginate(API.messages.typedPage, .init(channel: channel), initialNumItems: 2)
        try await waitUntil { messages.status == .canLoadMore }
        let first: API.Doc.messages = try #require(messages.results.first)
        #expect(first.body == "c")
        messages.loadMore(2)
        try await waitUntil { messages.status == .exhausted }
        #expect(messages.results.map(\.body) == ["c", "b", "a"])
    }
}
