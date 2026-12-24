import Foundation
import GMCrypto
import GMProto
import os
@preconcurrency import SwiftProtobuf

/// Streaming long-poll connection (PBLite) for real-time message reception.
///
/// Each `start` opens a new *session* with its own generation number. Work left over from an earlier
/// session checks that number after every `await`, so it can't disturb the session that replaced it.
public actor LongPollConnection {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "LibGM",
        category: "longpoll"
    )

    private let authData: AuthData
    private let httpClient: GMHTTPClient
    private let sessionHandler: SessionHandler
    private let tokenRefresher: TokenRefresher
    private let configuration: GMClientConfiguration
    private let timing: Timing

    /// Delays between connection attempts, in seconds. Tests shorten them.
    struct Timing: Sendable {
        /// A stream that ends sooner than this never really worked.
        var minimumStreamLife: Double = 5
        var firstRetry: Double = 2
        var retryStep: Double = 5
        var longestRetry: Double = 60
    }

    private weak var eventHandler: (any GMEventHandler)?

    // MARK: Session state

    private var isConnected = false
    private var generation: UInt64 = 0
    /// Which `GMClient` connection attempt the current session belongs to.
    private var sessionEpoch = 0
    /// Attempts older than this were disconnected before they got as far as starting.
    private var minimumEpoch = 0
    /// A background session is short and reports problems only to its caller.
    private var isBackgroundSession = false
    private var pollTask: Task<Void, Never>?

    private var listenRequestID: String = UUID().uuidString.lowercased()
    private var skipCount: Int = 0
    private var totalPayloadCountValue: UInt64 = 0

    private var onFirstConnect: (@Sendable () async -> Void)?
    private var onPaired: (@Sendable (Authentication_PairedData) async -> Void)?
    private var onRecoveryReconnect: (@Sendable () async -> Void)?

    private var didOpenStreamOnce = false
    private var sessionError: Error?
    private var lastOpenError: Error?
    private var firstConnectWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    /// The pause before the next attempt, kept so that it can be cut short.
    private var retryPause: Task<Void, Never>?
    private var lastStreamActivity = Date.distantPast

    /// Data events in a row that didn't decrypt although they were addressed to this pairing.
    private var decryptFailures = 0
    private static let decryptFailureLimit = 20

    /// How long the stream may be down before reopening it counts as a gap in which events may have
    /// been missed.
    private static let catchUpGap: TimeInterval = 60

    // MARK: Phone liveness

    private static let defaultPingTimeout: TimeInterval = 60
    private static let shortPingTimeout: TimeInterval = 10
    private static let minPingInterval: TimeInterval = 30
    private static let initialRecoveryInterval: TimeInterval = 60
    private static let maxRecoveryInterval: TimeInterval = 64 * 60
    /// Missed pings after which the phone is asked again to send its events.
    private static let rearmAfterTimeouts = 2
    /// Missed pings after which the whole connection is replaced.
    private static let reconnectAfterTimeouts = 3

    private var pingerTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var firstPingDone = false
    private var lastPingTime: Date = .distantPast
    private var pingTimeouts = 0
    private var pingSendFailures = 0
    private var notRespondingSent = false
    /// These two outlive a session: a phone that stays off is reconnected less and less often.
    private var recoveryInterval = initialRecoveryInterval
    private var lastRecoveryReconnect: Date = .distantPast

    private var nextDataReceiveCheck: Date = .distantPast

    // MARK: Deduplication

    private struct UpdateDedupItem {
        var id: String
        var hash: Data
    }

    private var recentUpdates: [UpdateDedupItem] = Array(repeating: UpdateDedupItem(id: "", hash: Data()), count: 8)
    private var recentUpdatesPtr: Int = 0

    init(
        authData: AuthData,
        httpClient: GMHTTPClient,
        sessionHandler: SessionHandler,
        tokenRefresher: TokenRefresher,
        configuration: GMClientConfiguration = .default,
        timing: Timing = Timing(),
        eventHandler: (any GMEventHandler)?
    ) {
        self.authData = authData
        self.httpClient = httpClient
        self.sessionHandler = sessionHandler
        self.tokenRefresher = tokenRefresher
        self.configuration = configuration
        self.timing = timing
        self.eventHandler = eventHandler
    }

    public enum LongPollConnectionError: Error, LocalizedError {
        case firstConnectTimeout

        public var errorDescription: String? {
            switch self {
            case .firstConnectTimeout:
                return "Timed out waiting for long poll to connect"
            }
        }
    }

    public func setEventHandler(_ handler: any GMEventHandler) {
        self.eventHandler = handler
    }

    public func setOnPaired(_ cb: (@Sendable (Authentication_PairedData) async -> Void)?) {
        self.onPaired = cb
    }

    /// Called when the phone has ignored several pings and only a new connection may help.
    func setOnRecoveryReconnect(_ cb: (@Sendable () async -> Void)?) {
        self.onRecoveryReconnect = cb
    }

    public var connected: Bool {
        isConnected
    }

    /// Number of initial messages to treat as "old" (set by the startup ack payload).
    var pendingSkipCount: Int {
        skipCount
    }

    /// Number of parsed long-poll payloads since the latest `start()`.
    var totalPayloadCount: UInt64 {
        totalPayloadCountValue
    }

    // MARK: - Starting and Stopping

    /// Start a session. Does nothing if one is already running.
    /// - Parameter epoch: The caller's connection attempt; see `stop(before:)`.
    func start(
        epoch: Int,
        background: Bool = false,
        onFirstConnect: (@Sendable () async -> Void)? = nil
    ) throws {
        guard epoch >= minimumEpoch else { throw CancellationError() }
        guard !isConnected else { return }

        generation &+= 1
        let session = generation
        isConnected = true
        sessionEpoch = epoch
        isBackgroundSession = background
        sessionError = nil
        lastOpenError = nil
        listenRequestID = UUID().uuidString.lowercased()
        skipCount = 0
        totalPayloadCountValue = 0
        decryptFailures = 0
        self.onFirstConnect = onFirstConnect
        didOpenStreamOnce = false
        lastStreamActivity = Date()

        firstPingDone = false
        lastPingTime = .distantPast
        pingTimeouts = 0
        pingSendFailures = 0
        notRespondingSent = false

        if !background {
            pingerTask = Task { [weak self] in
                await self?.pingerLoop(session)
            }
        }
        pollTask = Task { [weak self] in
            await self?.pollLoop(session)
        }
    }

    /// Stop the current session, and refuse attempts older than `epoch` that haven't started yet.
    func stop(before epoch: Int) async {
        minimumEpoch = max(minimumEpoch, epoch)
        guard sessionEpoch < epoch || !isConnected else { return }
        await endSession(error: nil)
    }

    /// Stop the current session if it belongs to the given attempt.
    func stopSession(epoch: Int) async {
        guard sessionEpoch == epoch else { return }
        await endSession(error: nil)
    }

    private func endSession(error: Error?) async {
        generation &+= 1
        isConnected = false
        sessionError = error
        pollTask?.cancel()
        pollTask = nil
        retryPause?.cancel()
        retryPause = nil
        pingerTask?.cancel()
        pingerTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        onFirstConnect = nil

        let waiters = firstConnectWaiters
        firstConnectWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error ?? CancellationError())
        }
        await sessionHandler.cancelAllResponseWaiters(error: error ?? SessionHandler.SessionError.connectionClosed)
    }

    private func isCurrent(_ session: UInt64) -> Bool {
        isConnected && generation == session && !Task.isCancelled
    }

    /// If the connection is waiting before its next attempt, try again now.
    func retryNow() {
        retryPause?.cancel()
    }

    public func waitForFirstConnect(timeout: TimeInterval = 15) async throws {
        if didOpenStreamOnce { return }
        guard isConnected else { throw sessionError ?? CancellationError() }

        let id = UUID()
        let timer = Task { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await self?.timeOutFirstConnectWaiter(id)
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                firstConnectWaiters[id] = cont
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failFirstConnectWaiter(id, error: CancellationError())
            }
        }
    }

    private func timeOutFirstConnectWaiter(_ id: UUID) {
        failFirstConnectWaiter(id, error: lastOpenError ?? LongPollConnectionError.firstConnectTimeout)
    }

    private func failFirstConnectWaiter(_ id: UUID, error: Error) {
        firstConnectWaiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func streamDidOpen(_ session: UInt64) {
        guard !didOpenStreamOnce else { return }
        didOpenStreamOnce = true
        let waiters = firstConnectWaiters
        firstConnectWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume()
        }
        if let callback = onFirstConnect {
            onFirstConnect = nil
            Task { await callback() }
        }
    }

    // MARK: - Poll Loop

    private func pollLoop(_ session: UInt64) async {
        var failures = 0
        var announcedProblem = false
        var didForceTokenRefresh = false
        var hadStream = false

        while isCurrent(session) {
            var openedAt: Date?
            do {
                try await tokenRefresher.ensureFresh()
                guard isCurrent(session) else { return }

                // Go libgm uses the clients6 hostname for the streaming long poll when "HasCookies" is true.
                // In QR mode, "HasCookies" is also true, so this will typically choose the Google host.
                let useGoogleHost = await authData.shouldUseGoogleHost
                let request = await makeReceiveRequest()
                guard isCurrent(session) else { return }
                let (bytes, _) = try await httpClient.openStream(
                    url: useGoogleHost ? GMConstants.receiveMessagesURLGoogle : GMConstants.receiveMessagesURL,
                    encoding: .pblite,
                    request: request
                )
                guard isCurrent(session) else { return }

                openedAt = Date()
                didForceTokenRefresh = false
                streamDidOpen(session)
                if announcedProblem {
                    announcedProblem = false
                    await emitEvent(.listenRecovered)
                }
                if hadStream, Date().timeIntervalSince(lastStreamActivity) > Self.catchUpGap {
                    // Events the phone sent while the stream was down may not be delivered again.
                    requestMissedUpdates()
                }
                hadStream = true
                lastStreamActivity = Date()

                try await readStream(bytes, session: session)
                guard isCurrent(session) else { return }
                lastStreamActivity = Date()
            } catch {
                guard isCurrent(session) else { return }

                if (error as? GMClientError) == .loginRejected {
                    await finish(session, error: error)
                    return
                }
                if openedAt == nil, TokenRefresher.isRejected(error) {
                    // An expired token looks the same as a revoked login. A new token tells them apart.
                    guard !didForceTokenRefresh else {
                        await finish(session, error: GMClientError.loginRejected)
                        return
                    }
                    didForceTokenRefresh = true
                    do {
                        try await tokenRefresher.refresh()
                        continue
                    } catch {
                        guard isCurrent(session) else { return }
                        if TokenRefresher.isRejected(error) {
                            await finish(session, error: GMClientError.loginRejected)
                            return
                        }
                    }
                }
                Self.log.info("Long poll ended: \(error.localizedDescription, privacy: .public)")

                if openedAt == nil {
                    failures += 1
                    lastOpenError = error
                    if failures > 1, !announcedProblem, !isBackgroundSession {
                        announcedProblem = true
                        await emitEvent(.listenTemporaryError(error))
                    }
                }
            }

            guard isCurrent(session) else { return }
            if let openedAt {
                // Streams end routinely, so open the next one straight away, unless this one never
                // really worked.
                if Date().timeIntervalSince(openedAt) >= timing.minimumStreamLife {
                    failures = 0
                    continue
                }
                failures += 1
            }
            let seconds = failures <= 1
                ? timing.firstRetry
                : min(Double(failures + 1) * timing.retryStep, timing.longestRetry)
            let pause = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            retryPause = pause
            await pause.value
        }
    }

    /// End a session that can't continue, and say why.
    private func finish(_ session: UInt64, error: Error) async {
        guard generation == session else { return }
        let background = isBackgroundSession
        await endSession(error: error)
        if !background {
            await emitEvent(.listenFatalError(error))
        }
    }

    private func makeReceiveRequest() async -> Client_ReceiveMessagesRequest {
        var auth = Authentication_AuthMessage()
        auth.requestID = listenRequestID
        if let token = await authData.tachyonAuthToken {
            auth.tachyonAuthToken = token
        }
        auth.network = await authData.authNetwork
        auth.configVersion = GMConstants.makeConfigVersion()

        var unknown = Client_ReceiveMessagesRequest.UnknownEmptyObject2()
        unknown.unknown = Client_ReceiveMessagesRequest.UnknownEmptyObject1()

        var request = Client_ReceiveMessagesRequest()
        request.auth = auth
        request.unknown = unknown
        return request
    }

    // MARK: - Stream Parsing

    private func readStream(_ bytes: URLSession.AsyncBytes, session: UInt64) async throws {
        var splitter = PBLiteStreamSplitter()
        for try await byte in bytes {
            switch try splitter.append(byte) {
            case .needMore:
                continue
            case .end:
                return
            case .message(let data):
                guard isCurrent(session) else { return }
                lastStreamActivity = Date()
                let payload: Rpc_LongPollingPayload
                do {
                    payload = try PBLite.unmarshal(data, as: Rpc_LongPollingPayload.self)
                } catch {
                    Self.log.error("Undecodable stream message: \(String(describing: type(of: error)), privacy: .public)")
                    continue
                }
                await handleLongPollPayload(payload, session: session)
                guard isCurrent(session) else { return }
            }
        }
    }

    private func handleLongPollPayload(_ payload: Rpc_LongPollingPayload, session: UInt64) async {
        totalPayloadCountValue &+= 1
        if payload.hasData {
            await handleIncomingRPC(payload.data, session: session)
        } else if payload.hasAck {
            skipCount = Int(payload.ack.count)
        }
        // startRead/heartbeat: ignore
    }

    // MARK: - Incoming Message Handling

    private func handleIncomingRPC(_ raw: Rpc_IncomingRPCMessage, session: UInt64) async {
        // Acknowledge everything, readable or not, or Google delivers it again on every connection.
        if !raw.responseID.isEmpty {
            await sessionHandler.queueMessageAck(raw.responseID)
        }
        guard isCurrent(session) else { return }
        do {
            switch raw.bugleRoute {
            case .pairEvent:
                try await handlePairEvent(raw)
            case .dataEvent:
                try await handleDataEvent(raw, session: session)
            default:
                // Gaia events are rare and mostly used during Gaia pairing.
                break
            }
        } catch {
            Self.log.error("Undecodable event: \(String(describing: error), privacy: .private)")
        }
    }

    private func handlePairEvent(_ raw: Rpc_IncomingRPCMessage) async throws {
        // Pair events are protobuf-encoded bytes in IncomingRPCMessage.messageData.
        let pairData = try Events_RPCPairData(serializedBytes: raw.messageData)

        switch pairData.event {
        case .paired(let paired):
            // Update auth data immediately, then emit success.
            if paired.hasTokenData {
                await authData.updateToken(token: paired.tokenData.tachyonAuthToken, ttl: paired.tokenData.ttl)
            }
            await authData.setMobile(paired.mobile)
            await authData.setBrowser(paired.browser)

            await emitEvent(.pairSuccessful(phoneID: paired.mobile.sourceID, data: paired))
            if let cb = onPaired {
                Task { await cb(paired) }
            }
        case .revoked:
            await emitEvent(.gaiaLoggedOut)
        case .none:
            break
        }
    }

    private func decrypt(_ data: Data, raw: Rpc_IncomingRPCMessage, session: UInt64) async throws -> Data {
        do {
            let decrypted = try await authData.requestCrypto.decrypt(data)
            decryptFailures = 0
            return decrypted
        } catch CryptoError.hmacMismatch {
            guard isCurrent(session) else { throw CancellationError() }
            if skipCount > 0 {
                // Backlog from before this pairing can't be read. That is expected.
                skipCount -= 1
            } else if await isAddressedToThisPairing(raw) {
                decryptFailures += 1
                if decryptFailures == Self.decryptFailureLimit {
                    await finish(session, error: GMClientError.pairingRejected)
                }
            }
            throw CryptoError.hmacMismatch
        }
    }

    private func isAddressedToThisPairing(_ raw: Rpc_IncomingRPCMessage) async -> Bool {
        let browser = await authData.browser?.sourceID
        let mobile = await authData.mobile?.sourceID
        return raw.browser.sourceID == browser && raw.mobile.sourceID == mobile
    }

    private func handleDataEvent(_ raw: Rpc_IncomingRPCMessage, session: UInt64) async throws {
        let msg = try Rpc_RPCMessageData(serializedBytes: raw.messageData)

        var decryptedPayload: Data?
        if !msg.encryptedData.isEmpty {
            decryptedPayload = try await decrypt(msg.encryptedData, raw: raw, session: session)
        } else if !msg.encryptedData2.isEmpty {
            let decrypted = try await decrypt(msg.encryptedData2, raw: raw, session: session)
            decryptedPayload = decrypted

            // Hack: emit a fake account change event on startup (matches Go libgm behavior).
            if let container = try? Events_EncryptedData2Container(serializedBytes: decrypted),
               container.hasAccountChange,
               container.accountChange.account.contains("@")
            {
                await emitEvent(.accountChange(container.accountChange, isFake: true))
            }
        }

        let incoming = SessionHandler.IncomingDataEvent(incoming: raw, message: msg, decryptedData: decryptedPayload)
        if await sessionHandler.receiveResponse(incoming) {
            // Pings report their own answers.
            if msg.action != .notifyDittoActivity {
                await phoneShowedLife(session)
            }
            return
        }
        guard isCurrent(session) else { return }

        var isOld = false
        if skipCount > 0 {
            skipCount -= 1
            isOld = true
        } else {
            await phoneShowedLife(session)
        }

        // Most unsolicited data comes through GET_UPDATES.
        if msg.action == .getUpdates {
            try await handleGetUpdates(incoming: incoming, isOld: isOld)
        }
    }

    private func handleGetUpdates(incoming: SessionHandler.IncomingDataEvent, isOld: Bool) async throws {
        // Special-case logged out marker (matches Go libgm hack).
        if incoming.decryptedData == nil && incoming.message.unencryptedData == Data([0x72, 0x00]) {
            await sessionHandler.sendAckRequest()
            await emitEvent(.gaiaLoggedOut)
            return
        }

        guard let payload = incoming.decryptedData else {
            return
        }

        if !isOld {
            bumpNextDataReceiveCheck(after: configuration.stalledDataInterval)
        }

        let contentHash = Data(SHA256.hash(data: payload))
        let updates = try Events_UpdateEvents(serializedBytes: payload).fillingMissingIDs()
        switch updates.event {
        case .userAlertEvent(let alert):
            if !isOld {
                await emitEvent(.userAlert(alert))
                if alert.alertType == .browserActive {
                    await emitEvent(.browserActive(sessionID: await sessionHandler.currentSessionID))
                }
            }
        case .settingsEvent(let settings):
            await emitEvent(.settings(settings))
        case .browserPresenceCheckEvent:
            // In its own task, so a slow request can't hold up the messages behind it.
            Task { [sessionHandler] in
                try? await sessionHandler.sendRequestNoWait(action: .ackBrowserPresence)
            }
        case .conversationEvent(let evt):
            for conv in evt.data {
                if deduplicateUpdate(id: conv.conversationID, hash: contentHash) {
                    continue
                }
                if isOld { continue }
                await emitEvent(.conversation(conv))
            }
        case .messageEvent(let evt):
            for msg in evt.data {
                if deduplicateUpdate(id: msg.messageID, hash: contentHash) {
                    continue
                }
                await emitEvent(.message(msg, isOld: isOld))
            }
        case .typingEvent(let evt):
            if isOld { return }
            await emitEvent(.typing(evt.data))
        case .accountChange(let evt):
            await emitEvent(.accountChange(evt, isFake: false))
        case .none:
            break
        }
    }

    // MARK: - Deduplication (Go libgm parity)

    private func deduplicateUpdate(id: String, hash: Data) -> Bool {
        let n = recentUpdates.count
        if n > 0 {
            for offset in 1...n {
                let idx = (recentUpdatesPtr + n - offset) % n
                if recentUpdates[idx].id == id {
                    if recentUpdates[idx].hash == hash {
                        return true
                    }
                    break
                }
            }
            recentUpdates[recentUpdatesPtr] = UpdateDedupItem(id: id, hash: hash)
            recentUpdatesPtr = (recentUpdatesPtr + 1) % n
        }
        return false
    }

    // MARK: - No-Data Checks (Go libgm parity)

    func bumpNextDataReceiveCheck(after: TimeInterval) {
        nextDataReceiveCheck = max(nextDataReceiveCheck, Date().addingTimeInterval(after))
    }

    /// Ask the phone to send its current state again.
    private func requestMissedUpdates() {
        Task { [weak self, sessionHandler] in
            await self?.emitEvent(.noDataReceived)
            try? await sessionHandler.requestUpdates(newSession: false)
        }
    }

    // MARK: - Phone Liveness
    //
    // Ported from Go libgm:
    //   - ping every minute, and at once when a request the user is waiting for is slow
    //   - when a ping goes unanswered, ping again at growing intervals; then ask the phone to send
    //     its events again, and then replace the connection
    //   - report the phone as not responding after the first ping of a session fails, or after
    //     several fail in a row: phones doze, so a single missed ping is normal
    //   - anything at all from the phone counts as an answer

    /// A request the user is waiting for is slow: find out now whether the phone is there.
    func shortCircuitPing() async {
        guard isConnected else { return }
        if recoveryTask != nil {
            if !notRespondingSent, pingTimeouts >= configuration.pingAlertTimeoutCount {
                notRespondingSent = true
                await emitEvent(.phoneNotResponding)
            }
            return
        }
        ping(generation, timeout: Self.shortPingTimeout)
    }

    private func pingerLoop(_ session: UInt64) async {
        while isCurrent(session) {
            do {
                try await Task.sleep(nanoseconds: UInt64(configuration.pingInterval * 1_000_000_000))
            } catch { return }
            guard isCurrent(session) else { return }

            if recoveryTask == nil, await shouldPingPhone(), isCurrent(session) {
                ping(session, timeout: Self.defaultPingTimeout)
            }
            if Date() >= nextDataReceiveCheck {
                nextDataReceiveCheck = Date().addingTimeInterval(configuration.stalledDataInterval)
                requestMissedUpdates()
            }
        }
    }

    private func shouldPingPhone() async -> Bool {
        let hasToken = await authData.tachyonAuthToken != nil
        let hasBrowser = await authData.browser != nil
        let useGoogleHost = await authData.shouldUseGoogleHost
        return hasToken && hasBrowser && useGoogleHost
    }

    private func ping(_ session: UInt64, timeout: TimeInterval) {
        guard Date().timeIntervalSince(lastPingTime) >= Self.minPingInterval else { return }
        lastPingTime = Date()
        // The answer is awaited in a separate task, so the loop keeps running its other checks.
        Task { [weak self, sessionHandler] in
            do {
                try await sessionHandler.pingPhone(timeout: timeout)
                await self?.phoneShowedLife(session)
            } catch SessionHandler.SessionError.phoneNotResponding {
                await self?.pingTimedOut(session)
            } catch SessionHandler.SessionError.accountChanged {
                await self?.phoneShowedLife(session)
            } catch SessionHandler.SessionError.connectionClosed {
            } catch is CancellationError {
            } catch {
                await self?.pingFailedToSend(session, error: error)
            }
        }
    }

    private func pingFailedToSend(_ session: UInt64, error: Error) async {
        guard isCurrent(session) else { return }
        pingSendFailures += 1
        await emitEvent(.pingFailed(error: error, count: pingSendFailures))
    }

    private func pingTimedOut(_ session: UInt64) async {
        guard isCurrent(session) else { return }
        pingTimeouts += 1
        if !notRespondingSent, !firstPingDone || pingTimeouts >= configuration.pingAlertTimeoutCount {
            notRespondingSent = true
            await emitEvent(.phoneNotResponding)
            guard isCurrent(session) else { return }
        }
        if recoveryTask == nil, !isBackgroundSession {
            recoveryTask = Task { [weak self] in
                await self?.recoveryLoop(session)
            }
        }
    }

    private func phoneShowedLife(_ session: UInt64) async {
        guard isCurrent(session) else { return }
        let wasFailing = notRespondingSent || pingTimeouts > 0 || pingSendFailures > 0
        let mayHaveMissedEvents = notRespondingSent || pingTimeouts >= Self.rearmAfterTimeouts
        firstPingDone = true
        notRespondingSent = false
        pingTimeouts = 0
        pingSendFailures = 0
        recoveryInterval = Self.initialRecoveryInterval
        recoveryTask?.cancel()
        recoveryTask = nil
        if wasFailing {
            await emitEvent(.phoneRespondingAgain)
        }
        if mayHaveMissedEvents {
            requestMissedUpdates()
        }
    }

    private func recoveryLoop(_ session: UInt64) async {
        var didRearm = false
        while isCurrent(session), pingTimeouts > 0 {
            let interval = recoveryInterval
            do {
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            } catch { return }
            guard isCurrent(session), pingTimeouts > 0 else { return }

            recoveryInterval = min(interval * 2, Self.maxRecoveryInterval)
            if pingTimeouts >= Self.reconnectAfterTimeouts,
               Date().timeIntervalSince(lastRecoveryReconnect) >= interval,
               let reconnect = onRecoveryReconnect
            {
                Self.log.warning("Phone isn't answering pings; reconnecting")
                lastRecoveryReconnect = Date()
                // Reconnecting ends this session, and this task with it, so it runs separately.
                Task { await reconnect() }
                return
            }
            if pingTimeouts >= Self.rearmAfterTimeouts, !didRearm {
                didRearm = true
                try? await sessionHandler.requestUpdates(newSession: true)
                guard isCurrent(session) else { return }
            }
            ping(session, timeout: Self.defaultPingTimeout)
        }
    }

    // MARK: - Events

    private func emitEvent(_ event: GMEvent) async {
        await eventHandler?.handleEvent(event)
    }
}
