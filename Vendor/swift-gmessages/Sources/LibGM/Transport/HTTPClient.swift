import Foundation
import GMProto
@preconcurrency import SwiftProtobuf

import CommonCrypto

/// HTTP client for Google Messages RPC endpoints.
public actor GMHTTPClient {
    public enum Encoding: Sendable {
        case protobuf
        case pblite

        var contentType: String {
            switch self {
            case .protobuf: return GMConstants.contentTypeProtobuf
            case .pblite: return GMConstants.contentTypePBLite
            }
        }
    }

    /// What to do when a request fails without an answer from the server.
    public enum RetryPolicy: Sendable {
        case always
        /// Only when the request certainly never left the device.
        case onlyIfNotSent
    }

    private var session: URLSession
    /// The long poll gets its own session: it stays open for many minutes, so the ordinary limits
    /// would cut it off.
    private var streamSession: URLSession
    private let authData: AuthData
    private var proxyURL: URL?

    public init(authData: AuthData, proxyURL: URL? = nil) {
        self.authData = authData
        self.proxyURL = proxyURL
        self.session = Self.makeSession(proxyURL: proxyURL)
        self.streamSession = Self.makeSession(proxyURL: proxyURL, forStream: true)
    }

    init(authData: AuthData, session: URLSession) {
        self.authData = authData
        self.proxyURL = nil
        self.session = session
        self.streamSession = session
    }

    public func setProxy(_ url: URL?) {
        self.proxyURL = url
        self.session.finishTasksAndInvalidate()
        self.streamSession.invalidateAndCancel()
        self.session = Self.makeSession(proxyURL: url)
        self.streamSession = Self.makeSession(proxyURL: url, forStream: true)
    }

    // MARK: - High-level helpers

    private static func makeSession(proxyURL: URL?, forStream: Bool = false) -> URLSession {
        let config = URLSessionConfiguration.default
        // For the stream this is the longest silence allowed; Google sends regular heartbeats.
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = forStream ? 60 * 60 : 300
        // `AuthData` holds the cookies, and they are added to each request by hand.
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil

        if let proxy = proxyURL {
            let host = proxy.host ?? ""
            let port = proxy.port ?? 8080

            #if os(macOS)
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: true,
                kCFNetworkProxiesHTTPProxy: host,
                kCFNetworkProxiesHTTPPort: port,
                kCFNetworkProxiesHTTPSEnable: true,
                kCFNetworkProxiesHTTPSProxy: host,
                kCFNetworkProxiesHTTPSPort: port,
            ]
            #else
            // CFNetwork proxy constants are unavailable on some Apple SDKs (for example watchOS),
            // but URLSession still accepts these string-based dictionary keys.
            config.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": host,
                "HTTPPort": port,
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": port,
            ]
            #endif
        }

        return URLSession(configuration: config)
    }

    public func post<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        url: String,
        encoding: Encoding,
        request: Request,
        response: Response.Type,
        accept: String = "*/*",
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 60,
        retry: RetryPolicy = .always
    ) async throws -> Response {
        let body = try encode(request, encoding: encoding)
        let (data, http) = try await send(
            url: url,
            method: "POST",
            contentType: encoding.contentType,
            accept: accept,
            body: body,
            timeout: timeout,
            retry: retry,
            extraHeaders: extraHeaders
        )
        return try decodeResponse(data, contentType: http.value(forHTTPHeaderField: "Content-Type"), as: response)
    }

    public func postNoResponse<Request: SwiftProtobuf.Message>(
        url: String,
        encoding: Encoding,
        request: Request,
        accept: String = "*/*"
    ) async throws {
        let body = try encode(request, encoding: encoding)
        _ = try await send(
            url: url,
            method: "POST",
            contentType: encoding.contentType,
            accept: accept,
            body: body,
            timeout: 60
        )
    }

    public func openStream<Request: SwiftProtobuf.Message>(
        url: String,
        encoding: Encoding,
        request: Request,
        accept: String = "*/*",
        timeout: TimeInterval = 60
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let body = try encode(request, encoding: encoding)
        let url = URL(string: url)!

        var req = await makeRequest(
            url: url,
            method: "POST",
            contentType: encoding.contentType,
            accept: accept,
            body: body
        )
        req.timeoutInterval = timeout

        let (bytes, resp) = try await streamSession.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GMHTTPError.invalidResponse
        }
        try await updateCookies(from: http)

        guard (200...299).contains(http.statusCode) else {
            // Note: body is streamed; callers should treat non-2xx as fatal.
            throw GMHTTPError.httpError(statusCode: http.statusCode, body: nil)
        }

        return (bytes, http)
    }

    /// Fetch the Messages for Web config (`/web/config`).
    ///
    /// This isn't required for core operation, but is useful for parity with Go libgm
    /// and to discover the server's reported client version/device ID.
    public func fetchConfig() async throws -> Config_Config {
        let url = URL(string: GMConstants.configURL)!

        // Match Go libgm: use relay-like headers, but treat as same-origin and omit `x-user-agent` + `origin`.
        var req = await makeRequest(
            url: url,
            method: "GET",
            contentType: "",
            accept: "*/*",
            body: Data()
        )
        req.setValue("same-origin", forHTTPHeaderField: "sec-fetch-site")
        req.setValue(nil, forHTTPHeaderField: "x-user-agent")
        req.setValue(nil, forHTTPHeaderField: "origin")

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GMHTTPError.invalidResponse
        }

        try await updateCookies(from: http)

        guard (200...299).contains(http.statusCode) else {
            throw GMHTTPError.httpError(statusCode: http.statusCode, body: data)
        }

        return try decodeResponse(
            data,
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            as: Config_Config.self
        )
    }

    // MARK: - Core request sending

    private func send(
        url: String,
        method: String,
        contentType: String,
        accept: String,
        body: Data,
        timeout: TimeInterval,
        retry: RetryPolicy = .always,
        extraHeaders: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        var req = await makeRequest(
            url: URL(string: url)!,
            method: method,
            contentType: contentType,
            accept: accept,
            body: body,
            extraHeaders: extraHeaders
        )
        req.timeoutInterval = timeout

        for attempt in 1...3 {
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw GMHTTPError.invalidResponse
                }

                try await updateCookies(from: http)

                if http.statusCode >= 500, attempt < 3, retry == .always {
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    if let response = try? decodeResponse(
                        data,
                        contentType: http.value(forHTTPHeaderField: "Content-Type"),
                        as: Authentication_ErrorResponse.self
                    ), !response.message.isEmpty {
                        throw GMHTTPError.requestError(
                            statusCode: http.statusCode,
                            body: data,
                            response: response
                        )
                    }
                    throw GMHTTPError.httpError(statusCode: http.statusCode, body: data)
                }
                return (data, http)
            } catch let error as URLError
                where attempt < 3 && error.code != .cancelled && (retry == .always || error.requestWasNeverSent)
            {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
        }
        throw GMHTTPError.invalidResponse
    }

    private func makeRequest(
        url: URL,
        method: String,
        contentType: String,
        accept: String,
        body: Data,
        extraHeaders: [String: String] = [:]
    ) async -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body

        // Headers mimic Messages for Web.
        req.setValue(GMConstants.secCHUA, forHTTPHeaderField: "sec-ch-ua")
        req.setValue(GMConstants.xUserAgent, forHTTPHeaderField: "x-user-agent")
        req.setValue(GMConstants.googleAPIKey, forHTTPHeaderField: "x-goog-api-key")
        if !contentType.isEmpty {
            req.setValue(contentType, forHTTPHeaderField: "content-type")
        }
        req.setValue(GMConstants.secCHUAMobile, forHTTPHeaderField: "sec-ch-ua-mobile")
        req.setValue(GMConstants.userAgent, forHTTPHeaderField: "user-agent")
        req.setValue("\"\(GMConstants.secCHUAPlatform)\"", forHTTPHeaderField: "sec-ch-ua-platform")
        req.setValue(accept, forHTTPHeaderField: "accept")
        req.setValue(GMConstants.messagesBaseURL, forHTTPHeaderField: "origin")
        req.setValue("cross-site", forHTTPHeaderField: "sec-fetch-site")
        req.setValue("cors", forHTTPHeaderField: "sec-fetch-mode")
        req.setValue("empty", forHTTPHeaderField: "sec-fetch-dest")
        req.setValue("\(GMConstants.messagesBaseURL)/", forHTTPHeaderField: "referer")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "accept-language")

        // Cookies + SAPISIDHASH (if available).
        await self.addCookiesAndAuth(to: &req)

        // Per-request overrides (e.g. the browser's real User-Agent for the BotGuard token).
        for (name, value) in extraHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }

        return req
    }

    private func encode(_ msg: any SwiftProtobuf.Message, encoding: Encoding) throws -> Data {
        switch encoding {
        case .protobuf:
            return try msg.serializedData()
        case .pblite:
            return try PBLite.marshal(msg)
        }
    }

    private func decodeResponse<Response: SwiftProtobuf.Message>(
        _ data: Data,
        contentType: String?,
        as type: Response.Type
    ) throws -> Response {
        // contentType may include charset, etc.
        let mimeType: String
        if let contentType {
            mimeType = contentType.split(separator: ";", maxSplits: 1).first.map(String.init) ?? contentType
        } else {
            mimeType = ""
        }

        switch mimeType {
        case GMConstants.contentTypeProtobuf:
            return try Response(serializedBytes: data)
        case GMConstants.contentTypePBLite, "text/plain":
            return try PBLite.unmarshal(data, as: Response.self)
        default:
            // Best-effort: try protobuf first, then pblite.
            if let decoded = try? Response(serializedBytes: data) {
                return decoded
            }
            return try PBLite.unmarshal(data, as: Response.self)
        }
    }

    // MARK: - Cookies / SAPISIDHASH

    private func addCookiesAndAuth(to request: inout URLRequest) async {
        let cookies = await authData.cookies
        if cookies.isEmpty { return }

        let cookieString = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        request.setValue(cookieString, forHTTPHeaderField: "cookie")

        if let sapisid = cookies["SAPISID"] ?? cookies["__Secure-1PAPISID"] {
            let auth = sapisidHash(origin: GMConstants.messagesBaseURL, sapisid: sapisid)
            request.setValue(auth, forHTTPHeaderField: "authorization")
        }
    }

    private func sapisidHash(origin: String, sapisid: String) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        let input = "\(ts) \(sapisid) \(origin)"
        let inputData = Data(input.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        inputData.withUnsafeBytes {
            _ = CC_SHA1($0.baseAddress, CC_LONG(inputData.count), &hash)
        }
        let hashString = hash.map { String(format: "%02x", $0) }.joined()
        return "SAPISIDHASH \(ts)_\(hashString)"
    }

    private func updateCookies(from http: HTTPURLResponse) async throws {
        guard let headerFields = http.allHeaderFields as? [String: String],
              let url = http.url else { return }
        let responseCookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
        for cookie in responseCookies {
            // Don't store the placeholder values used for deleting cookies.
            if cookie.value.isEmpty { continue }
            if let expires = cookie.expiresDate, expires <= Date() { continue }
            await authData.setCookie(cookie.name, value: cookie.value)
        }
    }
}

extension URLError {
    /// The connection failed before anything could be sent.
    public var requestWasNeverSent: Bool {
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }
}

/// HTTP client errors
public enum GMHTTPError: Error, LocalizedError {
    case invalidResponse
    case httpError(statusCode: Int, body: Data?)
    case requestError(statusCode: Int, body: Data?, response: Authentication_ErrorResponse)

    public var isPermissionDenied: Bool {
        if case .requestError(_, _, let response) = self { return response.type == 7 }
        return false
    }

    /// Google's specific error code, or nil if the response didn't include one. 49 means it wants
    /// proof that the request came from its own web client.
    ///
    /// The body looks like `[7, "message", [["type.googleapis.com/...TachyonError", [49]]]]`.
    public var googleErrorCode: Int? {
        guard case .requestError(_, let body?, _) = self,
              let root = try? JSONSerialization.jsonObject(with: body) as? [Any],
              root.count > 2, let details = root[2] as? [Any] else { return nil }
        for case let detail as [Any] in details where detail.count > 1 {
            guard (detail[0] as? String)?.hasSuffix(".TachyonError") == true,
                  let code = (detail[1] as? [Any])?.first else { continue }
            // 64-bit numbers may be sent as strings.
            if let number = code as? Int { return number }
            if let text = code as? String { return Int(text) }
        }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid HTTP response"
        case .httpError(let statusCode, _):
            return "HTTP error: \(statusCode)"
        case .requestError(let statusCode, _, let response):
            return response.message.isEmpty ? "HTTP error: \(statusCode)" : response.message
        }
    }
}
