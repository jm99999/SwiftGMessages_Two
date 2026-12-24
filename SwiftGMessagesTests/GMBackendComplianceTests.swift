import Foundation
import GMProto
import LibGM
import Testing
@testable import SwiftGMessages

@Suite(.serialized)
@MainActor
struct GMBackendComplianceTests {
    @Test
    func pushConfigParsesBase64AndBase64URL() {
        let bytes = Data([0xFB, 0xEF, 0x10, 0x11])
        let standard = bytes.base64EncodedString() // ++8QEQ==
        let urlSafe = standard
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        #expect(GMPushConfiguration.decodeBase64Flexible(standard) == bytes)
        #expect(GMPushConfiguration.decodeBase64Flexible(urlSafe) == bytes)
        #expect(GMPushConfiguration.decodeBase64Flexible("!!!!") == nil)
    }

    @Test
    func authInvalidationClassifierMatchesExpectedErrors() {
        #expect(GMAppModel.shouldInvalidateSession(for: GMClientError.loginRejected))
        // One refused request isn't proof: the library gets a fresh token and tries again first.
        #expect(!GMAppModel.shouldInvalidateSession(for: GMClientError.pairingRejected))
        #expect(!GMAppModel.shouldInvalidateSession(for: GMHTTPError.httpError(statusCode: 401, body: nil)))
        #expect(!GMAppModel.shouldInvalidateSession(for: GMHTTPError.httpError(statusCode: 500, body: nil)))
    }

    @Test
    func mergeConversationsDedupesByIDKeepingNewestTimestamp() {
        var older = Conversations_Conversation()
        older.conversationID = "conv-a"
        older.lastMessageTimestamp = 10

        var newer = Conversations_Conversation()
        newer.conversationID = "conv-a"
        newer.lastMessageTimestamp = 20

        var other = Conversations_Conversation()
        other.conversationID = "conv-b"
        other.lastMessageTimestamp = 15

        let merged = GMAppModel.mergeConversations(
            existing: [older],
            incoming: [newer, other]
        )

        #expect(merged.count == 2)
        #expect(merged.first(where: { $0.conversationID == "conv-a" })?.lastMessageTimestamp == 20)
        #expect(merged.first(where: { $0.conversationID == "conv-b" })?.lastMessageTimestamp == 15)
    }

    @Test
    func googleCookiesNeedTheMessagesSiteSession() {
        func cookie(_ name: String, _ domain: String, _ value: String = "v") -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
        }
        let account = ["SID", "HSID", "SSID", "APISID", "SAPISID"].map { cookie($0, ".google.com") }
        let accountsOSID = cookie("OSID", "accounts.google.com", "wrong")

        #expect(GoogleSessionCookies.extract(from: account + [accountsOSID]) == nil)

        let result = GoogleSessionCookies.extract(
            from: account + [accountsOSID, cookie("OSID", "messages.google.com", "right"), cookie("NID", ".google.com")]
        )
        #expect(result?["OSID"] == "right")
        #expect(result?["NID"] == nil)
        #expect(result?.count == 6)
    }

    @Test
    func googlePairingShowsEmojiAndCanBeCancelled() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let client = MockClient(isLoggedIn: false)
        let model = GMAppModel(store: store, clientFactory: MockClientFactory(loadedClient: client))

        model.startGooglePairing(credentials: GooglePairingCredentials(
            cookies: ["SID": "x"],
            botGuard: GMBotGuardToken(snapshot: "snap", salt: Data("salt".utf8))
        ))
        for _ in 0..<100 where model.pairingEmoji == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(model.pairingEmoji == "🦊")
        #expect(model.screen == .pairing)
        #expect(client.googlePairingCookies == ["SID": "x"])
        #expect(client.googlePairingBotGuard?.snapshot == "snap")

        await model.cancelPairing()
        #expect(model.pairingEmoji == nil)
        #expect(model.screen == .needsPairing)
        #expect(client.googlePairingCancelled)
        #expect(model.errorMessage == nil)
    }

    @Test
    func googlePairingFailureExplainsTheProblem() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let client = MockClient(isLoggedIn: false)
        client.googlePairingError = PairingError.incorrectEmoji
        let model = GMAppModel(store: store, clientFactory: MockClientFactory(loadedClient: client))

        model.startGooglePairing(credentials: GooglePairingCredentials(cookies: ["SID": "x"], botGuard: nil))
        for _ in 0..<100 where model.errorMessage == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(model.screen == .needsPairing)
        #expect(model.errorMessage?.contains("different emoji") == true)
        #expect(model.pairingReport != nil)
    }

    @Test
    func pairingReportHasGoogleDetailsButNoSecrets() {
        let body = #"[7,"denied for me@example.com secret-cookie",[["type.googleapis.com/x.TachyonError",[49]]]]"#
        var response = Authentication_ErrorResponse()
        response.type = 7
        response.message = "denied"
        let error = GMPairingStepError(
            step: .start,
            underlying: GMHTTPError.requestError(statusCode: 403, body: Data(body.utf8), response: response)
        )

        let report = GMPairingReport.make(for: error, cookies: ["SID": "secret-cookie"])
        #expect(report.contains("Step: 2."))
        #expect(report.contains("HTTP status: 403"))
        #expect(report.contains("Google code: 49"))
        #expect(report.contains("present: SID"))
        #expect(!report.contains("secret-cookie"))
        #expect(!report.contains("me@example.com"))
        #expect(GMAppModel.googlePairingErrorMessage(for: error).contains("code 49"))
    }

    @Test
    func startWithInvalidStoredSessionRoutesToPairing() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let mockClient = MockClient(isLoggedIn: false)
        let factory = MockClientFactory(loadedClient: mockClient)
        let model = GMAppModel(store: store, clientFactory: factory)

        await model.start()

        #expect(model.screen == .needsPairing)
        #expect(model.errorMessage != nil)
    }

    @Test
    func listenTemporaryErrorDoesNotTriggerExplicitReconnect() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let mockClient = MockClient(isLoggedIn: true)
        let factory = MockClientFactory(loadedClient: mockClient)
        let model = GMAppModel(store: store, clientFactory: factory)

        await model.start()
        await model.handle(.listenTemporaryError(NSError(domain: "Test", code: 1)))
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        let reconnectCalls = mockClient.reconnectCalls
        #expect(reconnectCalls == 0)
    }

    @Test
    func pushRegistrationSkipsUnchangedConfigFingerprint() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let mockClient = MockClient(isLoggedIn: true)
        let factory = MockClientFactory(loadedClient: mockClient)
        let model = GMAppModel(store: store, clientFactory: factory)

        await model.start()

        let p256dh = Data([1, 2, 3, 4]).base64EncodedString()
        let auth1 = Data([5, 6, 7, 8]).base64EncodedString()
        let auth2 = Data([9, 10, 11, 12]).base64EncodedString()

        model.updatePushConfiguration {
            $0.enabled = true
            $0.endpointURL = "https://push.example.test/endpoint"
            $0.p256dh = p256dh
            $0.auth = auth1
        }
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        #expect(mockClient.registerPushCalls == 1)

        // No effective change -> no additional registration.
        model.updatePushConfiguration {
            $0.enabled = true
            $0.endpointURL = "https://push.example.test/endpoint"
            $0.p256dh = p256dh
            $0.auth = auth1
        }
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        #expect(mockClient.registerPushCalls == 1)

        // Fingerprint change -> registration should run again.
        model.updatePushConfiguration {
            $0.auth = auth2
        }
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        #expect(mockClient.registerPushCalls == 2)
    }

    @Test
    func conversationFoldersMapToBackendFolders() {
        #expect(GMAppModel.ConversationFolder.inbox.requestFolder == .inbox)
        #expect(GMAppModel.ConversationFolder.archive.requestFolder == .archive)
        #expect(GMAppModel.ConversationFolder.spam.requestFolder == .spamBlocked)
    }

    @Test
    func contactRefreshLoadsAllAndFrequentContacts() async throws {
        let store = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        var alice = Conversations_Contact()
        alice.name = "Alice"
        alice.number.number = "+15550000001"

        var bob = Conversations_Contact()
        bob.name = "Bob"
        bob.number.number = "+15550000002"

        let mockClient = MockClient(isLoggedIn: true)
        mockClient.contacts = [bob, alice]
        mockClient.topContacts = [alice]
        let model = GMAppModel(
            store: store,
            clientFactory: MockClientFactory(loadedClient: mockClient)
        )

        await model.start()

        // Contacts now refresh off the critical path, so wait for the background load.
        for _ in 0..<200 where model.contacts.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(model.contacts.map(\.name) == ["Alice", "Bob"])
        #expect(model.topContacts.map(\.name) == ["Alice"])
        #expect(model.contactsStatusText == "2 contacts")
    }
}
