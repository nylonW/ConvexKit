import ConvexKit
import Foundation
import Testing

// MARK: - Unit Tests (offline)

@Suite
struct HTTPActionsUnitTests {
    @Test func derivesConvexSiteURLFromConvexCloud() throws {
        let cloud = try #require(URL(string: "https://happy-animal-123.convex.cloud"))
        let site = ConvexClient.deriveHTTPActionsURL(from: cloud)
        #expect(site.absoluteString == "https://happy-animal-123.convex.site")

        let local = try #require(URL(string: "http://127.0.0.1:3210"))
        #expect(ConvexClient.deriveHTTPActionsURL(from: local).absoluteString == "http://127.0.0.1:3211")

        let custom = try #require(URL(string: "https://api.example.com/v1"))
        #expect(ConvexClient.deriveHTTPActionsURL(from: custom).absoluteString == "https://api.example.com")
    }

    @Test func explicitHTTPActionsURLOverridesDefault() throws {
        let customSite = try #require(URL(string: "https://custom.example.com"))
        let client = try ConvexClient(
            deploymentURL: "https://happy-animal-123.convex.cloud",
            httpActionsURL: customSite,
            autoReconnectOnNetworkChange: false
        )
        #expect(client.httpActionsURL == customSite)
    }

    @Test func uploadProgressComputesFractionSafely() {
        #expect(UploadProgress(bytesSent: 50, totalBytesExpected: 200).fractionCompleted == 0.25)
        #expect(UploadProgress(bytesSent: 50, totalBytesExpected: 0).fractionCompleted == 0)
        #expect(UploadProgress(bytesSent: 300, totalBytesExpected: 200).fractionCompleted == 1.0)
    }
}

// MARK: - Real-Backend Integration Tests

@Suite(.enabled(if: Backend.isAvailable))
struct HTTPActionsIntegrationTests {
    struct EchoResponse: Decodable, Equatable, Sendable {
        var method: String
        var body: String
        var header: String
        var length: Int
    }

    struct UploadEchoResponse: Decodable, Equatable, Sendable {
        var byteCount: Int
        var contentType: String
    }

    struct GetUrlArgs: Encodable, Sendable {
        var storageId: String
    }

    @Test func storageUploadDataAndFileRoundTripWithProgress() async throws {
        let client = try Backend.client()
        let generateUploadUrl = MutationReference<NoArgs, String>("files:generateUploadUrl")
        let getUrl = QueryReference<GetUrlArgs, String?>("files:getUrl")

        // 1. Upload raw Data with progress reporting.
        let uploadUrl1 = try await client.mutation(generateUploadUrl)
        let payload = Data("Hello Convex Storage!".utf8)
        let progress1 = ProgressRecorder()
        let storageId1 = try await client.uploadData(
            payload,
            to: uploadUrl1,
            contentType: "text/plain",
            onProgress: { progress1.record($0) }
        )
        #expect(!storageId1.isEmpty)

        let downloadUrlStr = try #require(try await client.query(getUrl, GetUrlArgs(storageId: storageId1)))
        let downloadUrl = try #require(URL(string: downloadUrlStr))
        let (downloaded, _) = try await URLSession.shared.data(from: downloadUrl)
        #expect(downloaded == payload)
        #expect(progress1.values.last?.bytesSent == Int64(payload.count))

        // 2. Upload from a file URL.
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("convexkit-upload-\(UUID().uuidString).bin")
        let fileBytes = Data(repeating: 0xAB, count: 4096)
        try fileBytes.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let uploadUrl2 = try await client.mutation(generateUploadUrl)
        let progress2 = ProgressRecorder()
        let storageId2 = try await client.uploadFile(
            at: tempFile,
            to: uploadUrl2,
            contentType: "application/octet-stream",
            onProgress: { progress2.record($0) }
        )
        #expect(!storageId2.isEmpty)
        let downloadUrl2Str = try #require(try await client.query(getUrl, GetUrlArgs(storageId: storageId2)))
        let (downloaded2, _) = try await URLSession.shared.data(from: try #require(URL(string: downloadUrl2Str)))
        #expect(downloaded2 == fileBytes)
        #expect(progress2.values.last?.bytesSent == Int64(fileBytes.count))
    }

    @Test func customHTTPActionsSupportHeadersBodiesFilesProgressAndErrors() async throws {
        let client = try Backend.client()

        // POST /echo with custom header + data body
        let echo: EchoResponse = try await client.httpAction(
            "/echo",
            method: .POST,
            headers: ["X-Test-Header": "swift-6"],
            body: .data(Data("ping-convex".utf8))
        )
        #expect(echo == EchoResponse(method: "POST", body: "ping-convex", header: "swift-6", length: 11))

        // PUT /upload-echo with file body + progress
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("convexkit-http-action-\(UUID().uuidString).txt")
        let fileData = Data(repeating: 65, count: 2048)
        try fileData.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let progress = ProgressRecorder()
        let uploadEcho: UploadEchoResponse = try await client.httpAction(
            "/upload-echo",
            method: .PUT,
            headers: ["Content-Type": "text/plain"],
            body: .file(tempFile),
            onProgress: { progress.record($0) }
        )
        #expect(uploadEcho == UploadEchoResponse(byteCount: 2048, contentType: "text/plain"))
        #expect(progress.values.last?.bytesSent == 2048)

        // GET /fail returns 418 -> throws ConvexHTTPError
        do {
            _ = try await client.httpActionData("/fail", method: .GET)
            Issue.record("Expected ConvexHTTPError for 418 response")
        } catch let error as ConvexHTTPError {
            #expect(error.statusCode == 418)
            #expect(error.bodyText == "intentional failure")
        }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [UploadProgress] = []
    var values: [UploadProgress] { lock.withLock { recorded } }
    func record(_ value: UploadProgress) { lock.withLock { recorded.append(value) } }
}
