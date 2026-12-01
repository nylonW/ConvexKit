import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// HTTP method for calling Convex HTTP Actions.
public enum HTTPMethod: String, Sendable, Hashable {
    case GET
    case POST
    case PUT
    case PATCH
    case DELETE
}

/// Request body for a Convex HTTP Action call.
public enum HTTPBody: Sendable {
    case data(Data)
    case file(URL)
}

/// Upload progress reported while sending bytes to Convex storage or an HTTP Action.
public struct UploadProgress: Sendable, Hashable {
    public let bytesSent: Int64
    public let totalBytesExpected: Int64

    public init(bytesSent: Int64, totalBytesExpected: Int64) {
        self.bytesSent = bytesSent
        self.totalBytesExpected = totalBytesExpected
    }

    /// Fraction completed in `0.0...1.0` (`0` when total expected bytes is unknown).
    public var fractionCompleted: Double {
        guard totalBytesExpected > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytesExpected)))
    }
}

/// Non-2xx response returned by a Convex HTTP Action or storage upload endpoint.
public struct ConvexHTTPError: Error, Sendable, Hashable, LocalizedError {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }

    public var bodyText: String? {
        String(data: body, encoding: .utf8)
    }

    public var errorDescription: String? {
        if let text = bodyText, !text.isEmpty {
            return "HTTP \(statusCode): \(text)"
        }
        return "HTTP \(statusCode)"
    }
}

/// Response returned by Convex's `generateUploadUrl` upload endpoint.
public struct StorageUploadResponse: Codable, Hashable, Sendable {
    public let storageId: String

    public init(storageId: String) {
        self.storageId = storageId
    }
}

extension ConvexClient {
    /// Derives the default HTTP Actions base URL from a Convex deployment URL.
    ///
    /// - Replaces `.convex.cloud` with `.convex.site`.
    /// - For local open-source Convex dev servers on `localhost:3210` or
    ///   `127.0.0.1:3210`, maps to port `3211` (the local site port).
    /// - Otherwise returns `deploymentURL` unchanged.
    public static func deriveHTTPActionsURL(from deploymentURL: URL) -> URL {
        guard var components = URLComponents(url: deploymentURL, resolvingAgainstBaseURL: false) else {
            return deploymentURL
        }
        if let host = components.host {
            if host.hasSuffix(".convex.cloud") {
                components.host = String(host.dropLast(".convex.cloud".count)) + ".convex.site"
            } else if (host == "127.0.0.1" || host == "localhost"), components.port == 3210 {
                components.port = 3211
            }
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url ?? deploymentURL
    }

    // MARK: Convex File Storage Uploads

    /// Uploads raw bytes to a Convex storage upload URL returned by
    /// `ctx.storage.generateUploadUrl()`, returning the resulting `storageId`.
    public func uploadData(
        _ data: Data,
        to uploadURL: URL,
        contentType: String = "application/octet-stream",
        headers: [String: String] = [:],
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String {
        var request = URLRequest(url: uploadURL)
        request.httpMethod = HTTPMethod.POST.rawValue
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (responseData, response) = try await performUpload(
            request: request,
            body: .data(data),
            session: session,
            onProgress: onProgress
        )
        try validateHTTPStatus(response: response, body: responseData)
        return try JSONDecoder().decode(StorageUploadResponse.self, from: responseData).storageId
    }

    /// Uploads raw bytes to a Convex storage upload URL string, returning the
    /// resulting `storageId`.
    public func uploadData(
        _ data: Data,
        to uploadURLString: String,
        contentType: String = "application/octet-stream",
        headers: [String: String] = [:],
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String {
        guard let url = URL(string: uploadURLString) else {
            throw ConvexClientError(message: "Invalid upload URL: \(uploadURLString)")
        }
        return try await uploadData(
            data,
            to: url,
            contentType: contentType,
            headers: headers,
            session: session,
            onProgress: onProgress
        )
    }

    /// Uploads a local file to a Convex storage upload URL returned by
    /// `ctx.storage.generateUploadUrl()`, returning the resulting `storageId`.
    public func uploadFile(
        at fileURL: URL,
        to uploadURL: URL,
        contentType: String = "application/octet-stream",
        headers: [String: String] = [:],
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String {
        var request = URLRequest(url: uploadURL)
        request.httpMethod = HTTPMethod.POST.rawValue
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (responseData, response) = try await performUpload(
            request: request,
            body: .file(fileURL),
            session: session,
            onProgress: onProgress
        )
        try validateHTTPStatus(response: response, body: responseData)
        return try JSONDecoder().decode(StorageUploadResponse.self, from: responseData).storageId
    }

    /// Uploads a local file to a Convex storage upload URL string, returning
    /// the resulting `storageId`.
    public func uploadFile(
        at fileURL: URL,
        to uploadURLString: String,
        contentType: String = "application/octet-stream",
        headers: [String: String] = [:],
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> String {
        guard let url = URL(string: uploadURLString) else {
            throw ConvexClientError(message: "Invalid upload URL: \(uploadURLString)")
        }
        return try await uploadFile(
            at: fileURL,
            to: url,
            contentType: contentType,
            headers: headers,
            session: session,
            onProgress: onProgress
        )
    }

    // MARK: Custom Convex HTTP Actions

    /// Calls a Convex HTTP Action at `path` (relative to ``httpActionsURL``)
    /// and decodes its JSON response as `Response`.
    public func httpAction<Response: Decodable & Sendable>(
        _ path: String,
        method: HTTPMethod = .POST,
        headers: [String: String] = [:],
        body: HTTPBody? = nil,
        responseType: Response.Type = Response.self,
        decoder: JSONDecoder = JSONDecoder(),
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> Response {
        let (data, _) = try await httpActionData(
            path,
            method: method,
            headers: headers,
            body: body,
            session: session,
            onProgress: onProgress
        )
        return try decoder.decode(Response.self, from: data)
    }

    /// Calls a Convex HTTP Action at `path` (relative to ``httpActionsURL``)
    /// and returns the raw response body and `HTTPURLResponse`.
    ///
    /// Throws ``ConvexHTTPError`` when the status code is outside `200...299`.
    public func httpActionData(
        _ path: String,
        method: HTTPMethod = .POST,
        headers: [String: String] = [:],
        body: HTTPBody? = nil,
        session: URLSession = .shared,
        onProgress: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let targetURL = try resolveHTTPActionURL(path: path)
        var request = URLRequest(url: targetURL)
        request.httpMethod = method.rawValue
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response): (Data, URLResponse)
        if let body {
            (data, response) = try await performUpload(
                request: request,
                body: body,
                session: session,
                onProgress: onProgress
            )
        } else {
            (data, response) = try await performDataRequest(request: request, session: session)
        }
        let httpResponse = try validateHTTPStatus(response: response, body: data)
        return (data, httpResponse)
    }

    private func resolveHTTPActionURL(path: String) throws -> URL {
        if let absolute = URL(string: path), absolute.scheme != nil {
            return absolute
        }
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: normalized, relativeTo: httpActionsURL)?.absoluteURL else {
            throw ConvexClientError(message: "Invalid HTTP action path: \(path)")
        }
        return url
    }

    @discardableResult
    private func validateHTTPStatus(response: URLResponse, body: Data) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw ConvexClientError(message: "Expected an HTTP response from \(response.url?.absoluteString ?? "server").")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ConvexHTTPError(statusCode: http.statusCode, body: body)
        }
        return http
    }
}

// MARK: - Platform-specific URLSession execution

private func performDataRequest(
    request: URLRequest,
    session: URLSession
) async throws -> (Data, URLResponse) {
    #if !canImport(FoundationNetworking)
    return try await session.data(for: request)
    #else
    return try await withCheckedThrowingContinuation { continuation in
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                continuation.resume(throwing: error)
            } else if let response {
                continuation.resume(returning: (data ?? Data(), response))
            } else {
                continuation.resume(throwing: ConvexClientError(message: "HTTP request failed without a response."))
            }
        }
        task.resume()
    }
    #endif
}

private func performUpload(
    request: URLRequest,
    body: HTTPBody,
    session: URLSession,
    onProgress: (@Sendable (UploadProgress) -> Void)?
) async throws -> (Data, URLResponse) {
    #if !canImport(FoundationNetworking)
    let delegate = onProgress.map { UploadProgressDelegate(onProgress: $0) }
    switch body {
    case .data(let data):
        return try await session.upload(for: request, from: data, delegate: delegate)
    case .file(let fileURL):
        return try await session.upload(for: request, fromFile: fileURL, delegate: delegate)
    }
    #else
    let expectedSize: Int64
    switch body {
    case .data(let data):
        expectedSize = Int64(data.count)
    case .file(let fileURL):
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        expectedSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
    return try await withCheckedThrowingContinuation { continuation in
        let completion: @Sendable (Data?, URLResponse?, (any Error)?) -> Void = { data, response, error in
            if let error {
                continuation.resume(throwing: error)
            } else if let response {
                if expectedSize > 0 {
                    onProgress?(UploadProgress(bytesSent: expectedSize, totalBytesExpected: expectedSize))
                }
                continuation.resume(returning: (data ?? Data(), response))
            } else {
                continuation.resume(throwing: ConvexClientError(message: "Upload failed without a response."))
            }
        }
        let task: URLSessionUploadTask
        switch body {
        case .data(let data):
            task = session.uploadTask(with: request, from: data, completionHandler: completion)
        case .file(let fileURL):
            task = session.uploadTask(with: request, fromFile: fileURL, completionHandler: completion)
        }
        task.resume()
    }
    #endif
}

#if !canImport(FoundationNetworking)
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let onProgress: @Sendable (UploadProgress) -> Void

    init(onProgress: @escaping @Sendable (UploadProgress) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(UploadProgress(bytesSent: totalBytesSent, totalBytesExpected: totalBytesExpectedToSend))
    }
}
#endif
