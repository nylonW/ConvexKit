import ConvexKit
import Foundation
import Testing

@Suite(.enabled(if: Backend.isAvailable))
@MainActor
struct AuthEndToEndTests {
    struct Identity: Decodable, Equatable, Sendable {
        var subject: String
        var issuer: String
        var tokenIdentifier: String
        var name: String?
    }

    struct SignArgs: Encodable, Sendable {
        var subject: String
        var name: String?
        var expiresInSeconds: Int?
    }

    let whoami = QueryReference<NoArgs, Identity?>("auth:whoami")
    let requireAuth = QueryReference<NoArgs, String>("auth:requireAuth")
    let signTestToken = ActionReference<SignArgs, String>("authSigner:signTestToken")

    @Test func setAuthTokenAuthenticatesAndClearAuthSignsOut() async throws {
        let client = try Backend.client()

        // Unauthenticated initially.
        #expect(try await client.query(whoami) == nil)
        await #expect(throws: ConvexError.self) {
            _ = try await client.query(requireAuth)
        }

        // Sign a real RS256 JWT and authenticate via setAuth(token:).
        let token = try await client.action(signTestToken, SignArgs(subject: "user-42", name: "Ada"))
        let observed = await MainActor.run { client.observe(whoami) }
        try await waitUntil { !observed.isLoading && observed.value == .some(nil) }

        await client.setAuth(token: token)
        try await waitUntil { observed.value??.subject == "user-42" }
        #expect(observed.value??.issuer == "https://test.convexkit.local")
        #expect(observed.value??.name == "Ada")
        #expect(try await client.query(requireAuth) == "user-42")

        // Signing out clears identity on live subscriptions and queries.
        await client.clearAuth()
        try await waitUntil { observed.value == .some(nil) }
        #expect(try await client.query(whoami) == nil)
    }

    @Test func setAuthTokenProviderRefreshesOnReconnectAndRecoversFromExpiredToken() async throws {
        let signer = try Backend.client()
        let expiredToken = try await signer.action(
            signTestToken,
            SignArgs(subject: "user-expired", expiresInSeconds: -120)
        )
        let freshToken = try await signer.action(
            signTestToken,
            SignArgs(subject: "user-recovered", name: "Grace", expiresInSeconds: 300)
        )

        let client = try Backend.client()
        let flags = ForceRefreshLog()

        // First call (forceRefresh == false) supplies an expired JWT;
        // reconnect call (forceRefresh == true) supplies a fresh valid JWT.
        await client.setAuth { forceRefresh in
            flags.record(forceRefresh)
            return forceRefresh ? freshToken : expiredToken
        }

        let observed = await MainActor.run { client.observe(whoami) }
        try await withTimeout {
            while flags.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(flags.values.first == false)

        // Wait for connection and trigger reconnectIfNeeded() -> forces token refresh!
        try await withTimeout {
            for await details in client.connectionDetailsStream() where details.isWebSocketConnected {
                return
            }
        }
        client.reconnectIfNeeded(reason: "ExpiredTokenRecovery")

        try await waitUntil { observed.value??.subject == "user-recovered" }
        #expect(flags.values.contains(true))
        #expect(observed.value??.name == "Grace")
        #expect(try await client.query(requireAuth) == "user-recovered")
    }
}

private final class ForceRefreshLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record(_ value: Bool) { lock.withLock { recorded.append(value) } }
}
