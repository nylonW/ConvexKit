import ConvexKit
import Foundation
import Testing

/// The deployment the integration tests run against, which
/// `scripts/test-backend.sh start` serves. Without `CONVEXKIT_TEST_URL` the
/// integration tests are skipped.
enum Backend {
    static let url = ProcessInfo.processInfo.environment["CONVEXKIT_TEST_URL"]
    static var isAvailable: Bool { url != nil }

    static func client() throws -> ConvexClient {
        try ConvexClient(deploymentURL: try #require(url))
    }

    /// A channel no other test uses, so tests don't see each other's data.
    static func channel() -> String { "test-\(UUID().uuidString)" }
}

// The functions in TestBackend/convex, declared by hand. GeneratedAPITests
// uses the generated declarations instead.

struct Message: Codable, Hashable, Sendable {
    var _id: Id<Message>
    var _creationTime: Date
    var channel: String
    var body: String
    var author: String?
}

struct ChannelArgs: Codable, Hashable, Sendable {
    var channel: String
}

struct SendArgs: Codable, Hashable, Sendable {
    var channel: String
    var body: String
    var author: String?
}

struct SendManyArgs: Codable, Hashable, Sendable {
    var channel: String
    var bodies: [String]
}

enum Functions {
    static let list = QueryReference<ChannelArgs, [Message]>("messages:list")
    static let count = QueryReference<ChannelArgs, Int>("messages:count")
    static let send = MutationReference<SendArgs, Id<Message>>("messages:send")
    static let sendForbidden = MutationReference<SendArgs, ConvexNull>("messages:sendForbidden")
    static let sendBroken = MutationReference<SendArgs, ConvexNull>("messages:sendBroken")
    static let noArgs = QueryReference<NoArgs, String>("types:noArgs")
    static let page = PaginatedQueryReference<ChannelArgs, Message>("messages:page")
    static let sendMany = MutationReference<SendManyArgs, ConvexNull>("messages:sendMany")
}

extension Message {
    /// A message as an optimistic update would make it up, before the server
    /// has assigned an ID.
    static func placeholder(channel: String, body: String) -> Message {
        Message(_id: Id("placeholder"), _creationTime: Date(timeIntervalSince1970: 0), channel: channel, body: body)
    }
}

struct TimedOut: Error {}

/// Runs `operation`, and fails if it takes longer than `seconds`.
func withTimeout<T: Sendable>(
    _ seconds: Double = 10, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TimedOut()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Waits until `condition` holds on the main actor.
@MainActor
func waitUntil(_ seconds: Double = 10, _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Collects what a sequence produces, so a test can wait for a value and
/// then look at everything that came before it.
final class Recorder<Element: Sendable>: Sendable {
    private let state = Mutex()
    private let task: Task<Void, Never>

    private final class Mutex: @unchecked Sendable {
        let lock = NSLock()
        var elements: [Element] = []
        var failure: (any Error)?
    }

    init<S: AsyncSequence & Sendable>(_ sequence: S) where S.Element == Element {
        let state = state
        task = Task {
            do {
                for try await element in sequence {
                    state.lock.withLock { state.elements.append(element) }
                }
            } catch {
                state.lock.withLock { state.failure = error }
            }
        }
    }

    deinit { task.cancel() }

    var elements: [Element] { state.lock.withLock { state.elements } }
    var failure: (any Error)? { state.lock.withLock { state.failure } }

    /// Waits until the sequence has produced an element `matches` accepts,
    /// and returns everything produced up to then.
    @discardableResult
    func wait(_ seconds: Double = 10, until matches: @Sendable (Element) -> Bool) async throws -> [Element] {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            let elements = elements
            if let index = elements.firstIndex(where: matches) {
                return Array(elements[...index])
            }
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits until the sequence has produced `count` elements, and returns
    /// them.
    func wait(_ seconds: Double = 10, forCount count: Int) async throws -> [Element] {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            let elements = elements
            if elements.count >= count { return Array(elements[..<count]) }
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits until the sequence has ended by throwing, and returns the error.
    func waitForFailure(_ seconds: Double = 10) async throws -> any Error {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            if let failure { return failure }
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
