import XCTest
import GMCrypto
@testable import LibGM

private final class SuccessfulURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": GMConstants.contentTypePBLite]
        )!
        let body = try! PBLite.marshal(Rpc_OutgoingRPCResponse())
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class LibGMTests: XCTestCase {
    func testJavaByteHashWrapsLikeInt32() {
        XCTAssertEqual(PairingSession.byteHash(Data(repeating: 0xff, count: 32)), -1824556543)
    }

    func testPairingEmojiV1PreservesProtocolOrder() {
        XCTAssertEqual(PairingEmojis.v1.first, "😅")
        XCTAssertEqual(PairingEmojis.v1.filter { $0 == "🍞" }.count, 1)
        XCTAssertEqual(Array(PairingEmojis.v1.suffix(14)), [
            "🍋‍🟩", "🐦‍🔥", "🐲", "🪅", "🦜", "🏺", "🗿", "🫐", "⛽", "🍱", "🥡", "🧋", "🍼", "📐",
        ])
    }

    func testGaiaPrimaryDevicesUsesBothLists() {
        var phone = Authentication_RPCGaiaData.UnknownContainer.Item4()
        phone.destOrSourceUuid = "phone"
        phone.unknownInt3 = 4
        phone.item8.unknownInt1 = 1
        phone.item8.unknownTimestamp = 5
        var browser = phone
        browser.destOrSourceUuid = "browser"
        browser.unknownInt3 = 6
        var legacy = Authentication_RPCGaiaData.UnknownContainer.Item2.Item1()
        legacy.destOrSourceUuid = "legacy"
        legacy.unknownInt4 = 1

        var response = Authentication_SignInGaiaResponse()
        response.deviceData.unknownItems2 = [legacy]
        response.deviceData.unknownItems3 = [phone, browser, phone]

        XCTAssertEqual(GMClient.gaiaPrimaryDevices(from: response).map(\.regID), ["phone", "legacy"])
    }

    func testGoogleErrorCodeSeparatesSecurityCheckFromAccountRefusal() {
        func error(_ json: String) -> GMHTTPError {
            var response = Authentication_ErrorResponse()
            response.type = 7
            return .requestError(statusCode: 403, body: Data(json.utf8), response: response)
        }
        let type = "type.googleapis.com/google.internal.communications.instantmessaging.v1.TachyonError"
        XCTAssertEqual(error(#"[7,"denied",[["\#(type)",[49]]]]"#).googleErrorCode, 49)
        XCTAssertEqual(error(#"[7,"denied",[["\#(type)",["49"]]]]"#).googleErrorCode, 49)
        XCTAssertEqual(error(#"[7,"denied",[["\#(type)",[1]]]]"#).googleErrorCode, 1)
        XCTAssertNil(error(#"[7,"denied"]"#).googleErrorCode)
        XCTAssertTrue(error(#"[7,"denied"]"#).isPermissionDenied)
    }

    func testBotGuardTokenEncodesIntoSignInRequest() throws {
        var token = Authentication_BotGuardToken()
        token.snapshot = "snapshot-value"
        token.salt = Data("SALT".utf8)
        token.unknownInt3 = 1
        token.isRetry = 1
        var inner = Authentication_SignInGaiaRequest.Inner()
        inner.botGuardToken = token
        var request = Authentication_SignInGaiaRequest()
        request.inner = inner

        // Round-trips through binary and pblite with the token at field 39.
        let binary: [UInt8] = try request.serializedBytes()
        let fromBinary = try Authentication_SignInGaiaRequest(serializedBytes: binary)
        XCTAssertEqual(fromBinary.inner.botGuardToken.snapshot, "snapshot-value")
        XCTAssertEqual(fromBinary.inner.botGuardToken.salt, Data("SALT".utf8))
        XCTAssertEqual(fromBinary.inner.botGuardToken.isRetry, 1)

        let pblite = try PBLite.marshal(request)
        let fromPBLite = try PBLite.unmarshal(pblite, as: Authentication_SignInGaiaRequest.self)
        XCTAssertEqual(fromPBLite.inner.botGuardToken.snapshot, "snapshot-value")
    }

    func testGaiaFinishContainerCarriesPrivateAPIConfirmation() throws {
        var container = Authentication_GaiaPairingRequestContainer()
        container.privateAPIConfirmation = "ack"
        let round = try Authentication_GaiaPairingRequestContainer(serializedBytes: container.serializedBytes() as [UInt8])
        XCTAssertEqual(round.privateAPIConfirmation, "ack")
    }

    func testPairingRequestsHaveTheirOwnTimeouts() {
        let configuration = GMClientConfiguration.default
        XCTAssertEqual(SessionHandler.hardTimeout(for: .createGaiaPairingClientInit, configuration: configuration), 20)
        XCTAssertEqual(SessionHandler.hardTimeout(for: .createGaiaPairingClientFinished, configuration: configuration), 180)
        XCTAssertEqual(SessionHandler.hardTimeout(for: .listContacts, configuration: configuration), 60)
    }

    func testBinaryHKDFInfoMatchesReferenceVector() {
        let output = HKDFHelper.deriveKey(
            inputKeyMaterial: Data((0..<32).map(UInt8.init)),
            salt: Data("UKEY2 v1 auth".utf8),
            info: Data([0xff, 0x00, 0x80, 0x01])
        )
        XCTAssertEqual(
            output.map { String(format: "%02x", $0) }.joined(),
            "ec2bba00ab7f7ee814829dcafee903e25c35ac201c74579097f931ec958b3491"
        )
    }

    func testSendMessageBuilderPopulatesProtocolIdentifiers() {
        var sim = Settings_SIMPayload()
        sim.simnumber = 1
        let request = GMSendMessageBuilder.make(
            conversationID: "conversation",
            messageInfo: [GMSendMessageBuilder.textInfo("hello")],
            options: GMSendMessageOptions(
                temporaryID: "A8E144D1-0F36-4690-B584-1148AC9C8DF3",
                participantID: "participant",
                simPayload: sim,
                forceRCS: true,
                replyToMessageID: "reply"
            )
        )

        XCTAssertEqual(request.tmpID, "a8e144d1-0f36-4690-b584-1148ac9c8df3")
        XCTAssertEqual(request.messagePayload.tmpID, request.tmpID)
        XCTAssertEqual(request.messagePayload.tmpID2, request.tmpID)
        XCTAssertEqual(request.messagePayload.conversationID, "conversation")
        XCTAssertEqual(request.messagePayload.participantID, "participant")
        XCTAssertEqual(request.messagePayload.messageInfo.first?.messageContent.content, "hello")
        XCTAssertEqual(request.simpayload.simnumber, 1)
        XCTAssertTrue(request.forceRcs)
        XCTAssertEqual(request.reply.messageID, "reply")
    }

    func testSessionRequestHasHardTimeout() async throws {
        let auth = AuthData()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SuccessfulURLProtocol.self]
        let http = GMHTTPClient(authData: auth, session: URLSession(configuration: config))
        let handler = SessionHandler(
            authData: auth,
            httpClient: http,
            configuration: GMClientConfiguration(requestSoftTimeout: 0.01, requestHardTimeout: 0.05)
        )

        do {
            let _: Client_IsBugleDefaultResponse = try await handler.sendRequest(action: .isBugleDefault)
            XCTFail("Expected hard timeout")
        } catch let error as SessionHandler.SessionError {
            XCTAssertEqual(error, .phoneNotResponding(timeout: 0.05))
        }
    }

    func testDisconnectCancelsPendingRequest() async throws {
        let auth = AuthData()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SuccessfulURLProtocol.self]
        let http = GMHTTPClient(authData: auth, session: URLSession(configuration: config))
        let handler = SessionHandler(
            authData: auth,
            httpClient: http,
            configuration: GMClientConfiguration(requestHardTimeout: 10)
        )
        let request = Task { () throws -> Client_IsBugleDefaultResponse in
            try await handler.sendRequest(action: .isBugleDefault)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await handler.cancelAllResponseWaiters()

        do {
            _ = try await request.value
            XCTFail("Expected disconnect cancellation")
        } catch let error as SessionHandler.SessionError {
            XCTAssertEqual(error, .connectionClosed)
        }
    }

    func testFileStoreUsesRestrictivePermissions() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("swift-gmessages-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AuthDataStore(directoryURL: directory)
        try await store.save(AuthData())

        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: store.filePath)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testStableConversationIdentityPrefersRCSGroupID() {
        var nested = Conversations_SomeKindOfGroupID.NestedID()
        nested.id = "group-id"
        nested.conferenceUri = "sip:group@example.invalid"
        var group = Conversations_SomeKindOfGroupID()
        group.nestedID = nested
        var conversation = Conversations_Conversation()
        conversation.someKindOfGroupID = group

        let identity = GMStableConversationIdentity.make(conversation: conversation)
        XCTAssertEqual(identity.stableID, "rcs:group-id")
        XCTAssertEqual(identity.rcsConferenceURI, "sip:group@example.invalid")
    }

    func testIncomingMediaSourceSelection() {
        var inline = Conversations_MediaContent()
        inline.mediaData = Data([1, 2, 3])
        XCTAssertEqual(inline.incomingSource, .inline(Data([1, 2, 3])))

        var thumbnail = Conversations_MediaContent()
        thumbnail.thumbnailMediaID = "thumbnail"
        thumbnail.thumbnailDecryptionKey = Data([4, 5])
        XCTAssertEqual(
            thumbnail.incomingSource,
            .thumbnail(mediaID: "thumbnail", decryptionKey: Data([4, 5]), needsFullSizeRequest: true)
        )
    }

    func testGaiaDeviceSwitcherRoundTrip() async {
        let client = await GMClient()

        await client.setGaiaDeviceSwitcher(7)
        let value = await client.getGaiaDeviceSwitcher()

        XCTAssertEqual(value, 7)
    }

    func testConnectBackgroundRequiresLogin() async {
        let client = await GMClient()

        do {
            try await client.connectBackground()
            XCTFail("Expected connectBackground to throw when not logged in")
        } catch let error as GMClientError {
            XCTAssertEqual(error, .notLoggedIn)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}
