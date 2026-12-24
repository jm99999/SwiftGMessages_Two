import Foundation
import GMCrypto
import GMProto
@preconcurrency import SwiftProtobuf

public enum GMClientError: Error, LocalizedError, Equatable {
    case notLoggedIn
    /// Google refused the saved login, even for a fresh token. Only pairing again helps.
    case loginRejected
    /// The phone's data can't be read with the saved keys, or the phone refuses this pairing.
    case pairingRejected

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in"
        case .loginRejected:
            return "Google no longer accepts this sign-in"
        case .pairingRejected:
            return "The phone no longer accepts this pairing"
        }
    }
}

/// Main Google Messages client
public actor GMClient {
    /// Authentication data
    public let authData: AuthData

    /// HTTP client
    private let httpClient: GMHTTPClient

    /// Keeps the token fresh for every kind of request
    private let tokenRefresher: TokenRefresher

    /// Session handler
    private let sessionHandler: SessionHandler

    /// Long-poll connection
    private let longPoll: LongPollConnection

    /// Media handler for uploads/downloads
    private let mediaHandler: MediaHandler

    /// Event handler
    private var eventHandler: (any GMEventHandler)?

    private var conversationsFetchedOnce = false
    private var gaiaHackyDeviceSwitcher = 0

    /// Goes up with every disconnect, so that a connection attempt that was overtaken can tell.
    private var connectionEpoch = 0

    /// Whether connected to the server
    public var isConnected: Bool {
        get async { await longPoll.connected }
    }

    /// Current session identifier used for request/response correlation.
    public var currentSessionID: String {
        get async { await sessionHandler.currentSessionID }
    }

    /// Whether logged in (has auth token)
    public var isLoggedIn: Bool {
        get async {
            let hasToken = await authData.tachyonAuthToken != nil
            let hasBrowser = await authData.browser != nil
            let isGoogleAccount = await authData.isGoogleAccount
            let hasCookies = await authData.hasCookies
            return hasToken && hasBrowser && (!isGoogleAccount || hasCookies)
        }
    }

    /// Create a new Google Messages client
    /// - Parameters:
    ///   - authData: Authentication data (nil to create new)
    ///   - eventHandler: Event handler for receiving events
    public init(
        authData: AuthData? = nil,
        eventHandler: (any GMEventHandler)? = nil,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default
    ) async {
        let auth = authData ?? AuthData()
        await self.init(
            authData: auth,
            httpClient: GMHTTPClient(authData: auth),
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        )
    }

    init(
        authData auth: AuthData,
        httpClient: GMHTTPClient,
        eventHandler: (any GMEventHandler)?,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default,
        timing: LongPollConnection.Timing = .init()
    ) async {
        self.authData = auth
        self.httpClient = httpClient
        self.tokenRefresher = TokenRefresher(authData: auth, httpClient: httpClient)
        self.sessionHandler = SessionHandler(
            authData: auth,
            httpClient: httpClient,
            tokenRefresher: tokenRefresher,
            configuration: configuration
        )
        self.longPoll = LongPollConnection(
            authData: auth,
            httpClient: httpClient,
            sessionHandler: sessionHandler,
            tokenRefresher: tokenRefresher,
            configuration: configuration,
            timing: timing,
            eventHandler: eventHandler
        )
        self.mediaHandler = MediaHandler(authData: auth, tokenRefresher: tokenRefresher)
        self.eventHandler = eventHandler

        await tokenRefresher.setOnRefreshed { [weak self] in
            await self?.emitEvent(.authTokenRefreshed)
        }
        await sessionHandler.setOnPairingRejected { [weak self] in
            await self?.emitEvent(.listenFatalError(GMClientError.pairingRejected))
        }
        await longPoll.setOnRecoveryReconnect { [weak self] in
            await self?.reconnectToRecover()
        }

        // Match Go libgm: if a request is "stuck" for a few seconds, short-circuit the ditto pinger.
        await sessionHandler.setOnRequestSlow { [weak longPoll = self.longPoll] in
            guard let longPoll else { return }
            await longPoll.shortCircuitPing()
        }
        await sessionHandler.setOnRequestError { [weak self] action, error in
            guard let self else { return }
            if case GMHTTPError.httpError(let statusCode, let body) = error {
                await self.emitEvent(.httpError(HTTPErrorInfo(
                    action: String(describing: action),
                    statusCode: statusCode,
                    body: body
                )))
            } else if case GMHTTPError.requestError(_, _, let response) = error {
                await self.emitEvent(.requestError(ErrorInfo(
                    action: String(describing: action),
                    errorResponse: response
                )))
            } else {
                await self.emitEvent(.requestError(ErrorInfo(action: String(describing: action))))
            }
        }

        if autoReconnectAfterPairing {
            // Pairing completion in QR mode requires a short delay before reconnecting,
            // otherwise the phone may not persist the pair data and will unpair the session.
            await longPoll.setOnPaired { [weak self] _ in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self.reconnectToRecover()
            }
        }
    }

    /// Set the event handler
    public func setEventHandler(_ handler: any GMEventHandler) async {
        self.eventHandler = handler
        await longPoll.setEventHandler(handler)
    }

    /// Set the event handler using a closure
    public func setEventHandler(_ handler: @escaping @Sendable (GMEvent) async -> Void) async {
        let closureHandler = ClosureEventHandler(handler: handler)
        await setEventHandler(closureHandler)
    }

    // MARK: - Connection Management

    public func setProxy(_ url: URL?) async {
        await httpClient.setProxy(url)
        await mediaHandler.setProxy(url)
    }

    public func setProxy(_ proxy: String) async throws {
        guard let url = URL(string: proxy) else {
            throw URLError(.badURL)
        }
        await setProxy(url)
    }

    /// Fetch the Messages for Web config (`/web/config`).
    public func fetchConfig() async throws -> Config_Config {
        let config = try await httpClient.fetchConfig()
        if config.hasDeviceInfo, let uuid = UUID(uuidString: config.deviceInfo.deviceID) {
            await authData.setSessionID(uuid)
        }
        return config
    }

    /// Connect to Google Messages
    ///
    /// Throws `CancellationError` if `disconnect()` is called before the connection is up.
    public func connect() async throws {
        let epoch = connectionEpoch
        // Match Go libgm: refresh token before opening the stream to avoid races.
        try await tokenRefresher.ensureFresh()

        let loggedIn = await isLoggedIn
        if loggedIn {
            // Match Go libgm: schedule an early "no data" check after connect.
            await longPoll.bumpNextDataReceiveCheck(after: 10 * 60)
        }

        // Start long-polling stream. After the first connect, send acks + set active session.
        var onFirstConnect: (@Sendable () async -> Void)?
        if loggedIn {
            onFirstConnect = { [weak self] in
                await self?.postConnect(epoch: epoch)
            }
        }
        do {
            try await longPoll.start(epoch: epoch, onFirstConnect: onFirstConnect)
            if loggedIn { await sessionHandler.startAckInterval() }
            // Wait for the stream to actually open even in QR pairing mode, otherwise it's easy
            // to miss the pair event if the QR is scanned quickly (Go starts longpoll immediately).
            try await longPoll.waitForFirstConnect(timeout: 15)
        } catch {
            if epoch == connectionEpoch {
                await longPoll.stopSession(epoch: epoch)
                await sessionHandler.stopAckInterval(flush: false)
            }
            throw error
        }
    }

    /// Disconnect from Google Messages, letting it know first which messages arrived.
    public func disconnect() async {
        await endConnection()
        await sessionHandler.sendAckRequest()
    }

    private func endConnection() async {
        connectionEpoch += 1
        await longPoll.stop(before: connectionEpoch)
        await sessionHandler.stopAckInterval(flush: false)
    }

    /// Reconnect to Google Messages
    public func reconnect() async throws {
        await endConnection()
        // The new connection doesn't have to wait for this.
        Task { [sessionHandler] in await sessionHandler.sendAckRequest() }
        try await connect()
    }

    /// If the connection is pausing before its next attempt, try again now.
    public func retryConnectionNow() async {
        await longPoll.retryNow()
    }

    /// The phone stopped answering, and only a new connection may help.
    private func reconnectToRecover() async {
        do {
            try await reconnect()
        } catch is CancellationError {
            // Someone disconnected or reconnected meanwhile, and that takes precedence.
        } catch {
            await emitEvent(.listenFatalError(error))
        }
    }

    /// Open a short-lived background long-poll session (Go libgm `ConnectBackground` parity).
    ///
    /// Any connection that is already open is replaced. The session ends once Google has stopped
    /// sending data and `whileConnected` has finished. Receiving nothing is a normal result.
    /// - Parameter whileConnected: Requests to make while the session is open. Replies from the phone
    ///   arrive over the session, so requests can't be made after it has ended.
    public func connectBackground(
        whileConnected: (@Sendable () async -> Void)? = nil
    ) async throws {
        let hasToken = await authData.tachyonAuthToken != nil
        let hasBrowser = await authData.browser != nil
        guard hasToken && hasBrowser else {
            throw GMClientError.notLoggedIn
        }

        await endConnection()
        let epoch = connectionEpoch
        try await tokenRefresher.ensureFresh()

        do {
            try await longPoll.start(epoch: epoch, background: true)
            try await longPoll.waitForFirstConnect(timeout: 12)
            try await withThrowingTaskGroup(of: Void.self) { group in
                if let whileConnected {
                    group.addTask { await whileConnected() }
                }
                group.addTask { [longPoll] in try await Self.waitUntilQuiet(longPoll) }
                try await group.waitForAll()
            }
        } catch {
            await longPoll.stopSession(epoch: epoch)
            throw error
        }

        await longPoll.stopSession(epoch: epoch)
        try Task.checkCancellation()
        await sessionHandler.sendAckRequest()
    }

    /// Returns once nothing has arrived for a few seconds.
    private static func waitUntilQuiet(_ longPoll: LongPollConnection) async throws {
        var payloadCount = await longPoll.totalPayloadCount
        var deadline = Date().addingTimeInterval(5)
        while Date() < deadline, await longPoll.connected {
            try await Task.sleep(nanoseconds: 250_000_000)
            let newCount = await longPoll.totalPayloadCount
            if newCount != payloadCount {
                payloadCount = newCount
                deadline = Date().addingTimeInterval(3)
            }
        }
    }

    private func postConnect(epoch: Int) async {
        func stillConnected() async -> Bool {
            guard epoch == connectionEpoch else { return false }
            return await longPoll.connected
        }

        // Let the long poll stream stabilize.
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        // Go libgm waits a bit longer if the initial backlog skip count is non-zero,
        // otherwise SetActiveSession/GET_UPDATES can be flaky on some accounts.
        for _ in 0..<3 where await longPoll.pendingSkipCount > 0 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        // Send any queued acks before GET_UPDATES.
        guard await stillConnected() else { return }
        await sessionHandler.sendAckRequest()
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        guard await stillConnected() else { return }
        do {
            try await setActiveSession()
        } catch {
            await emitEvent(.pingFailed(error: error, count: 1))
            return
        }

        // This request isn't strictly required, but Go libgm does it on connect.
        _ = try? await isBugleDefault()
    }

    public func setActiveSession() async throws {
        try await sessionHandler.requestUpdates(newSession: true)
    }

    public func isBugleDefault() async throws -> Bool {
        let response: Client_IsBugleDefaultResponse = try await sessionHandler.sendRequest(action: .isBugleDefault)
        return response.success
    }

    // MARK: - Pairing

    /// Start QR code pairing flow
    /// - Returns: QR code URL to display to user
    public func startLogin() async throws -> String {
        let response = try await registerPhoneRelay()
        if response.hasAuthKeyData {
            await authData.updateToken(token: response.authKeyData.tachyonAuthToken, ttl: response.authKeyData.ttl)
        }

        // Match Go libgm: start longpoll immediately so pairing events aren't missed.
        try await longPoll.start(epoch: connectionEpoch)

        let qrURL = try generateQRCodeURL(
            pairingKey: response.pairingKey,
            aesKey: await authData.requestCrypto.aesKey,
            hmacKey: await authData.requestCrypto.hmacKey
        )

        await emitEvent(.qrCode(url: qrURL))
        return qrURL
    }

    /// Register phone relay for pairing
    public func registerPhoneRelay() async throws -> Authentication_RegisterPhoneRelayResponse {
        var request = Authentication_AuthenticationContainer()

        // Auth message
        var authMessage = Authentication_AuthMessage()
        authMessage.requestID = UUID().uuidString.lowercased()
        authMessage.network = GMConstants.qrNetwork
        authMessage.configVersion = GMConstants.makeConfigVersion()
        request.authMessage = authMessage

        // Browser details
        request.browserDetails = GMConstants.makeBrowserDetails()

        // Key data
        var keyData = Authentication_KeyData()

        // ECDSA keys
        var ecdsaKeys = Authentication_ECDSAKeys()
        ecdsaKeys.field1 = 2
        // Go libgm sends a DER SubjectPublicKeyInfo (PKIX) blob here (x509.MarshalPKIXPublicKey).
        let refreshKey = await authData.refreshKey
        let pkix = try refreshKey.pkixPublicKeyDER()
        ecdsaKeys.encryptedKeys = pkix
        keyData.ecdsaKeys = ecdsaKeys

        request.keyData = keyData

        return try await httpClient.post(
            url: GMConstants.registerPhoneRelayURL,
            encoding: .protobuf,
            request: request,
            response: Authentication_RegisterPhoneRelayResponse.self
        )
    }

    /// Refresh the QR relay pairing and return a new QR URL (QR pairing only).
    public func refreshPhoneRelay() async throws -> String {
        var request = Authentication_AuthenticationContainer()

        var authMessage = Authentication_AuthMessage()
        authMessage.requestID = UUID().uuidString.lowercased()
        if let token = await authData.tachyonAuthToken {
            authMessage.tachyonAuthToken = token
        }
        authMessage.network = GMConstants.qrNetwork
        authMessage.configVersion = GMConstants.makeConfigVersion()
        request.authMessage = authMessage

        let response = try await httpClient.post(
            url: GMConstants.refreshPhoneRelayURL,
            encoding: .protobuf,
            request: request,
            response: Authentication_RefreshPhoneRelayResponse.self
        )

        return try generateQRCodeURL(
            pairingKey: response.pairKey,
            aesKey: await authData.requestCrypto.aesKey,
            hmacKey: await authData.requestCrypto.hmacKey
        )
    }

    /// Fetch the web encryption key (currently unused, but exposed for parity with Go libgm).
    public func getWebEncryptionKey() async throws -> Authentication_WebEncryptionKeyResponse {
        var request = Authentication_AuthenticationContainer()

        var authMessage = Authentication_AuthMessage()
        authMessage.requestID = UUID().uuidString.lowercased()
        if let token = await authData.tachyonAuthToken {
            authMessage.tachyonAuthToken = token
        }
        authMessage.configVersion = GMConstants.makeConfigVersion()
        request.authMessage = authMessage

        let response = try await httpClient.post(
            url: GMConstants.webEncryptionKeyURL,
            encoding: .protobuf,
            request: request,
            response: Authentication_WebEncryptionKeyResponse.self
        )

        if !response.key.isEmpty {
            await authData.setWebEncryptionKey(response.key)
        }

        return response
    }

    /// Generate QR code URL from pairing data
    private func generateQRCodeURL(pairingKey: Data, aesKey: Data, hmacKey: Data) throws -> String {
        var urlData = Authentication_URLData()
        urlData.pairingKey = pairingKey
        urlData.aeskey = aesKey
        urlData.hmackey = hmacKey

        let encodedData = try urlData.serializedData().base64EncodedString()
        return GMConstants.qrCodeURLBase + encodedData
    }

    /// Unpair from phone
    public func unpair() async throws {
        if await authData.isGoogleAccount {
            try await unpairGaia()
        } else {
            try await unpairBugle()
        }
        await disconnect()
        await authData.clear()
    }

    /// Unpair from phone (QR code pairing)
    public func unpairBugle() async throws {
        var request = Authentication_RevokeRelayPairingRequest()

        var authMessage = Authentication_AuthMessage()
        authMessage.requestID = UUID().uuidString.lowercased()
        if let token = await authData.tachyonAuthToken {
            authMessage.tachyonAuthToken = token
        }
        authMessage.configVersion = GMConstants.makeConfigVersion()
        request.authMessage = authMessage

        if let browser = await authData.browser {
            request.browser = browser
        }

        _ = try await httpClient.post(
            url: GMConstants.revokeRelayPairingURL,
            encoding: .protobuf,
            request: request,
            response: Authentication_RevokeRelayPairingResponse.self
        )
    }

    /// Unpair from phone (Google account pairing)
    public func unpairGaia() async throws {
        var request = Authentication_RevokeGaiaPairingRequest()
        if let pairingID = await authData.pairingID {
            request.pairingAttemptID = pairingID.uuidString.lowercased()
        }

        try await sessionHandler.sendRequestNoWait(action: .unpairGaiaPairing, payload: request)
    }

    // MARK: - Gaia (Google Account) Pairing

    /// Set the preferred primary-device index for Gaia pairing when multiple candidates exist.
    ///
    /// This matches Go libgm's `GaiaHackyDeviceSwitcher` behavior.
    public func setGaiaDeviceSwitcher(_ index: Int) {
        gaiaHackyDeviceSwitcher = index
    }

    /// Current Gaia pairing device switcher value.
    public func getGaiaDeviceSwitcher() -> Int {
        gaiaHackyDeviceSwitcher
    }

    /// Start Gaia pairing flow (Google account authentication)
    /// Requires cookies to be set from a logged-in Google account
    /// - Parameter deviceSelectionIndex: Optional override for selecting among multiple primary devices.
    /// - Parameter choosePhone: Asked for the ID of the phone to pair with, if the account has more than
    ///   one and no index was given. They come with the most recently active one first.
    /// - Returns: Tuple of (emoji to display, pairing session for finishGaiaPairing)
    public func startGaiaPairing(
        deviceSelectionIndex: Int? = nil,
        botGuard: GMBotGuardToken? = nil,
        choosePhone: (@Sendable ([GMPairablePhone]) async throws -> String)? = nil
    ) async throws -> (emoji: String, session: PairingSession) {
        // Verify we have cookies
        guard await authData.hasCookies else {
            throw PairingError.noCookies
        }

        // Match mautrix's sequence: a first call without the attestation token (which Google
        // rejects with error 49) registers this session's key, then the real call carries the
        // BotGuard token. Google appears to validate the token against that first call.
        if botGuard != nil {
            _ = try? await signInGaiaGetToken(botGuard: nil)
        }

        // Sign in to Gaia and get token
        let sigResp = try await signInGaiaGetToken(botGuard: botGuard)
        let phones = Self.gaiaPrimaryDevices(from: sigResp)
            .sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
        guard !phones.isEmpty else { throw PairingError.noDevicesFound }

        let primaryDevice: PrimaryDevice
        if deviceSelectionIndex == nil, phones.count > 1, let choosePhone {
            let chosenID = try await choosePhone(phones.map { GMPairablePhone(id: $0.regID, lastActive: $0.lastSeen) })
            guard let chosen = phones.first(where: { $0.regID == chosenID }) else { throw PairingError.noDevicesFound }
            primaryDevice = chosen
        } else {
            let index = (deviceSelectionIndex ?? gaiaHackyDeviceSwitcher) % phones.count
            primaryDevice = phones[index < 0 ? index + phones.count : index]
        }

        // Store destination registration ID
        if let destRegUUID = UUID(uuidString: primaryDevice.regID) {
            await authData.setDestRegID(destRegUUID)
        }

        // Start long-polling
        try await longPoll.start(epoch: connectionEpoch)
        try await longPoll.waitForFirstConnect(timeout: 15)

        // Create pairing session
        var pairingSession = PairingSession(
            destRegID: primaryDevice.regID,
            destRegUnknownInt: primaryDevice.unknownInt
        )

        // Prepare UKEY2 payloads
        let (clientInit, _) = try pairingSession.preparePayloads()

        // Send client init and wait for server init
        let serverInit: Authentication_GaiaPairingResponseContainer
        do {
            serverInit = try await sendGaiaPairingMessage(
                session: pairingSession,
                action: .createGaiaPairingClientInit,
                data: clientInit
            )
        } catch {
            try? await cancelGaiaPairing(session: pairingSession)
            if case SessionHandler.SessionError.phoneNotResponding = error { throw PairingError.pairingInitTimeout }
            throw error
        }

        // Process server init and get pairing emoji
        let pairingEmoji = try pairingSession.processServerInit(serverInit)

        await emitEvent(.gaiaPairingEmoji(emoji: pairingEmoji))

        return (emoji: pairingEmoji, session: pairingSession)
    }

    /// Finish Gaia pairing after user confirms emoji on phone
    /// - Parameter session: The pairing session from startGaiaPairing
    /// - Returns: Phone ID string
    public func finishGaiaPairing(session: PairingSession) async throws -> String {
        guard let finishPayload = session.finishPayload else {
            throw PairingError.missingInitPayload
        }

        // Send client finish
        let finishResp = try await sendGaiaPairingMessage(
            session: session,
            action: .createGaiaPairingClientFinished,
            data: finishPayload
        )

        // Check for errors
        if finishResp.finishErrorType != 0 {
            switch finishResp.finishErrorCode {
            case .wrongVerificationCodeSelected:
                throw PairingError.incorrectEmoji
            case .userCanceledVerification:
                throw PairingError.pairingCancelled
            case .requestOutOfDate, .requestNotReceivedQuickly, .verificationTimedOut:
                throw PairingError.pairingTimeout
            case .userDeniedVerificationNotMe:
                throw PairingError.pairingCancelled
            case .notLatestAttempt, .newRequestWhileWaitingForVerification:
                throw PairingError.pairingSuperseded
            default:
                throw PairingError.pairingFailed(
                    type: Int(finishResp.finishErrorType),
                    code: finishResp.finishErrorCode.rawValue
                )
            }
        }

        // Derive encryption keys
        guard let serverInit = session.serverInit else {
            throw PairingError.missingNextKey
        }

        let (aesKey, hmacKey) = try session.deriveEncryptionKeys(
            keyDerivationVersion: serverInit.confirmedKeyDerivationVersion
        )

        // Update auth data with new keys
        await authData.updateRequestCrypto(aesKey: aesKey, hmacKey: hmacKey)
        await authData.setPairingID(session.uuid)

        // Get mobile info
        let mobileSourceID = await authData.mobile?.sourceID ?? ""
        let phoneID = "\(mobileSourceID)/\(session.destRegUnknownInt)"

        await emitEvent(.pairSuccessful(phoneID: phoneID, data: nil))

        return phoneID
    }

    /// Perform complete Gaia pairing flow with emoji callback
    /// - Parameter emojiCallback: Called with the pairing emoji to display
    public func doGaiaPairing(emojiCallback: @escaping (String) async -> Void) async throws {
        let (emoji, session) = try await startGaiaPairing()
        await emojiCallback(emoji)
        _ = try await finishGaiaPairing(session: session)

        // Reconnect after successful pairing
        try await reconnect()
    }

    /// Cancel an in-progress Gaia pairing session
    public func cancelGaiaPairing(session: PairingSession) async throws {
        let ttl = Int64(300 * 1_000_000) // 300 seconds in microseconds
        let params = GMSendMessageParams(
            action: .cancelGaiaPairing,
            data: nil,
            requestID: session.uuid.uuidString.lowercased(),
            customTTL: ttl,
            dontEncrypt: true,
            messageType: .gaia2
        )
        try await sessionHandler.sendMessageNoWait(params)
    }

    // MARK: - Gaia Pairing Helpers

    /// Sign in to Gaia and get authentication token
    private func signInGaiaGetToken(
        botGuard: GMBotGuardToken? = nil
    ) async throws -> Authentication_SignInGaiaResponse {
        let sessionID = await authData.sessionID
        var request = Authentication_SignInGaiaRequest()

        var authMessage = Authentication_AuthMessage()
        authMessage.requestID = UUID().uuidString.lowercased()
        authMessage.network = GMConstants.googleNetwork
        authMessage.configVersion = GMConstants.makeConfigVersion()
        request.authMessage = authMessage

        var inner = Authentication_SignInGaiaRequest.Inner()
        var deviceID = Authentication_SignInGaiaRequest.Inner.DeviceID()
        deviceID.unknownInt1 = 3
        deviceID.deviceID = "messages-web-\(sessionID.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
        inner.deviceID = deviceID

        // Add public key for token generation (PKIX DER SPKI, matches Go x509.MarshalPKIXPublicKey)
        let refreshKey = await authData.refreshKey
        let keyData = try refreshKey.pkixPublicKeyDER()
        var someData = Authentication_SignInGaiaRequest.Inner.DataMessage()
        someData.someData = keyData
        inner.someData = someData

        // The BotGuard attestation token, minted by Google's own script in a WebView.
        if let botGuard {
            var token = Authentication_BotGuardToken()
            token.snapshot = botGuard.snapshot
            token.salt = botGuard.salt
            token.unknownInt3 = 1
            token.isRetry = botGuard.isRetry
            inner.botGuardToken = token
        }

        request.inner = inner
        request.network = GMConstants.googleNetwork

        let response = try await httpClient.post(
            url: GMConstants.signInGaiaURL,
            encoding: .pblite,
            request: request,
            response: Authentication_SignInGaiaResponse.self,
            extraHeaders: botGuard?.headers ?? [:]
        )

        // Update token
        if response.hasTokenData {
            await authData.updateToken(
                token: response.tokenData.tachyonAuthToken,
                ttl: response.tokenData.ttl
            )
        }

        // Update device info
        if response.hasDeviceData {
            let device = response.deviceData.deviceWrapper.device
            var lowercaseDevice = device
            lowercaseDevice.sourceID = device.sourceID.lowercased()
            await authData.setMobile(lowercaseDevice)
            await authData.setBrowser(device)
        }

        return response
    }

    /// Primary device information
    struct PrimaryDevice {
        let regID: String
        let unknownInt: UInt64
        let lastSeen: Date?
    }

    /// List phones that can be paired with.
    ///
    /// Newer Google Messages versions only describe the phone in `unknownItems3`, so both lists
    /// have to be checked (matches Go libgm's `gaiaPrimaryDevices`).
    static func gaiaPrimaryDevices(
        from response: Authentication_SignInGaiaResponse
    ) -> [PrimaryDevice] {
        var unknownInts: [String: UInt64] = [:]
        for item in response.deviceData.unknownItems2 {
            unknownInts[item.destOrSourceUuid] = item.unknownBigInt7
        }

        var devices: [PrimaryDevice] = []
        var seen = Set<String>()
        for item in response.deviceData.unknownItems3 {
            let regID = item.destOrSourceUuid
            guard !regID.isEmpty, seen.insert(regID).inserted else { continue }
            // 1 and 4 are Android phones.
            guard item.unknownInt3 == 1 || item.unknownInt3 == 4 else { continue }
            guard item.hasItem8, item.item8.unknownInt1 != 0 else { continue }
            let unknownInt = unknownInts[regID] ?? 0
            guard item.item8.unknownTimestamp != 0 || unknownInt != 0 else { continue }
            devices.append(PrimaryDevice(
                regID: regID,
                unknownInt: unknownInt,
                lastSeen: Date(timeIntervalSince1970: Double(item.unknownTimestampMicroseconds) / 1_000_000)
            ))
        }
        for item in response.deviceData.unknownItems2 {
            let regID = item.destOrSourceUuid
            guard item.unknownInt4 == 1, !regID.isEmpty, seen.insert(regID).inserted else { continue }
            devices.append(PrimaryDevice(regID: regID, unknownInt: item.unknownBigInt7, lastSeen: nil))
        }
        return devices
    }

    /// Send a Gaia pairing message and wait for response
    private func sendGaiaPairingMessage(
        session: PairingSession,
        action: Rpc_ActionType,
        data: Data
    ) async throws -> Authentication_GaiaPairingResponseContainer {
        var reqContainer = Authentication_GaiaPairingRequestContainer()
        reqContainer.pairingAttemptID = session.uuid.uuidString.lowercased()
        reqContainer.browserDetails = GMConstants.makeBrowserDetails()
        reqContainer.startTimestamp = Int64(session.startTime.timeIntervalSince1970 * 1000)
        reqContainer.data = data

        if action == .createGaiaPairingClientInit {
            reqContainer.proposedVerificationCodeVersion = 1
            reqContainer.proposedKeyDerivationVersion = 1
        } else if action == .createGaiaPairingClientFinished {
            // Google requires this acknowledgement on the finish message (matches mautrix).
            reqContainer.privateAPIConfirmation = "This is an undocumented API. Use or access of undocumented Google APIs without express authorization is prohibited per the Google API Terms of Service (https://developers.google.com/terms)."
        }

        let msgType: Rpc_MessageType = (action == .createGaiaPairingClientFinished) ? .bugleMessage : .gaia2
        let ttl = Int64(300 * 1_000_000) // 300 seconds in microseconds
        let params = GMSendMessageParams(
            action: action,
            data: reqContainer,
            customTTL: ttl,
            dontEncrypt: true,
            messageType: msgType
        )
        return try await sessionHandler.sendMessage(params, response: Authentication_GaiaPairingResponseContainer.self)
    }

    // MARK: - Conversations

    /// List conversations
    /// - Parameters:
    ///   - count: Number of conversations to fetch
    ///   - folder: Folder to list (inbox, archive, etc.)
    /// - Returns: List of conversations
    public func listConversations(
        count: Int = 25,
        folder: Client_ListConversationsRequest.Folder = .inbox
    ) async throws -> [Conversations_Conversation] {
        let response = try await listConversationsPage(count: count, folder: folder, cursor: nil)
        return response.conversations
    }

    public func listConversationsPage(
        count: Int = 25,
        folder: Client_ListConversationsRequest.Folder = .inbox,
        cursor: Client_Cursor? = nil
    ) async throws -> Client_ListConversationsResponse {
        var request = Client_ListConversationsRequest()
        request.count = Int64(count)
        request.folder = folder
        if let cursor {
            request.cursor = cursor
        }

        let msgType: Rpc_MessageType = conversationsFetchedOnce ? .bugleMessage : .bugleAnnotation
        conversationsFetchedOnce = true

        let response: Client_ListConversationsResponse = try await sessionHandler.sendRequest(
            action: .listConversations,
            payload: request,
            messageType: msgType
        )
        return response
    }

    /// Get a specific conversation
    /// - Parameter conversationID: The conversation ID
    /// - Returns: The conversation
    public func getConversation(id conversationID: String) async throws -> Conversations_Conversation {
        var request = Client_GetConversationRequest()
        request.conversationID = conversationID

        let response: Client_GetConversationResponse = try await sessionHandler.sendRequest(
            action: .getConversation,
            payload: request
        )
        return response.conversation
    }

    /// Get the server's conversation type metadata.
    public func getConversationType(conversationID: String) async throws -> Client_GetConversationTypeResponse {
        var request = Client_GetConversationTypeRequest()
        request.conversationID = conversationID

        let response: Client_GetConversationTypeResponse = try await sessionHandler.sendRequest(
            action: .getConversationType,
            payload: request
        )
        return response
    }

    /// Send a raw update-conversation request.
    public func updateConversation(_ request: Client_UpdateConversationRequest) async throws -> Client_UpdateConversationResponse {
        let response: Client_UpdateConversationResponse = try await sessionHandler.sendRequest(
            action: .updateConversation,
            payload: request
        )
        return response
    }

    /// Delete a conversation.
    /// - Parameters:
    ///   - conversationID: Conversation ID to delete.
    ///   - phone: Optional phone number (some accounts include it in the delete payload).
    /// - Returns: Whether the server reported success.
    public func deleteConversation(
        conversationID: String,
        phone: String? = nil
    ) async throws -> Bool {
        var deleteData = Client_DeleteConversationData()
        deleteData.conversationID = conversationID
        if let phone {
            deleteData.phone = phone
        }

        var request = Client_UpdateConversationRequest()
        request.action = .delete
        request.conversationID = conversationID
        request.deleteData = deleteData

        let response = try await updateConversation(request)
        return response.success
    }

    // MARK: - Messages

    /// Fetch messages from a conversation
    /// - Parameters:
    ///   - conversationID: The conversation ID
    ///   - count: Number of messages to fetch
    /// - Returns: List of messages
    public func fetchMessages(
        conversationID: String,
        count: Int = 25
    ) async throws -> [Conversations_Message] {
        let response = try await fetchMessagesPage(conversationID: conversationID, count: count, cursor: nil)
        return response.messages
    }

    /// Fetch a page of messages from a conversation (supports pagination via cursor).
    /// - Parameters:
    ///   - conversationID: The conversation ID
    ///   - count: Number of messages to fetch
    ///   - cursor: Cursor for pagination (from a previous response)
    /// - Returns: Full list-messages response (messages + cursor metadata)
    public func fetchMessagesPage(
        conversationID: String,
        count: Int = 25,
        cursor: Client_Cursor? = nil
    ) async throws -> Client_ListMessagesResponse {
        var request = Client_ListMessagesRequest()
        request.conversationID = conversationID
        request.count = Int64(count)
        if let cursor {
            request.cursor = cursor
        }

        let response: Client_ListMessagesResponse = try await sessionHandler.sendRequest(
            action: .listMessages,
            payload: request
        )
        return response
    }

    /// Fetch messages with an optional cursor, returning both messages and next cursor.
    public func fetchMessages(
        conversationID: String,
        count: Int = 25,
        cursor: Client_Cursor?
    ) async throws -> (messages: [Conversations_Message], cursor: Client_Cursor?) {
        let response = try await fetchMessagesPage(conversationID: conversationID, count: count, cursor: cursor)
        return (messages: response.messages, cursor: response.hasCursor ? response.cursor : nil)
    }

    /// Send a text message
    /// - Parameters:
    ///   - conversationID: The conversation ID
    ///   - text: The message text
    /// - Returns: Send response with message ID
    public func sendMessage(
        conversationID: String,
        text: String,
        options: GMSendMessageOptions = GMSendMessageOptions()
    ) async throws -> Client_SendMessageResponse {
        let request = GMSendMessageBuilder.make(
            conversationID: conversationID,
            messageInfo: [GMSendMessageBuilder.textInfo(text)],
            options: options
        )
        return try await sendMessage(request)
    }

    /// Send a raw send-message request.
    public func sendMessage(_ request: Client_SendMessageRequest) async throws -> Client_SendMessageResponse {
        let response: Client_SendMessageResponse = try await sessionHandler.sendRequest(
            action: .sendMessage,
            payload: request
        )
        return response
    }

    /// Send a reaction to a message
    /// - Parameters:
    ///   - messageID: The message ID to react to
    ///   - emoji: The emoji to send
    ///   - action: Add, remove, or switch reaction
    @discardableResult
    public func sendReaction(
        messageID: String,
        emoji: String,
        action: Client_SendReactionRequest.Action = .add,
        simPayload: Settings_SIMPayload? = nil
    ) async throws -> Bool {
        var request = Client_SendReactionRequest()
        request.messageID = messageID

        var reactionData = Conversations_ReactionData()
        reactionData.unicode = emoji
        reactionData.type = Conversations_EmojiType(emoji: emoji)
        request.reactionData = reactionData

        request.action = action
        if let simPayload {
            request.simpayload = simPayload
        }

        return try await sendReaction(request).success
    }

    /// Send a raw send-reaction request.
    public func sendReaction(_ request: Client_SendReactionRequest) async throws -> Client_SendReactionResponse {
        let response: Client_SendReactionResponse = try await sessionHandler.sendRequest(
            action: .sendReaction,
            payload: request
        )
        return response
    }

    /// Delete a message.
    /// - Parameter messageID: Message ID to delete.
    /// - Returns: Whether the server reported success.
    public func deleteMessage(messageID: String) async throws -> Bool {
        var request = Client_DeleteMessageRequest()
        request.messageID = messageID

        let response = try await deleteMessage(request)
        return response.success
    }

    /// Delete a message with a raw request.
    public func deleteMessage(_ request: Client_DeleteMessageRequest) async throws -> Client_DeleteMessageResponse {
        let response: Client_DeleteMessageResponse = try await sessionHandler.sendRequest(
            action: .deleteMessage,
            payload: request
        )
        return response
    }

    /// Update a conversation's status (e.g. archive/unarchive).
    @discardableResult
    public func updateConversationStatus(
        conversationID: String,
        status: Conversations_ConversationStatus
    ) async throws -> Bool {
        var data = Client_UpdateConversationData()
        data.conversationID = conversationID
        data.status = status

        var request = Client_UpdateConversationRequest()
        request.conversationID = conversationID
        request.updateData = data

        return try await updateConversation(request).success
    }

    /// Mute or unmute a conversation.
    @discardableResult
    public func setConversationMuted(
        conversationID: String,
        isMuted: Bool
    ) async throws -> Bool {
        // The conversation is named in `deleteData` here too; the action says what to do with it.
        var data = Client_DeleteConversationData()
        data.conversationID = conversationID

        var request = Client_UpdateConversationRequest()
        request.action = isMuted ? .muteConversation : .unmuteConversation
        request.conversationID = conversationID
        request.deleteData = data

        return try await updateConversation(request).success
    }

    /// Mark a message as read
    /// - Parameters:
    ///   - conversationID: The conversation ID
    ///   - messageID: The message ID
    public func markRead(
        conversationID: String,
        messageID: String
    ) async throws {
        var request = Client_MessageReadRequest()
        request.conversationID = conversationID
        request.messageID = messageID

        try await sessionHandler.sendRequestNoWait(
            action: .messageRead,
            payload: request
        )
    }

    /// Send typing indicator (start/stop).
    public func setTyping(
        conversationID: String,
        isTyping: Bool,
        simPayload: Settings_SIMPayload? = nil
    ) async throws {
        var request = Client_TypingUpdateRequest()
        var dataMsg = Client_TypingUpdateRequest.DataMessage()
        dataMsg.conversationID = conversationID
        dataMsg.typing = isTyping
        request.data = dataMsg
        if let simPayload {
            request.simpayload = simPayload
        }

        try await sessionHandler.sendRequestNoWait(
            action: .typingUpdates,
            payload: request
        )
    }

    /// Convenience: start typing indicator.
    public func setTyping(conversationID: String) async throws {
        try await setTyping(conversationID: conversationID, isTyping: true)
    }

    /// Go libgm parity overload: always sends a "typing=true" update.
    public func setTyping(
        conversationID: String,
        simPayload: Settings_SIMPayload?
    ) async throws {
        try await setTyping(conversationID: conversationID, isTyping: true, simPayload: simPayload)
    }

    /// Notify Ditto activity (used for Google account sessions).
    public func notifyDittoActivity() async throws -> Client_NotifyDittoActivityResponse {
        var request = Client_NotifyDittoActivityRequest()
        request.success = true

        let response: Client_NotifyDittoActivityResponse = try await sessionHandler.sendRequest(
            action: .notifyDittoActivity,
            payload: request
        )
        return response
    }

    /// Fetch the full-size image payload for a message.
    public func getFullSizeImage(messageID: String, actionMessageID: String) async throws -> Client_GetFullSizeImageResponse {
        var request = Client_GetFullSizeImageRequest()
        request.messageID = messageID
        request.actionMessageID = actionMessageID

        let response: Client_GetFullSizeImageResponse = try await sessionHandler.sendRequest(
            action: .getFullSizeImage,
            payload: request
        )
        return response
    }

    // MARK: - Contacts

    /// List all contacts. The phone sends them in pages.
    /// - Returns: List of contacts
    public func listContacts() async throws -> [Conversations_Contact] {
        var contacts: [Conversations_Contact] = []
        var seenTokens: Set<String> = [""]
        var pageToken = ""
        while true {
            let page: Client_ListContactsResponse
            do {
                page = try await listContactsResponse(pageToken: pageToken)
            } catch {
                // Some contacts are better than none.
                if contacts.isEmpty || error is CancellationError { throw error }
                return contacts
            }
            contacts += page.contacts
            pageToken = page.nextPageToken
            guard !page.contacts.isEmpty, seenTokens.insert(pageToken).inserted else { return contacts }
        }
    }

    public func listContactsResponse(pageToken: String = "") async throws -> Client_ListContactsResponse {
        var request = Client_ListContactsRequest()
        request.pageToken = pageToken
        request.i1 = 1
        request.i2 = 350
        request.i3 = 50

        let response: Client_ListContactsResponse = try await sessionHandler.sendRequest(
            action: .listContacts,
            payload: request
        )
        return response
    }

    /// List top contacts
    /// - Returns: List of top contacts
    public func listTopContacts() async throws -> [Conversations_Contact] {
        let response = try await listTopContactsResponse()
        return response.contacts
    }

    public func listTopContactsResponse(count: Int32 = 8) async throws -> Client_ListTopContactsResponse {
        var request = Client_ListTopContactsRequest()
        request.count = count

        let response: Client_ListTopContactsResponse = try await sessionHandler.sendRequest(
            action: .listTopContacts,
            payload: request
        )
        return response
    }

    public func getParticipantThumbnail(participantIDs: [String]) async throws -> Client_GetThumbnailResponse {
        var request = Client_GetThumbnailRequest()
        request.identifiers = participantIDs

        let response: Client_GetThumbnailResponse = try await sessionHandler.sendRequest(
            action: .getParticipantsThumbnail,
            payload: request
        )
        return response
    }

    public func getParticipantThumbnail(participantIDs: String...) async throws -> Client_GetThumbnailResponse {
        try await getParticipantThumbnail(participantIDs: participantIDs)
    }

    public func getContactThumbnail(contactIDs: [String]) async throws -> Client_GetThumbnailResponse {
        var request = Client_GetThumbnailRequest()
        request.identifiers = contactIDs

        let response: Client_GetThumbnailResponse = try await sessionHandler.sendRequest(
            action: .getContactsThumbnail,
            payload: request
        )
        return response
    }

    public func getContactThumbnail(contactIDs: String...) async throws -> Client_GetThumbnailResponse {
        try await getContactThumbnail(contactIDs: contactIDs)
    }

    // MARK: - Compose / Conversation Creation

    /// Get or create a conversation using a raw request.
    public func getOrCreateConversation(
        _ request: Client_GetOrCreateConversationRequest
    ) async throws -> Client_GetOrCreateConversationResponse {
        let response: Client_GetOrCreateConversationResponse = try await sessionHandler.sendRequest(
            action: .getOrCreateConversation,
            payload: request
        )
        return response
    }

    /// Get or create a conversation for the provided phone numbers.
    ///
    /// This is used to start a new 1:1 conversation (one number) or create a group.
    public func getOrCreateConversation(
        numbers: [String],
        rcsGroupName: String? = nil,
        createRCSGroup: Bool = false
    ) async throws -> Client_GetOrCreateConversationResponse {
        var request = Client_GetOrCreateConversationRequest()
        request.numbers = numbers.map { number in
            var cn = Conversations_ContactNumber()
            // Go libgm comment: 7 seems to mean "user input".
            cn.mysteriousInt = 7
            cn.number = number
            cn.number2 = number
            return cn
        }
        if let rcsGroupName, !rcsGroupName.isEmpty {
            request.rcsgroupName = rcsGroupName
        }
        if createRCSGroup {
            request.createRcsgroup = true
        }

        return try await getOrCreateConversation(request)
    }

    // MARK: - Media

    /// Upload media file
    /// - Parameters:
    ///   - data: Raw media data
    ///   - fileName: File name
    ///   - mimeType: MIME type (e.g., "image/jpeg")
    /// - Returns: MediaContent with upload info and decryption key
    public func uploadMedia(
        data: Data,
        fileName: String,
        mimeType: String
    ) async throws -> Conversations_MediaContent {
        return try await mediaHandler.uploadMedia(
            data: data,
            fileName: fileName,
            mimeType: mimeType
        )
    }

    /// Download media file
    /// - Parameters:
    ///   - mediaID: Media ID to download
    ///   - decryptionKey: Key to decrypt the media
    /// - Returns: Decrypted media data
    public func downloadMedia(
        mediaID: String,
        decryptionKey: Data
    ) async throws -> Data {
        return try await mediaHandler.downloadMedia(
            mediaID: mediaID,
            decryptionKey: decryptionKey
        )
    }

    /// Download an avatar (contact photo) by URL.
    ///
    /// This uses the same header shape as Messages for Web, but intentionally omits
    /// `x-user-agent` and `x-goog-api-key` (matches Go libgm `DownloadAvatar`).
    public func downloadAvatar(url: String) async throws -> Data {
        guard let u = URL(string: url) else {
            throw GMHTTPError.invalidResponse
        }

        return try await mediaHandler.downloadAvatar(url: u)
    }

    /// Send a message with media attachment
    /// - Parameters:
    ///   - conversationID: The conversation ID
    ///   - mediaData: Raw media data
    ///   - fileName: File name
    ///   - mimeType: MIME type
    ///   - text: Optional text to include with media
    /// - Returns: Send response with message ID
    public func sendMediaMessage(
        conversationID: String,
        mediaData: Data,
        fileName: String,
        mimeType: String,
        text: String? = nil,
        options: GMSendMessageOptions = GMSendMessageOptions()
    ) async throws -> Client_SendMessageResponse {
        // Upload media first
        let mediaContent = try await uploadMedia(
            data: mediaData,
            fileName: fileName,
            mimeType: mimeType
        )

        var mediaInfo = Conversations_MessageInfo()
        mediaInfo.mediaContent = mediaContent
        var messageInfo = [mediaInfo]
        if let text, !text.isEmpty {
            messageInfo.append(GMSendMessageBuilder.textInfo(text))
        }
        let request = GMSendMessageBuilder.make(
            conversationID: conversationID,
            messageInfo: messageInfo,
            options: options
        )

        let response: Client_SendMessageResponse = try await sessionHandler.sendRequest(
            action: .sendMessage,
            payload: request
        )

        return response
    }

    // MARK: - Settings / Push

    public func updateSettings(_ request: Client_SettingsUpdateRequest) async throws {
        try await sessionHandler.sendRequestNoWait(
            action: .settingsUpdate,
            payload: request
        )
    }

    /// Register web push keys and enable push (parity with Go libgm `RegisterPush`).
    public func registerPush(keys: PushKeys) async throws {
        let existing = await authData.pushKeys

        // Go libgm only forces a refresh when first registering, or when the endpoint URL changes.
        if existing == nil || existing?.url != keys.url {
            try await tokenRefresher.refresh(pushKeys: keys)
        }

        var settings = Client_SettingsUpdateRequest()
        var pushSettings = Client_SettingsUpdateRequest.PushSettings()
        pushSettings.enabled = true
        settings.pushSettings = pushSettings

        try await updateSettings(settings)
        await authData.setPushKeys(keys)
    }

    // MARK: - Private Helpers

    /// Emit an event
    private func emitEvent(_ event: GMEvent) async {
        await eventHandler?.handleEvent(event)
    }

    // MARK: - Persistence

    /// Save auth data to storage
    /// - Parameter store: Auth data store to save to
    public func saveAuthData(to store: AuthDataStore) async throws {
        try await store.save(authData)
    }

    /// Save auth data to the platform Keychain.
    public func saveAuthData(to store: KeychainAuthDataStore) async throws {
        try await store.save(authData)
    }

    /// Create a client from saved auth data
    /// - Parameters:
    ///   - store: Auth data store to load from
    ///   - eventHandler: Event handler for receiving events
    /// - Returns: Client with loaded auth data, or nil if no saved data
    public static func loadFromStore(
        _ store: AuthDataStore,
        eventHandler: (any GMEventHandler)? = nil,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default
    ) async throws -> GMClient? {
        guard let authData = try store.load() else {
            return nil
        }
        return await GMClient(
            authData: authData,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        )
    }

    /// Create a client from Keychain-backed auth data.
    public static func loadFromStore(
        _ store: KeychainAuthDataStore,
        eventHandler: (any GMEventHandler)? = nil,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default
    ) async throws -> GMClient? {
        guard let authData = try store.load() else { return nil }
        return await GMClient(
            authData: authData,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        )
    }

    /// Create a client, loading from store if available
    /// - Parameters:
    ///   - store: Auth data store to check
    ///   - eventHandler: Event handler for receiving events
    /// - Returns: Client (either loaded or new)
    public static func loadOrCreate(
        from store: AuthDataStore,
        eventHandler: (any GMEventHandler)? = nil,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default
    ) async throws -> GMClient {
        if let client = try await loadFromStore(
            store,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        ) {
            return client
        }
        return await GMClient(
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        )
    }

    /// Create a client, loading Keychain-backed auth data when available.
    public static func loadOrCreate(
        from store: KeychainAuthDataStore,
        eventHandler: (any GMEventHandler)? = nil,
        autoReconnectAfterPairing: Bool = true,
        configuration: GMClientConfiguration = .default
    ) async throws -> GMClient {
        if let client = try await loadFromStore(
            store,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        ) {
            return client
        }
        return await GMClient(
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing,
            configuration: configuration
        )
    }
}
