import Foundation
import GMProto
import LibGM

/// What the app needs from the Google Messages client. Tests use their own version.
nonisolated protocol GMClientProtocol: AnyObject, Sendable {
    var isConnected: Bool { get async }
    var isLoggedIn: Bool { get async }

    func connect() async throws
    func disconnect() async
    func reconnect() async throws
    /// Opens a short connection, runs `whileConnected`, and closes it again.
    func connectBackground(whileConnected: @escaping @concurrent @Sendable () async -> Void) async throws
    /// Skips the wait before the next connection attempt, if there is one.
    func retryConnectionNow() async

    func startLogin() async throws -> String
    /// Starts Google account pairing and returns the emoji to tap on the phone.
    /// `choosePhone` gets the phones on the account if there is more than one, and returns the ID of one.
    func startGooglePairing(
        cookies: [String: String],
        botGuard: GMBotGuardToken?,
        choosePhone: @escaping @MainActor @Sendable ([GMPairablePhone]) async throws -> String
    ) async throws -> String
    /// Waits for the emoji to be tapped on the phone.
    func finishGooglePairing() async throws
    func cancelGooglePairing() async
    func saveAuthData(to store: AuthDataStore) async throws
    func unpair() async throws

    func listConversationsPage(
        count: Int,
        folder: Client_ListConversationsRequest.Folder,
        cursor: Client_Cursor?
    ) async throws -> Client_ListConversationsResponse

    func listContacts() async throws -> [Conversations_Contact]
    func listTopContacts() async throws -> [Conversations_Contact]

    func fetchMessages(
        conversationID: String,
        count: Int,
        cursor: Client_Cursor?
    ) async throws -> (messages: [Conversations_Message], cursor: Client_Cursor?)

    func sendMessage(_ request: Client_SendMessageRequest) async throws -> Client_SendMessageResponse
    func uploadMedia(data: Data, fileName: String, mimeType: String) async throws -> Conversations_MediaContent
    func downloadMedia(mediaID: String, decryptionKey: Data) async throws -> Data

    // These return whether the phone reported success.
    func deleteMessage(messageID: String) async throws -> Bool
    func sendReaction(
        messageID: String,
        emoji: String,
        action: Client_SendReactionRequest.Action,
        simPayload: Settings_SIMPayload?
    ) async throws -> Bool
    func updateConversationStatus(
        conversationID: String,
        status: Conversations_ConversationStatus
    ) async throws -> Bool

    func getConversation(id conversationID: String) async throws -> Conversations_Conversation

    func getOrCreateConversation(
        numbers: [String],
        rcsGroupName: String?,
        createRCSGroup: Bool
    ) async throws -> Client_GetOrCreateConversationResponse

    func markRead(conversationID: String, messageID: String) async throws
    func setTyping(conversationID: String, isTyping: Bool, simPayload: Settings_SIMPayload?) async throws
    func registerPush(keys: PushKeys) async throws
}

actor GMLiveClient: GMClientProtocol {
    private let client: GMClient
    private var googlePairingSession: PairingSession?

    init(client: GMClient) {
        self.client = client
    }

    var isConnected: Bool {
        get async { await client.isConnected }
    }

    var isLoggedIn: Bool {
        get async { await client.isLoggedIn }
    }

    func connect() async throws { try await client.connect() }
    func disconnect() async { await client.disconnect() }
    func reconnect() async throws { try await client.reconnect() }
    func connectBackground(whileConnected: @escaping @concurrent @Sendable () async -> Void) async throws {
        try await client.connectBackground(whileConnected: whileConnected)
    }
    func retryConnectionNow() async { await client.retryConnectionNow() }

    func startLogin() async throws -> String {
        try await client.startLogin()
    }

    func startGooglePairing(
        cookies: [String: String],
        botGuard: GMBotGuardToken?,
        choosePhone: @escaping @MainActor @Sendable ([GMPairablePhone]) async throws -> String
    ) async throws -> String {
        await client.authData.setCookies(cookies)
        _ = try await GMPairingStepError.run(.config) { try await client.fetchConfig() }
        let (emoji, session) = try await GMPairingStepError.run(.start) {
            try await client.startGaiaPairing(botGuard: botGuard) { try await choosePhone($0) }
        }
        googlePairingSession = session
        return emoji
    }

    func finishGooglePairing() async throws {
        guard let session = googlePairingSession else { throw PairingError.missingInitPayload }
        _ = try await GMPairingStepError.run(.confirm) {
            try await client.finishGaiaPairing(session: session)
        }
        googlePairingSession = nil
    }

    func cancelGooglePairing() async {
        guard let session = googlePairingSession else { return }
        googlePairingSession = nil
        try? await client.cancelGaiaPairing(session: session)
    }

    func saveAuthData(to store: AuthDataStore) async throws {
        try await client.saveAuthData(to: store)
    }

    func unpair() async throws {
        try await client.unpair()
    }

    func listConversationsPage(
        count: Int,
        folder: Client_ListConversationsRequest.Folder,
        cursor: Client_Cursor?
    ) async throws -> Client_ListConversationsResponse {
        try await client.listConversationsPage(count: count, folder: folder, cursor: cursor)
    }

    func listContacts() async throws -> [Conversations_Contact] {
        try await client.listContacts()
    }

    func listTopContacts() async throws -> [Conversations_Contact] {
        try await client.listTopContacts()
    }

    func fetchMessages(
        conversationID: String,
        count: Int,
        cursor: Client_Cursor?
    ) async throws -> (messages: [Conversations_Message], cursor: Client_Cursor?) {
        try await client.fetchMessages(conversationID: conversationID, count: count, cursor: cursor)
    }

    func sendMessage(_ request: Client_SendMessageRequest) async throws -> Client_SendMessageResponse {
        try await client.sendMessage(request)
    }

    func uploadMedia(data: Data, fileName: String, mimeType: String) async throws -> Conversations_MediaContent {
        try await client.uploadMedia(data: data, fileName: fileName, mimeType: mimeType)
    }

    func downloadMedia(mediaID: String, decryptionKey: Data) async throws -> Data {
        try await client.downloadMedia(mediaID: mediaID, decryptionKey: decryptionKey)
    }

    func deleteMessage(messageID: String) async throws -> Bool {
        try await client.deleteMessage(messageID: messageID)
    }

    func sendReaction(
        messageID: String,
        emoji: String,
        action: Client_SendReactionRequest.Action,
        simPayload: Settings_SIMPayload?
    ) async throws -> Bool {
        try await client.sendReaction(messageID: messageID, emoji: emoji, action: action, simPayload: simPayload)
    }

    func updateConversationStatus(
        conversationID: String,
        status: Conversations_ConversationStatus
    ) async throws -> Bool {
        try await client.updateConversationStatus(conversationID: conversationID, status: status)
    }

    func getConversation(id conversationID: String) async throws -> Conversations_Conversation {
        try await client.getConversation(id: conversationID)
    }

    func getOrCreateConversation(
        numbers: [String],
        rcsGroupName: String?,
        createRCSGroup: Bool
    ) async throws -> Client_GetOrCreateConversationResponse {
        try await client.getOrCreateConversation(
            numbers: numbers,
            rcsGroupName: rcsGroupName,
            createRCSGroup: createRCSGroup
        )
    }

    func markRead(conversationID: String, messageID: String) async throws {
        try await client.markRead(conversationID: conversationID, messageID: messageID)
    }

    func setTyping(conversationID: String, isTyping: Bool, simPayload: Settings_SIMPayload?) async throws {
        try await client.setTyping(conversationID: conversationID, isTyping: isTyping, simPayload: simPayload)
    }

    func registerPush(keys: PushKeys) async throws {
        try await client.registerPush(keys: keys)
    }
}

protocol GMClientFactoryProtocol {
    func loadFromStore(
        _ store: AuthDataStore,
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async throws -> (any GMClientProtocol)?

    func makeClient(
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async -> any GMClientProtocol
}

struct GMLiveClientFactory: GMClientFactoryProtocol {
    func loadFromStore(
        _ store: AuthDataStore,
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async throws -> (any GMClientProtocol)? {
        guard let loaded = try await GMClient.loadFromStore(
            store,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing
        ) else {
            return nil
        }
        return GMLiveClient(client: loaded)
    }

    func makeClient(
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async -> any GMClientProtocol {
        let client = await GMClient(
            eventHandler: eventHandler,
            autoReconnectAfterPairing: autoReconnectAfterPairing
        )
        return GMLiveClient(client: client)
    }
}
