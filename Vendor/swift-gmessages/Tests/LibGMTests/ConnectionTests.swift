import Foundation
import GMCrypto
import GMProto
import XCTest
@testable import LibGM

/// Answers requests from a script, so connection behaviour can be tested without a network.
private final class ScriptedServer: URLProtocol {
    enum Answer {
        case message(Data)
        case status(Int)
        case fail(URLError.Code)
        /// Sends the bytes, then ends the stream, or leaves it open if `thenClose` is false.
        case stream(Data, thenClose: Bool)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var script: (@Sendable (String, Int) -> Answer)?
    nonisolated(unsafe) private static var counts: [String: Int] = [:]

    /// - Parameter script: Given the last part of the URL and how many times it has been requested,
    ///   starting at 1, returns the answer.
    static func session(_ script: @escaping @Sendable (String, Int) -> Answer) -> URLSession {
        lock.withLock {
            Self.script = script
            counts = [:]
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedServer.self]
        return URLSession(configuration: config)
    }

    static func requestCount(_ name: String) -> Int {
        lock.withLock { counts[name] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let name = request.url!.lastPathComponent
        let answer = Self.lock.withLock { () -> Answer in
            Self.counts[name, default: 0] += 1
            return Self.script!(name, Self.counts[name]!)
        }
        switch answer {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .status(let status):
            respond(status: status)
            client?.urlProtocolDidFinishLoading(self)
        case .message(let data):
            respond(status: 200)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let data, let thenClose):
            respond(status: 200)
            client?.urlProtocol(self, didLoad: data)
            if thenClose { client?.urlProtocolDidFinishLoading(self) }
        }
    }

    private func respond(status: Int) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": GMConstants.contentTypePBLite]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
}

private actor EventLog: GMEventHandler {
    private(set) var names: [String] = []
    private(set) var messages: [(id: String, isOld: Bool)] = []
    private(set) var fatalError: Error?

    func handleEvent(_ event: GMEvent) {
        switch event {
        case .listenFatalError(let error):
            fatalError = error
            names.append("fatal")
        case .listenTemporaryError: names.append("temporary")
        case .listenRecovered: names.append("recovered")
        case .gaiaLoggedOut: names.append("loggedOut")
        case .authTokenRefreshed: names.append("tokenRefreshed")
        case .message(let message, let isOld): messages.append((message.messageID, isOld))
        default: break
        }
    }
}

final class ConnectionTests: XCTestCase {
    private static let openStream = Data("[[".utf8)
    private static let emptyReply = try! PBLite.marshal(Rpc_OutgoingRPCResponse())
    private static let receive = "ReceiveMessages"
    private static let send = "SendMessage"
    private static let refresh = "RegisterRefresh"

    private static let quick = LongPollConnection.Timing(
        minimumStreamLife: 0, firstRetry: 0.02, retryStep: 0.02, longestRetry: 0.1
    )

    private func pairedAuth(tokenLifetime: TimeInterval = 24 * 60 * 60) async -> AuthData {
        let auth = AuthData()
        var browser = Authentication_Device()
        browser.sourceID = "browser"
        var mobile = Authentication_Device()
        mobile.sourceID = "mobile"
        await auth.setBrowser(browser)
        await auth.setMobile(mobile)
        await auth.updateToken(token: Data([1]), ttl: Int64(tokenLifetime * 1_000_000))
        return auth
    }

    private func makeClient(
        auth: AuthData,
        log: EventLog,
        script: @escaping @Sendable (String, Int) -> ScriptedServer.Answer
    ) async -> GMClient {
        let http = GMHTTPClient(authData: auth, session: ScriptedServer.session(script))
        return await GMClient(authData: auth, httpClient: http, eventHandler: log, timing: Self.quick)
    }

    private static func newToken() throws -> Data {
        var response = Authentication_RegisterRefreshResponse()
        response.tokenData.tachyonAuthToken = Data([9])
        response.tokenData.ttl = 86_400_000_000
        return try PBLite.marshal(response)
    }

    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting until \(what)")
    }

    /// One incoming "new message" event, encrypted the way the phone does it.
    private static func messageEvent(id: String, crypto: AESCTRHelper) throws -> Rpc_LongPollingPayload {
        var message = Conversations_Message()
        message.anotherMessageID.messageID = id
        message.someKindOfGroupID.conversationID = "conversation"
        var update = Events_UpdateEvents()
        update.messageEvent.data = [message]
        var data = Rpc_RPCMessageData()
        data.action = .getUpdates
        data.sessionID = "unrelated"
        data.encryptedData = try crypto.encrypt(update.serializedData())
        return try event(data, responseID: "response-\(id)")
    }

    private static func event(_ data: Rpc_RPCMessageData, responseID: String) throws -> Rpc_LongPollingPayload {
        var payload = Rpc_LongPollingPayload()
        payload.data.responseID = responseID
        payload.data.bugleRoute = .dataEvent
        payload.data.messageData = try data.serializedData()
        payload.data.browser.sourceID = "browser"
        payload.data.mobile.sourceID = "mobile"
        return payload
    }

    private static func stream(_ payloads: [Rpc_LongPollingPayload]) throws -> Data {
        var data = openStream
        for (index, payload) in payloads.enumerated() {
            if index > 0 { data.append(UInt8(ascii: ",")) }
            data.append(try PBLite.marshal(payload))
        }
        return data
    }

    // MARK: - Stream format

    func testSplitterCutsAtCompleteMessages() throws {
        var splitter = PBLiteStreamSplitter()
        var messages: [String] = []
        var ended = false
        for byte in Data(#"[[[1,"a]\"[",[2]],\#n[null,{"3":"}"}]]]"#.utf8) {
            switch try splitter.append(byte) {
            case .needMore: break
            case .message(let data): messages.append(String(decoding: data, as: UTF8.self))
            case .end: ended = true
            }
            if ended { break }
        }
        XCTAssertEqual(messages, [#"[1,"a]\"[",[2]]"#, #"[null,{"3":"}"}]"#])
        XCTAssertTrue(ended)
    }

    func testSplitterRejectsOtherContent() {
        var splitter = PBLiteStreamSplitter()
        XCTAssertThrowsError(try splitter.append(UInt8(ascii: "<")))
    }

    // MARK: - Reconnecting

    func testEndedStreamReopensWithoutReportingAProblem() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { name, count in
            guard name == Self.receive else { return .message(Self.emptyReply) }
            return .stream(Self.openStream, thenClose: count < 4)
        }
        try await client.connect()
        try await waitUntil("the stream was reopened") { ScriptedServer.requestCount(Self.receive) == 4 }
        let names = await log.names
        XCTAssertEqual(names, [])
        let connected = await client.isConnected
        XCTAssertTrue(connected)
        await client.disconnect()
    }

    func testRepeatedFailuresAreReportedOnceAndThenRecover() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { name, count in
            guard name == Self.receive else { return .message(Self.emptyReply) }
            return count < 5 ? .fail(.notConnectedToInternet) : .stream(Self.openStream, thenClose: false)
        }
        try await client.connect()
        try await waitUntil("recovery was reported") { await log.names.contains("recovered") }
        let names = await log.names
        XCTAssertEqual(names, ["temporary", "recovered"])
        await client.disconnect()
    }

    func testDisconnectWhileConnectingStaysDisconnected() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { _, _ in .fail(.notConnectedToInternet) }
        let connecting = Task { try await client.connect() }
        try await waitUntil("connecting started") { ScriptedServer.requestCount(Self.receive) > 0 }
        await client.disconnect()
        do {
            try await connecting.value
            XCTFail("Expected the attempt to be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let connected = await client.isConnected
        XCTAssertFalse(connected)
        let names = await log.names
        XCTAssertFalse(names.contains("fatal"))
    }

    // MARK: - Sign-in

    func testRefusedStreamGetsOneNewTokenBeforeGivingUp() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let token = try Self.newToken()
        let client = await makeClient(auth: auth, log: log) { name, count in
            switch name {
            case Self.receive: return count == 1 ? .status(401) : .stream(Self.openStream, thenClose: false)
            case Self.refresh: return .message(token)
            default: return .message(Self.emptyReply)
            }
        }
        try await client.connect()
        let names = await log.names
        XCTAssertEqual(names, ["tokenRefreshed"])
        let saved = await auth.tachyonAuthToken
        XCTAssertEqual(saved, Data([9]))
        await client.disconnect()
    }

    func testRejectedLoginIsReported() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { _, _ in .status(401) }
        do {
            try await client.connect()
            XCTFail("Expected the login to be rejected")
        } catch {
            XCTAssertEqual(error as? GMClientError, .loginRejected)
        }
        try await waitUntil("the rejection was reported") { await log.fatalError != nil }
        let reported = await log.fatalError as? GMClientError
        XCTAssertEqual(reported, .loginRejected)
    }

    func testSimultaneousRequestsShareOneTokenRefresh() async throws {
        let auth = await pairedAuth(tokenLifetime: 10)
        let token = try Self.newToken()
        let session = ScriptedServer.session { _, _ in .message(token) }
        let refresher = TokenRefresher(authData: auth, httpClient: GMHTTPClient(authData: auth, session: session))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { try await refresher.ensureFresh() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(ScriptedServer.requestCount(Self.refresh), 1)
    }

    func testUnreachableRefreshStillAllowsAValidToken() async throws {
        let auth = await pairedAuth(tokenLifetime: 600)
        let session = ScriptedServer.session { _, _ in .status(400) }
        let refresher = TokenRefresher(authData: auth, httpClient: GMHTTPClient(authData: auth, session: session))
        try await refresher.ensureFresh()
    }

    // MARK: - Background

    func testBackgroundConnectionWithNothingNewSucceeds() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { name, _ in
            name == Self.receive ? .stream(Self.openStream, thenClose: false) : .message(Self.emptyReply)
        }
        let connectedDuringWork = expectation(description: "work ran while connected")
        try await client.connectBackground {
            if await client.isConnected { connectedDuringWork.fulfill() }
        }
        await fulfillment(of: [connectedDuringWork], timeout: 1)
        let connected = await client.isConnected
        XCTAssertFalse(connected)
    }

    func testBackgroundConnectionStopsWhenCancelled() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let client = await makeClient(auth: auth, log: log) { name, _ in
            name == Self.receive ? .stream(Self.openStream, thenClose: false) : .message(Self.emptyReply)
        }
        let sync = Task { try await client.connectBackground() }
        try await waitUntil("the stream opened") { ScriptedServer.requestCount(Self.receive) == 1 }
        let started = Date()
        sync.cancel()
        _ = try? await sync.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        let connected = await client.isConnected
        XCTAssertFalse(connected)
    }

    // MARK: - Incoming events

    func testBacklogIsMarkedOldAndMissingIDsAreFilled() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        let crypto = await auth.requestCrypto
        var ack = Rpc_LongPollingPayload()
        ack.ack.count = 2
        // The first backlog event was encrypted for an earlier pairing. It still counts.
        let data = try Self.stream([
            ack,
            Self.messageEvent(id: "unreadable", crypto: AESCTRHelper()),
            Self.messageEvent(id: "backlog", crypto: crypto),
            Self.messageEvent(id: "live", crypto: crypto),
        ])
        let client = await makeClient(auth: auth, log: log) { name, _ in
            name == Self.receive ? .stream(data, thenClose: false) : .message(Self.emptyReply)
        }
        try await client.connect()
        try await waitUntil("both messages arrived") { await log.messages.count == 2 }
        let messages = await log.messages
        XCTAssertEqual(messages.map(\.id), ["backlog", "live"])
        XCTAssertEqual(messages.map(\.isOld), [true, false])
        await client.disconnect()
    }

    func testUnpairingOnThePhoneIsNoticed() async throws {
        let auth = await pairedAuth()
        let log = EventLog()
        var marker = Rpc_RPCMessageData()
        marker.action = .getUpdates
        marker.unencryptedData = Data([0x72, 0x00])
        let data = try Self.stream([Self.event(marker, responseID: "unpaired")])
        let client = await makeClient(auth: auth, log: log) { name, _ in
            name == Self.receive ? .stream(data, thenClose: false) : .message(Self.emptyReply)
        }
        try await client.connect()
        try await waitUntil("the unpairing was reported") { await log.names.contains("loggedOut") }
        await client.disconnect()
    }

    // MARK: - Sending

    func testLostTextMessageIsNotSentAgain() async throws {
        let auth = await pairedAuth()
        let http = GMHTTPClient(
            authData: auth,
            session: ScriptedServer.session { _, _ in .fail(.networkConnectionLost) }
        )
        let handler = SessionHandler(authData: auth, httpClient: http)
        do {
            let _: Client_SendMessageResponse = try await handler.sendRequest(
                action: .sendMessage,
                payload: Client_SendMessageRequest()
            )
            XCTFail("Expected the request to fail")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        XCTAssertEqual(ScriptedServer.requestCount(Self.send), 1)
    }

    // MARK: - Protocol additions

    func testContactPagingFieldsRoundTrip() throws {
        var request = Client_ListContactsRequest()
        request.pageToken = "next"
        request.i1 = 1
        XCTAssertEqual(try Client_ListContactsRequest(serializedBytes: request.serializedData()), request)
        // Field 3, length-delimited, 4 bytes.
        XCTAssertEqual(try request.serializedData().prefix(6), Data([0x1a, 4]) + Data("next".utf8))

        var response = Client_ListContactsResponse()
        response.contacts = [Conversations_Contact()]
        response.nextPageToken = "more"
        XCTAssertEqual(try Client_ListContactsResponse(serializedBytes: response.serializedData()), response)
        XCTAssertEqual(try Client_ListContactsResponse(jsonString: response.jsonString()), response)
    }

    func testMuteActionsUseTheProtocolNumbers() {
        XCTAssertEqual(Client_ConversationActionStatus.muteConversation.rawValue, 5)
        XCTAssertEqual(Client_ConversationActionStatus(rawValue: 6), .unmuteConversation)
    }

    func testStandardReactionsUseTheirOwnType() {
        XCTAssertEqual(Conversations_EmojiType(emoji: "👍"), .like)
        XCTAssertEqual(Conversations_EmojiType(emoji: "❤️"), .redHeart)
        XCTAssertEqual(Conversations_EmojiType(emoji: "🎉"), .custom)
    }

    func testMediaTypesForAppleFiles() {
        XCTAssertEqual(MediaTypes.formatFor(mimeType: "audio/x-m4a"), .audioMp4)
        XCTAssertEqual(MediaTypes.extensionFor(format: .textVcard), "vcf")
        XCTAssertEqual(MediaTypes.extensionFor(format: .imageUnspecified), "bin")
    }
}
