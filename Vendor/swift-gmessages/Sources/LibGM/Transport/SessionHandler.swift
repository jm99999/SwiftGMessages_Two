import Foundation
import GMCrypto
import GMProto
@preconcurrency import SwiftProtobuf

/// Parameters for sending a message through the Messaging.SendMessage RPC.
public struct GMSendMessageParams: Sendable {
    public var action: Rpc_ActionType
    public var data: (any SwiftProtobuf.Message)?

    /// Override the outgoing request ID (otherwise a UUID is generated).
    public var requestID: String?

    /// When true, omit TTL from the wrapper message.
    public var omitTTL: Bool

    /// Override TTL in microseconds (0 = use default behavior).
    public var customTTL: Int64

    /// When true, send the payload in `unencryptedProtoData` instead of `encryptedProtoData`.
    public var dontEncrypt: Bool

    /// Override the wrapper message type.
    public var messageType: Rpc_MessageType

    public init(
        action: Rpc_ActionType,
        data: (any SwiftProtobuf.Message)? = nil,
        requestID: String? = nil,
        omitTTL: Bool = false,
        customTTL: Int64 = 0,
        dontEncrypt: Bool = false,
        messageType: Rpc_MessageType = .unknownMessageType
    ) {
        self.action = action
        self.data = data
        self.requestID = requestID
        self.omitTTL = omitTTL
        self.customTTL = customTTL
        self.dontEncrypt = dontEncrypt
        self.messageType = messageType
    }
}

public actor SessionHandler {
    public enum SessionError: Error, LocalizedError, Equatable {
        case phoneNotResponding(timeout: TimeInterval)
        case connectionClosed
        /// The phone answered with a "signed-in account changed" notice instead of a reply.
        case accountChanged

        public var errorDescription: String? {
            switch self {
            case .phoneNotResponding(let timeout):
                return "Phone did not respond within \(Int(timeout)) seconds"
            case .connectionClosed:
                return "Client disconnected before the response was received"
            case .accountChanged:
                return "The Google account on the phone changed. Try again."
            }
        }
    }

    public struct IncomingDataEvent: Sendable {
        public let incoming: Rpc_IncomingRPCMessage
        public let message: Rpc_RPCMessageData
        public let decryptedData: Data?

        public var payloadData: Data {
            if let decryptedData {
                return decryptedData
            }
            if !message.unencryptedData.isEmpty {
                return message.unencryptedData
            }
            return Data()
        }
    }

    private let authData: AuthData
    private let httpClient: GMHTTPClient
    private let tokenRefresher: TokenRefresher

    /// Requests waiting for the phone's reply, keyed by request ID.
    private var responseWaiters: [String: CheckedContinuation<IncomingDataEvent, Error>] = [:]

    /// How many times in a row Google has said this pairing may not send. A few in a row mean the
    /// pairing is gone; one alone can happen to a working pairing.
    private var permissionDenials = 0
    static let permissionDeniedLimit = 3
    private var onPairingRejected: (@Sendable () async -> Void)?

    private let configuration: GMClientConfiguration
    private var onRequestSlow: (@Sendable () async -> Void)?
    private var onRequestError: (@Sendable (Rpc_ActionType, Error) async -> Void)?

    private var ackIDs: Set<String> = []
    private var ackTickerTask: Task<Void, Never>?

    private var sessionID: String

    public init(
        authData: AuthData,
        httpClient: GMHTTPClient,
        configuration: GMClientConfiguration = .default
    ) {
        self.init(
            authData: authData,
            httpClient: httpClient,
            tokenRefresher: TokenRefresher(authData: authData, httpClient: httpClient),
            configuration: configuration
        )
    }

    init(
        authData: AuthData,
        httpClient: GMHTTPClient,
        tokenRefresher: TokenRefresher,
        configuration: GMClientConfiguration
    ) {
        self.authData = authData
        self.httpClient = httpClient
        self.tokenRefresher = tokenRefresher
        self.configuration = configuration
        self.sessionID = UUID().uuidString.lowercased()
    }

    func setOnPairingRejected(_ cb: (@Sendable () async -> Void)?) {
        onPairingRejected = cb
    }

    func setOnRequestSlow(_ cb: (@Sendable () async -> Void)?) {
        onRequestSlow = cb
    }

    func setOnRequestError(_ cb: (@Sendable (Rpc_ActionType, Error) async -> Void)?) {
        onRequestError = cb
    }

    public var currentSessionID: String {
        sessionID
    }

    public func resetSessionID() {
        sessionID = UUID().uuidString.lowercased()
    }

    /// Ask the phone to send its current state, and later events, to this session.
    func requestUpdates(newSession: Bool) async throws {
        if newSession { resetSessionID() }
        try await sendRequestNoWait(action: .getUpdates, requestID: sessionID, omitTTL: true)
    }

    // MARK: - Message Send

    public func sendMessage<Response: SwiftProtobuf.Message>(
        _ params: GMSendMessageParams,
        response: Response.Type
    ) async throws -> Response {
        let resp = try await sendMessageWithResponse(params)
        return try Self.decodeReply(resp)
    }

    public func sendMessageNoWait(_ params: GMSendMessageParams) async throws {
        try await sendMessageNoResponse(params)
    }

    public func sendRequest<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        action: Rpc_ActionType,
        payload: Request,
        messageType: Rpc_MessageType = .bugleMessage,
        encrypt: Bool = true
    ) async throws -> Response {
        let params = GMSendMessageParams(
            action: action,
            data: payload,
            dontEncrypt: !encrypt,
            messageType: messageType
        )
        let resp = try await sendMessageWithResponse(params)
        return try Self.decodeReply(resp)
    }

    public func sendRequest<Response: SwiftProtobuf.Message>(
        action: Rpc_ActionType,
        messageType: Rpc_MessageType = .bugleMessage,
        encrypt: Bool = true
    ) async throws -> Response {
        let params = GMSendMessageParams(
            action: action,
            data: nil,
            dontEncrypt: !encrypt,
            messageType: messageType
        )
        let resp = try await sendMessageWithResponse(params)
        return try Self.decodeReply(resp)
    }

    public func sendRequestNoWait<Request: SwiftProtobuf.Message>(
        action: Rpc_ActionType,
        payload: Request,
        messageType: Rpc_MessageType = .bugleMessage,
        encrypt: Bool = true,
        requestID: String? = nil,
        omitTTL: Bool = false,
        customTTL: Int64 = 0
    ) async throws {
        let params = GMSendMessageParams(
            action: action,
            data: payload,
            requestID: requestID,
            omitTTL: omitTTL,
            customTTL: customTTL,
            dontEncrypt: !encrypt,
            messageType: messageType
        )
        try await sendMessageNoResponse(params)
    }

    public func sendRequestNoWait(
        action: Rpc_ActionType,
        messageType: Rpc_MessageType = .bugleMessage,
        requestID: String? = nil,
        omitTTL: Bool = false,
        customTTL: Int64 = 0
    ) async throws {
        let params = GMSendMessageParams(
            action: action,
            data: nil,
            requestID: requestID,
            omitTTL: omitTTL,
            customTTL: customTTL,
            dontEncrypt: false,
            messageType: messageType
        )
        try await sendMessageNoResponse(params)
    }

    /// Ask the phone for a sign of life. Unlike other requests, a slow or missing answer isn't
    /// reported anywhere else, because the caller is the health check itself.
    func pingPhone(timeout: TimeInterval) async throws {
        var request = Client_NotifyDittoActivityRequest()
        request.success = true
        let params = GMSendMessageParams(action: .notifyDittoActivity, data: request, messageType: .bugleMessage)
        _ = try await sendMessageWithResponse(params, replyTimeout: timeout, reportsProblems: false)
    }

    private static func decodeReply<Response: SwiftProtobuf.Message>(
        _ reply: IncomingDataEvent
    ) throws -> Response {
        if reply.message.encryptedData.isEmpty && !reply.message.encryptedData2.isEmpty {
            throw SessionError.accountChanged
        }
        return try Response(serializedBytes: reply.payloadData).fillingMissingIDs()
    }

    private func post(_ outgoing: Rpc_OutgoingRPCMessage, action: Rpc_ActionType) async throws {
        let useGoogleHost = await authData.shouldUseGoogleHost
        do {
            _ = try await httpClient.post(
                url: useGoogleHost ? GMConstants.sendMessageURLGoogle : GMConstants.sendMessageURL,
                encoding: .pblite,
                request: outgoing,
                response: Rpc_OutgoingRPCResponse.self,
                timeout: 30,
                // Sending a text again after a lost reply could deliver it twice.
                retry: action == .sendMessage ? .onlyIfNotSent : .always
            )
            permissionDenials = 0
        } catch {
            if (error as? GMHTTPError)?.isPermissionDenied == true {
                permissionDenials += 1
                if permissionDenials == Self.permissionDeniedLimit {
                    await onPairingRejected?()
                }
            } else {
                permissionDenials = 0
            }
            throw error
        }
    }

    private func sendMessageNoResponse(_ params: GMSendMessageParams) async throws {
        do {
            try await tokenRefresher.ensureFresh()
            let (_, outgoing) = try await buildMessage(params)
            try await post(outgoing, action: params.action)
        } catch {
            if let onRequestError { await onRequestError(params.action, error) }
            throw error
        }
    }

    private func sendMessageWithResponse(
        _ params: GMSendMessageParams,
        replyTimeout: TimeInterval? = nil,
        reportsProblems: Bool = true
    ) async throws -> IncomingDataEvent {
        let requestID: String
        let outgoing: Rpc_OutgoingRPCMessage
        do {
            try await tokenRefresher.ensureFresh()
            (requestID, outgoing) = try await buildMessage(params)
        } catch {
            if reportsProblems { await onRequestError?(params.action, error) }
            throw error
        }
        try Task.checkCancellation()

        let timeout = replyTimeout ?? Self.hardTimeout(for: params.action, configuration: configuration)
        let sending = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.post(outgoing, action: params.action)
            } catch {
                await self.failRequest(
                    requestID,
                    action: params.action,
                    error: error,
                    reportsProblems: reportsProblems
                )
                return
            }
            // The phone's time to answer starts once Google has accepted the request.
            await self.watchForReply(
                requestID,
                action: params.action,
                timeout: timeout,
                reportsProblems: reportsProblems
            )
        }

        do {
            let reply = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    responseWaiters[requestID] = cont
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelResponse(requestID: requestID, error: CancellationError())
                }
            }
            sending.cancel()
            return reply
        } catch {
            // Disconnecting doesn't take back a request that is already on its way.
            if (error as? SessionError) != .connectionClosed { sending.cancel() }
            throw error
        }
    }

    private func watchForReply(
        _ requestID: String,
        action: Rpc_ActionType,
        timeout: TimeInterval,
        reportsProblems: Bool
    ) async {
        var remaining = timeout
        if reportsProblems, configuration.requestSoftTimeout < timeout {
            do {
                try await Task.sleep(nanoseconds: UInt64(configuration.requestSoftTimeout * 1_000_000_000))
            } catch { return }
            guard responseWaiters[requestID] != nil else { return }
            await onRequestSlow?()
            remaining -= configuration.requestSoftTimeout
        }
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, remaining) * 1_000_000_000))
        } catch { return }
        await failRequest(
            requestID,
            action: action,
            error: SessionError.phoneNotResponding(timeout: timeout),
            reportsProblems: reportsProblems
        )
    }

    private func failRequest(
        _ requestID: String,
        action: Rpc_ActionType,
        error: Error,
        reportsProblems: Bool
    ) async {
        guard responseWaiters[requestID] != nil else { return }
        cancelResponse(requestID: requestID, error: error)
        if reportsProblems { await onRequestError?(action, error) }
    }

    private func cancelResponse(requestID: String, error: Error) {
        if let cont = responseWaiters.removeValue(forKey: requestID) {
            cont.resume(throwing: error)
        }
    }

    public func cancelAllResponseWaiters(
        error: Error = SessionError.connectionClosed
    ) {
        let waiters = responseWaiters
        responseWaiters.removeAll(keepingCapacity: true)
        for (_, continuation) in waiters {
            continuation.resume(throwing: error)
        }
    }

    /// Pairing has its own limits: the phone should show the prompt quickly, but the user then
    /// needs time to find and tap the emoji.
    static func hardTimeout(
        for action: Rpc_ActionType,
        configuration: GMClientConfiguration
    ) -> TimeInterval {
        switch action {
        case .createGaiaPairingClientInit: 20
        case .createGaiaPairingClientFinished: 180
        default: configuration.requestHardTimeout
        }
    }

    private func buildMessage(_ params: GMSendMessageParams) async throws -> (requestID: String, message: Rpc_OutgoingRPCMessage) {
        let requestID = (params.requestID ?? UUID().uuidString).lowercased()
        let crypto = await authData.requestCrypto

        var outgoingData = Rpc_OutgoingRPCData()
        outgoingData.requestID = requestID
        outgoingData.action = params.action
        outgoingData.sessionID = sessionID

        if let payload = params.data {
            let payloadBytes = try payload.serializedData()
            if params.dontEncrypt {
                outgoingData.unencryptedProtoData = payloadBytes
            } else {
                outgoingData.encryptedProtoData = try crypto.encrypt(payloadBytes)
            }
        }

        var msg = Rpc_OutgoingRPCMessage()

        if let mobile = await authData.mobile {
            msg.mobile = mobile
        }

        var dataMsg = Rpc_OutgoingRPCMessage.DataMessage()
        dataMsg.requestID = requestID
        dataMsg.bugleRoute = .dataEvent
        dataMsg.messageData = try outgoingData.serializedData()

        var typeMsg = Rpc_OutgoingRPCMessage.DataMessage.TypeMessage()
        typeMsg.emptyArr = Util_EmptyArr()
        typeMsg.messageType = params.messageType == .unknownMessageType ? .bugleMessage : params.messageType
        dataMsg.messageTypeData = typeMsg
        msg.data = dataMsg

        var auth = Rpc_OutgoingRPCMessage.Auth()
        auth.requestID = requestID
        if let token = await authData.tachyonAuthToken {
            auth.tachyonAuthToken = token
        }
        auth.configVersion = GMConstants.makeConfigVersion()
        msg.auth = auth

        if let dest = await authData.destRegID {
            msg.destRegistrationIds = [dest.uuidString.lowercased()]
        }

        if params.customTTL != 0 {
            msg.ttl = params.customTTL
        } else if !params.omitTTL, let ttl = await authData.tachyonTTL {
            msg.ttl = ttl
        }

        return (requestID, msg)
    }

    // MARK: - Response Handling (called by long poll)

    public func receiveResponse(_ incoming: IncomingDataEvent) async -> Bool {
        // Very hacky way to ignore weird messages that come before real responses.
        if await authData.shouldUseGoogleHost {
            switch incoming.message.action {
            case .createGaiaPairingClientInit, .createGaiaPairingClientFinished:
                break
            default:
                if !incoming.message.unencryptedData.isEmpty && incoming.message.encryptedData.isEmpty {
                    return false
                }
            }
        }

        let key = incoming.message.sessionID
        guard let cont = responseWaiters.removeValue(forKey: key) else {
            return false
        }
        cont.resume(returning: incoming)
        return true
    }

    // MARK: - Ack Batching

    public func queueMessageAck(_ messageID: String) {
        ackIDs.insert(messageID)
    }

    public func startAckInterval() {
        guard ackTickerTask == nil else { return }
        ackTickerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
                await self.sendAckRequest()
            }
        }
    }

    public func stopAckInterval(flush: Bool) async {
        ackTickerTask?.cancel()
        ackTickerTask = nil
        if flush {
            await sendAckRequest()
        }
    }

    public func sendAckRequest() async {
        let ids = ackIDs
        ackIDs.removeAll(keepingCapacity: true)
        guard !ids.isEmpty else { return }

        try? await tokenRefresher.ensureFresh()
        guard let browser = await authData.browser, let token = await authData.tachyonAuthToken else {
            // Can't ack yet; re-queue.
            ackIDs.formUnion(ids)
            return
        }

        var auth = Authentication_AuthMessage()
        auth.requestID = UUID().uuidString.lowercased()
        auth.tachyonAuthToken = token
        auth.network = await authData.authNetwork
        auth.configVersion = GMConstants.makeConfigVersion()

        var req = Client_AckMessageRequest()
        req.authData = auth
        req.emptyArr = Util_EmptyArr()

        req.acks = ids.map { id in
            var m = Client_AckMessageRequest.Message()
            m.requestID = id
            m.device = browser
            return m
        }

        do {
            let useGoogleHost = await authData.shouldUseGoogleHost
            let url = useGoogleHost ? GMConstants.ackMessagesURLGoogle : GMConstants.ackMessagesURL
            _ = try await httpClient.post(
                url: url,
                encoding: .pblite,
                request: req,
                response: Rpc_OutgoingRPCResponse.self,
                timeout: 10
            )
        } catch {
            // Re-queue on failure.
            ackIDs.formUnion(ids)
        }
    }
}
