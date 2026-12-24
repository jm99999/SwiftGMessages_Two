import Foundation
import GMCrypto
import GMProto

/// Keeps the Tachyon token fresh. Every request goes through this one actor, so several requests
/// that notice an old token at the same time share a single refresh.
actor TokenRefresher {
    private let authData: AuthData
    private let httpClient: GMHTTPClient
    private var onRefreshed: (@Sendable () async -> Void)?
    private var inFlight: (id: UUID, task: Task<Void, Error>)?

    init(authData: AuthData, httpClient: GMHTTPClient) {
        self.authData = authData
        self.httpClient = httpClient
    }

    func setOnRefreshed(_ callback: (@Sendable () async -> Void)?) {
        onRefreshed = callback
    }

    /// Refresh the token if it expires soon. A temporary failure is ignored while the current token
    /// is still usable.
    func ensureFresh() async throws {
        guard await authData.browser != nil, await authData.needsTokenRefresh else { return }
        do {
            try await refresh()
        } catch {
            if Self.isRejected(error) { throw GMClientError.loginRejected }
            if let expiry = await authData.tachyonExpiry, expiry > Date() { return }
            throw error
        }
    }

    /// Refresh the token now, joining a refresh that is already running.
    func refresh(pushKeys: PushKeys? = nil) async throws {
        if let running = inFlight {
            if pushKeys == nil {
                return try await running.task.value
            }
            _ = try? await running.task.value
        }
        guard await authData.browser != nil else { return }
        // Another caller may have started while this one was waiting.
        if pushKeys == nil, let running = inFlight {
            return try await running.task.value
        }

        let id = UUID()
        let task = Task { try await self.performRefresh(pushKeysOverride: pushKeys) }
        inFlight = (id, task)
        defer {
            if inFlight?.id == id { inFlight = nil }
        }
        try await task.value
    }

    /// Google answered and refused the saved login, as opposed to being unreachable.
    static func isRejected(_ error: Error) -> Bool {
        switch error as? GMHTTPError {
        case .httpError(let status, _), .requestError(let status, _, _):
            return status == 401 || status == 403 || status == 404
        default:
            return (error as? GMClientError) == .loginRejected
        }
    }

    private func performRefresh(pushKeysOverride: PushKeys?) async throws {
        guard let browser = await authData.browser else { return }

        let requestID = UUID().uuidString.lowercased()
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000_000) // microseconds

        var auth = Authentication_AuthMessage()
        auth.requestID = requestID
        if let token = await authData.tachyonAuthToken {
            auth.tachyonAuthToken = token
        }
        auth.network = await authData.authNetwork
        auth.configVersion = GMConstants.makeConfigVersion()

        var request = Authentication_RegisterRefreshRequest()
        request.messageAuth = auth
        request.currBrowserDevice = browser
        request.unixTimestamp = timestamp
        let refreshKey = await authData.refreshKey
        request.signature = try refreshKey.signRefreshRequest(requestID: requestID, timestamp: timestamp)

        var parameters = Authentication_RegisterRefreshRequest.Parameters()
        parameters.emptyArr = Util_EmptyArr()

        var keys = pushKeysOverride
        if keys == nil { keys = await authData.pushKeys }
        if let keys {
            var push = Authentication_RegisterRefreshRequest.PushRegistration()
            push.type = "messages_web"
            push.url = keys.url
            push.p256Dh = keys.p256dh.base64URLEncodedStringNoPadding()
            push.auth = keys.auth.base64URLEncodedStringNoPadding()
            var more = Authentication_RegisterRefreshRequest.MoreParameters()
            more.three = 3
            more.pushReg = push
            parameters.moreParameters = more
        }
        request.parameters = parameters
        request.messageType = 2

        let response = try await httpClient.post(
            url: GMConstants.registerRefreshURL,
            encoding: .pblite,
            request: request,
            response: Authentication_RegisterRefreshResponse.self
        )

        guard response.hasTokenData else { return }
        // Logging out while this was running must not bring the old login back.
        guard await authData.refreshKey.x.data == refreshKey.x.data else { return }
        await authData.updateToken(token: response.tokenData.tachyonAuthToken, ttl: response.tokenData.ttl)
        await onRefreshed?()
    }
}
