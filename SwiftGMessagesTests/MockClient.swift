import Foundation
import GMProto
import LibGM
@testable import SwiftGMessages

@MainActor
final class MockClientFactory: GMClientFactoryProtocol {
    let loadedClient: (any GMClientProtocol)?
    var loadError: Error?

    init(loadedClient: (any GMClientProtocol)?) {
        self.loadedClient = loadedClient
    }

    func loadFromStore(
        _ store: AuthDataStore,
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async throws -> (any GMClientProtocol)? {
        if let loadError { throw loadError }
        return loadedClient
    }

    func makeClient(
        eventHandler: any GMEventHandler,
        autoReconnectAfterPairing: Bool
    ) async -> any GMClientProtocol {
        loadedClient ?? MockClient(isLoggedIn: false)
    }
}

/// Stands in for the phone and Google. Set the closures to answer, delay or fail requests.
///
/// Each method says `@MainActor` because the protocol would otherwise make it nonisolated.
@MainActor
final class MockClient: GMClientProtocol {
    private let loggedIn: Bool
    private var connected = false

    var contacts: [Conversations_Contact] = []
    var topContacts: [Conversations_Contact] = []

    var onConnect: () async throws -> Void = {}
    var onConnectBackground: () async throws -> Void = {}
    var onList: (Client_ListConversationsRequest.Folder, Client_Cursor?) async throws -> Client_ListConversationsResponse
        = { _, _ in Client_ListConversationsResponse() }
    var onFetch: (String, Client_Cursor?) async throws -> (messages: [Conversations_Message], cursor: Client_Cursor?)
        = { _, _ in ([], nil) }
    var onSend: (Client_SendMessageRequest) async throws -> Client_SendMessageResponse.Status = { _ in .success }
    var onUnpair: () async throws -> Void = {}
    var acceptsDeletes = true

    private(set) var connectCalls = 0
    private(set) var reconnectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var registerPushCalls = 0
    private(set) var connectBackgroundCalls = 0
    private(set) var sentRequests: [Client_SendMessageRequest] = []
    private(set) var readMessageIDs: [String] = []
    private(set) var deletedMessageIDs: [String] = []
    private(set) var createdNumbers: [[String]] = []

    init(isLoggedIn: Bool) {
        self.loggedIn = isLoggedIn
    }

    @MainActor var isConnected: Bool { get async { connected } }
    @MainActor var isLoggedIn: Bool { get async { loggedIn } }

    @MainActor func connect() async throws {
        connectCalls += 1
        try await onConnect()
        connected = true
    }

    @MainActor func disconnect() async {
        disconnectCalls += 1
        connected = false
    }

    @MainActor func reconnect() async throws {
        reconnectCalls += 1
        try await onConnect()
        connected = true
    }

    @MainActor func connectBackground(whileConnected: @escaping @concurrent @Sendable () async -> Void) async throws {
        connectBackgroundCalls += 1
        try await onConnectBackground()
        await whileConnected()
    }

    @MainActor func retryConnectionNow() async {}

    @MainActor func startLogin() async throws -> String { "mock-qr" }

    private(set) var googlePairingCookies: [String: String]?
    private(set) var googlePairingBotGuard: GMBotGuardToken?
    private(set) var googlePairingCancelled = false
    var googlePairingError: Error?

    /// The phones on the Google account. The model is only asked if there's more than one.
    var googlePairingPhones: [GMPairablePhone] = []
    private(set) var googlePairingChosenPhoneID: String?

    @MainActor func startGooglePairing(
        cookies: [String: String],
        botGuard: GMBotGuardToken?,
        choosePhone: @escaping @MainActor @Sendable ([GMPairablePhone]) async throws -> String
    ) async throws -> String {
        googlePairingCookies = cookies
        googlePairingBotGuard = botGuard
        if googlePairingPhones.count > 1 {
            googlePairingChosenPhoneID = try await choosePhone(googlePairingPhones)
        }
        return "🦊"
    }

    @MainActor func finishGooglePairing() async throws {
        if let googlePairingError { throw googlePairingError }
        try await Task.sleep(nanoseconds: 5_000_000_000)
    }

    @MainActor func cancelGooglePairing() async { googlePairingCancelled = true }

    @MainActor func saveAuthData(to store: AuthDataStore) async throws {}
    @MainActor func unpair() async throws { try await onUnpair() }

    @MainActor func listConversationsPage(
        count: Int,
        folder: Client_ListConversationsRequest.Folder,
        cursor: Client_Cursor?
    ) async throws -> Client_ListConversationsResponse {
        try await onList(folder, cursor)
    }

    @MainActor func listContacts() async throws -> [Conversations_Contact] { contacts }
    @MainActor func listTopContacts() async throws -> [Conversations_Contact] { topContacts }

    @MainActor func fetchMessages(
        conversationID: String,
        count: Int,
        cursor: Client_Cursor?
    ) async throws -> (messages: [Conversations_Message], cursor: Client_Cursor?) {
        try await onFetch(conversationID, cursor)
    }

    @MainActor func sendMessage(_ request: Client_SendMessageRequest) async throws -> Client_SendMessageResponse {
        sentRequests.append(request)
        var response = Client_SendMessageResponse()
        response.status = try await onSend(request)
        return response
    }

    @MainActor func uploadMedia(data: Data, fileName: String, mimeType: String) async throws -> Conversations_MediaContent {
        var media = Conversations_MediaContent()
        media.mediaID = "uploaded"
        media.mediaName = fileName
        return media
    }

    @MainActor func downloadMedia(mediaID: String, decryptionKey: Data) async throws -> Data { Data() }

    @MainActor func deleteMessage(messageID: String) async throws -> Bool {
        deletedMessageIDs.append(messageID)
        return acceptsDeletes
    }

    @MainActor func sendReaction(
        messageID: String,
        emoji: String,
        action: Client_SendReactionRequest.Action,
        simPayload: Settings_SIMPayload?
    ) async throws -> Bool { true }

    @MainActor func updateConversationStatus(
        conversationID: String,
        status: Conversations_ConversationStatus
    ) async throws -> Bool { true }

    @MainActor func getConversation(id conversationID: String) async throws -> Conversations_Conversation {
        makeConversation(conversationID, at: 1)
    }

    @MainActor func getOrCreateConversation(
        numbers: [String],
        rcsGroupName: String?,
        createRCSGroup: Bool
    ) async throws -> Client_GetOrCreateConversationResponse {
        createdNumbers.append(numbers)
        var response = Client_GetOrCreateConversationResponse()
        response.conversation = makeConversation("new", at: 1)
        return response
    }

    @MainActor func markRead(conversationID: String, messageID: String) async throws {
        readMessageIDs.append(messageID)
    }

    @MainActor func setTyping(conversationID: String, isTyping: Bool, simPayload: Settings_SIMPayload?) async throws {}

    @MainActor func registerPush(keys: PushKeys) async throws {
        registerPushCalls += 1
    }
}

/// Holds up whoever waits until it's opened.
@MainActor
final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var hasWaiters: Bool { !waiting.isEmpty }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

func makeTempStore() throws -> AuthDataStore {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SwiftGMessagesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return AuthDataStore(directoryURL: dir)
}

/// Waits for something to happen, for up to 5 seconds.
@MainActor
func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Times are in seconds.
func makeConversation(
    _ id: String,
    at time: Int64,
    unread: Bool = false,
    status: Conversations_ConversationStatus = .active
) -> Conversations_Conversation {
    var conversation = Conversations_Conversation()
    conversation.conversationID = id
    conversation.name = "Name \(id)"
    conversation.lastMessageTimestamp = time * 1_000_000
    conversation.latestMessageID = "\(id)-last"
    conversation.latestMessage.displayContent = "Last in \(id)"
    conversation.defaultOutgoingID = "me"
    conversation.unread = unread
    conversation.status = status
    return conversation
}

func makeMessage(
    _ id: String,
    in conversationID: String,
    at time: Int64,
    text: String = "hi",
    status: Conversations_MessageStatusType = .incomingComplete,
    tmpID: String = ""
) -> Conversations_Message {
    var message = Conversations_Message()
    message.messageID = id
    message.conversationID = conversationID
    message.timestamp = time * 1_000_000
    message.messageStatus.status = status
    message.tmpID = tmpID
    var info = Conversations_MessageInfo()
    info.messageContent.content = text
    message.messageInfo = [info]
    return message
}

func makePage(
    _ conversations: [Conversations_Conversation],
    cursor: String? = nil
) -> Client_ListConversationsResponse {
    var page = Client_ListConversationsResponse()
    page.conversations = conversations
    if let cursor { page.cursor = makeCursor(cursor) }
    return page
}

func makeCursor(_ id: String) -> Client_Cursor {
    var cursor = Client_Cursor()
    cursor.lastItemID = id
    return cursor
}
