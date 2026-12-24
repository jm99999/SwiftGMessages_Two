import Combine
import Foundation
import GMProto
import LibGM
import LinkPresentation
import SwiftUI

/// The app's state, and everything that changes it.
///
/// This file has the session: starting, pairing, connecting, and moving between foreground and
/// background. Conversations, messages, sending, background sync and media are in extensions.
@MainActor
final class GMAppModel: ObservableObject {
    enum Screen: Equatable {
        case loading
        case needsPairing
        case pairing
        case ready
    }

    enum ConversationFolder: String, CaseIterable, Identifiable, Sendable {
        case inbox
        case archive
        case spam

        var id: Self { self }

        var title: String {
            switch self {
            case .inbox: "Inbox"
            case .archive: "Archive"
            case .spam: "Spam"
            }
        }

        var requestFolder: Client_ListConversationsRequest.Folder {
            switch self {
            case .inbox: .inbox
            case .archive: .archive
            case .spam: .spamBlocked
            }
        }

        /// The folder a conversation belongs in, or nil once it has been deleted.
        init?(_ status: Conversations_ConversationStatus) {
            switch status {
            case .archived, .keepArchived: self = .archive
            case .spamFolder, .blockedFolder: self = .spam
            case .deleted: return nil
            default: self = .inbox
            }
        }
    }

    static let connectedText = "Connected"

    @Published var screen: Screen = .loading

    @Published var connectionStatusText: String = ""
    @Published var errorMessage: String?

    // MARK: Pairing

    @Published var pairingQRCodeURL: String?
    @Published private(set) var pairingEmoji: String?
    /// The phones to choose from while pairing, if the Google account has more than one.
    @Published private(set) var pairingPhones: [GMPairablePhone] = []
    private var pairingPhoneChoice: CheckedContinuation<String, any Error>?
    /// Details of the last failed Google pairing attempt, safe to share.
    @Published private(set) var pairingReport: String?
    @Published var pairingStatusText: String = ""
    private var googlePairingTask: Task<Void, Never>?

    // MARK: Conversations

    @Published var conversationFolder: ConversationFolder = .inbox
    @Published var conversations: [Conversations_Conversation] = []
    @Published var isLoadingConversations = false
    @Published var selectedConversationID: String?
    @Published var contacts: [Conversations_Contact] = []
    @Published var topContacts: [Conversations_Contact] = []
    @Published var contactsStatusText: String = ""
    var contactsRefreshedAt: Date?

    var conversationsRefresh: (id: Int, task: Task<Void, Never>)?
    var conversationsRefreshCount = 0
    var needsAnotherConversationsRefresh = false
    var delayedConversationsRefreshTask: Task<Void, Never>?
    var loadMoreConversationsTask: Task<Void, Never>?
    /// When all conversations in a folder were last fetched. A folder isn't in here if some of its
    /// conversations may be missing.
    var folderCompletedAt: [ConversationFolder: Date] = [:]
    /// Folders that have been fetched in part.
    var folderScans: [ConversationFolder: GMFolderScan] = [:]

    // MARK: Messages

    /// The messages of the selected conversation.
    @Published var messages: [Conversations_Message] = []
    /// Where the messages before the ones in `messages` start, or nil if there are none.
    @Published var messagesCursor: Client_Cursor?
    @Published var isLoadingMessages = false
    @Published var messagesLoadFailed = false
    @Published var isSyncingAllMessages: Bool = false
    @Published var syncProgressText: String = ""
    @Published var typingIndicatorText: String?

    /// False while the selected conversation's cached messages are still being read, when `messages`
    /// can only hold ones that have just arrived.
    var hasReadMessagesCache = true
    var messagesLoad: (conversationID: String, task: Task<Void, Never>)?
    var isLoadingOlderMessages = false
    var markReadTask: Task<Void, Never>?
    var lastMarkedReadByConversation: [String: String] = [:]
    var remoteTypingClearTask: Task<Void, Never>?
    var outgoingTyping: (conversationID: String, sentAt: Date)?
    var outgoingTypingStopTask: Task<Void, Never>?

    // MARK: Sending

    /// Messages being sent, or that couldn't be sent and can be tried again, by temporary ID.
    var pendingSends: [String: GMPendingSend] = [:]
    var sendQueues: [String: (tmpID: String, task: Task<Void, Never>)] = [:]
    var drafts: [String: String] = [:]
    @Published var phoneSettings: Settings_Settings?
    /// SIMs picked on this device, by conversation. See `GMSIMChoice`.
    @Published var simChoices: [String: GMSIMChoice] = [:]

    // MARK: Background sync and notifications

    @Published private(set) var pushConfiguration: GMPushConfiguration = .default
    @Published private(set) var pushRegistrationStatusText: String = ""
    private var pushRegistrationTask: Task<Void, Never>?

    /// The most recent background syncs, newest first.
    @Published var backgroundSyncHistory: [GMBackgroundSyncRecord] = GMBackgroundSyncRecord.loadHistory()
    @Published var isBackgroundSyncRunning: Bool = false
    var backgroundSync: Task<Bool, Never>?
    /// Messages that arrived during the background sync that is running now.
    var backgroundSyncMessages: [Conversations_Message]?
    /// IDs of messages that have been notified about or deliberately not, oldest first.
    var handledNotificationIDs: [String] = []
    /// A conversation to open once the app has loaded, from a tapped notification.
    var conversationToOpen: String?

    // MARK: Links and debugging

    var linkMetadataMemory: [String: LPLinkMetadata] = [:]
    var linkMetadataTasks: [String: Task<LPLinkMetadata?, Never>] = [:]
    var linkPrefetchTask: Task<Void, Never>?

    @Published private(set) var debugServerURL: String?
    private var debugLogServer: GMDebugLogServer?
    private static let debugServerPort: UInt16 = 8699

    // MARK: Session

    let store: AuthDataStore
    let cache: GMCacheStore
    let eventHandler = GMEventStreamHandler()
    let postNotification: (GMMessageNotification) async -> Void
    private let clientFactory: any GMClientFactoryProtocol

    var client: (any GMClientProtocol)?
    private var eventTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var hasLoadedCache = false
    private var reconnectTask: Task<Void, Never>?
    /// Changes whenever the connection is replaced or closed, so attempts already under way know
    /// that they no longer count.
    private var connectionGeneration = 0

    /// Whether the app is in front of the user.
    private(set) var isAppActive = false
    /// Whether the live connection is being kept open just after leaving the app.
    var isConnectedInBackground: Bool { isInBackground && startTask != nil && !hasClosedConnection && screen == .ready }
    /// Whether the app is off screen and iOS may suspend it.
    var isInBackground = false
    private var hasClosedConnection = false
    private var backgroundHold: GMBackgroundTime?
    /// Why the login stopped working, if that was noticed in the background.
    private var pendingInvalidationReason: String?

    static let lastSelectedConversationKey = "gm_last_selected_conversation_id"

    init(
        store: AuthDataStore? = nil,
        clientFactory: (any GMClientFactoryProtocol)? = nil,
        postNotification: @escaping (GMMessageNotification) async -> Void = { await GMNotifications.post($0) }
    ) {
        GMPreferences.registerDefaults()
        self.store = store ?? Self.makeDefaultStore()
        self.cache = GMCacheStore(rootURL: self.store.directory.appendingPathComponent("Cache", isDirectory: true))
        self.clientFactory = clientFactory ?? GMLiveClientFactory()
        self.postNotification = postNotification
        self.pushConfiguration = GMPushConfiguration.loadFromDefaults()
        self.pushRegistrationStatusText = UserDefaults.standard.string(forKey: GMPreferences.pushRegistrationStatus) ?? ""
        GMLog.info(.app, "Init storeDir=\(self.store.directory.lastPathComponent)")
    }

    nonisolated static func makeDefaultStore() -> AuthDataStore {
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let appSupport = urls.first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = appSupport.appendingPathComponent("SwiftGMessages", isDirectory: true)
        return AuthDataStore(directoryURL: dir)
    }

    // MARK: - Starting

    /// Loads the saved session and connects. Returns after the first connection attempt.
    func start() async {
        if let startTask { return await startTask.value }
        let task = Task { await self.load() }
        startTask = task
        await task.value
    }

    private func load() async {
        connectionStatusText = "Starting..."
        updateDebugServer()
        readEvents()
        GMLog.info(.app, "Start (store.exists=\(store.exists))")

        if store.exists { await loadCache() }
        do {
            guard let client = try await loadClient() else {
                screen = .needsPairing
                connectionStatusText = ""
                GMLog.info(.app, "No auth in store; needs pairing")
                return
            }
            guard await client.isLoggedIn else {
                await invalidateSession(reason: "Stored session is no longer valid. Pair again.")
                return
            }
        } catch {
            screen = .needsPairing
            connectionStatusText = ""
            errorMessage = "Failed to load the saved session: \(error.localizedDescription)"
            GMLog.error(.app, "Failed to load auth: \(error.localizedDescription)")
            return
        }

        // Pairing may have been started while the session was loading.
        guard screen == .loading else { return }
        screen = .ready
        if let conversationID = conversationToOpen
            ?? selectedConversationID
            ?? UserDefaults.standard.string(forKey: Self.lastSelectedConversationKey)
        {
            conversationToOpen = nil
            // Shows the cached messages. Newer ones are fetched once connected.
            await showConversation(conversationID)
        }
        await connect(fresh: true)
    }

    private func readEvents() {
        guard eventTask == nil else { return }
        let items = eventHandler.items
        eventTask = Task { [weak self] in
            for await item in items {
                switch item {
                case .event(let event): await self?.handle(event)
                case .marker(let marker): marker.resume()
                }
            }
        }
    }

    /// Shows what was saved last time, so there's something to read while connecting.
    private func loadCache() async {
        guard !hasLoadedCache else { return }
        hasLoadedCache = true
        if let saved = await cache.loadContacts() {
            contacts = saved.contacts
            topContacts = saved.top
            if !contacts.isEmpty { contactsStatusText = "\(contacts.count) contacts" }
        }
        if phoneSettings == nil { phoneSettings = await cache.loadPhoneSettings() }
        drafts = await cache.loadDrafts().merging(drafts) { _, new in new }
        if let saved = await cache.loadConversations() {
            conversations = Self.mergeConversations(existing: saved, incoming: conversations)
            if let date = UserDefaults.standard.object(forKey: GMPreferences.inboxCompletedAt) as? Date {
                folderCompletedAt[.inbox] = date
            }
            folderScans[.inbox] = GMFolderScan.load()
        }
        if !contacts.isEmpty {
            contactsRefreshedAt = UserDefaults.standard.object(forKey: GMPreferences.contactsRefreshedAt) as? Date
        }
        GMLog.info(.cache, "Loaded cache conversations=\(conversations.count) contacts=\(contacts.count) sims=\(sims.count)")
    }

    private func loadClient() async throws -> (any GMClientProtocol)? {
        if let client { return client }
        let loaded = try await clientFactory.loadFromStore(
            store,
            eventHandler: eventHandler,
            autoReconnectAfterPairing: false
        )
        // Someone else may have loaded it, or started pairing, in the meantime.
        if client == nil { client = loaded }
        return client
    }

    /// Gets the saved session ready for a background sync, without showing or connecting anything.
    func loadSessionInBackground() async -> (any GMClientProtocol)? {
        guard screen != .pairing else { return nil }
        readEvents()
        // A failure isn't recorded: iOS can start the app before the first unlock after a restart,
        // when saved files can't be read yet.
        do {
            guard let client = try await loadClient(), await client.isLoggedIn else { return nil }
            await loadCache()
            return client
        } catch {
            GMLog.warn(.app, "Couldn't load the session in the background: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Connecting

    /// Opens the live connection in place of any other, then fetches what's new. If that fails, keeps
    /// trying in the background.
    func connect(fresh: Bool = false) async {
        stopConnecting()
        let generation = connectionGeneration
        connectionStatusText = "Connecting..."
        if await !tryToConnect(fresh: fresh, generation: generation), generation == connectionGeneration {
            scheduleReconnect()
        }
    }

    private func stopConnecting() {
        connectionGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func scheduleReconnect() {
        stopConnecting()
        let generation = connectionGeneration
        connectionStatusText = "Reconnecting..."
        reconnectTask = Task { [weak self] in
            var attempt = 1
            while true {
                let delay = Self.reconnectDelaySeconds(attempt: attempt, baseDelaySeconds: 1)
                GMLog.info(.app, "Reconnect attempt=\(attempt) in \(String(format: "%.1f", delay))s")
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, generation == self.connectionGeneration else { return }
                if await self.tryToConnect(fresh: false, generation: generation) { return }
                attempt += 1
            }
        }
    }

    /// Returns false if it's worth trying again.
    private func tryToConnect(fresh: Bool, generation: Int) async -> Bool {
        guard let client else { return true }
        hasClosedConnection = false
        do {
            if fresh {
                try await client.connect()
            } else {
                try await client.reconnect()
            }
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled else { return true }
            // The client reconnected by itself in the meantime.
            let replaced = error is CancellationError
            let isConnected = replaced ? await client.isConnected : false
            guard generation == connectionGeneration else { return true }
            if !isConnected {
                GMLog.warn(.app, "Connecting failed: \(error.localizedDescription)")
                return await handleSessionError(error)
            }
        }
        guard generation == connectionGeneration else { return true }
        connectionStatusText = Self.connectedText
        GMLog.info(.app, "Connected")
        await refreshAfterConnecting()
        return true
    }

    private func refreshAfterConnecting() async {
        schedulePushRegistration(reason: "connected", force: false, debounceSeconds: 0.2)
        async let list: Void = refreshConversations()
        async let thread: Void = refreshOpenConversation()
        _ = await (list, thread)
        if contactsRefreshedAt.map({ abs($0.timeIntervalSinceNow) > 6 * 3600 }) ?? true {
            // Nobody is waiting for these.
            Task { await self.refreshContacts() }
        }
    }

    /// Closes the connection because the app is about to be suspended.
    private func closeConnection() async {
        stopConnecting()
        hasClosedConnection = true
        connectionStatusText = ""
        await client?.disconnect()
    }

    /// Deals with an error that means the session itself has stopped working. Returns false for any
    /// other error.
    func handleSessionError(_ error: Error) async -> Bool {
        if Self.shouldInvalidateSession(for: error) {
            await invalidateSession(reason: "Google ended this session. Pair your phone again.")
            return true
        }
        if (error as? GMClientError) == .pairingRejected {
            stopConnecting()
            connectionStatusText = "Pairing no longer works"
            errorMessage = "Your phone no longer accepts this pairing. Log out in Settings, then pair again."
            return true
        }
        return false
    }

    /// Only for a login that Google has definitely refused. Anything else may work again later.
    nonisolated static func shouldInvalidateSession(for error: Error) -> Bool {
        (error as? GMClientError) == .loginRejected
    }

    nonisolated static func reconnectDelaySeconds(
        attempt: Int,
        baseDelaySeconds: TimeInterval
    ) -> TimeInterval {
        let safeAttempt = max(1, attempt)
        let exp = min(pow(2.0, Double(safeAttempt - 1)), 64.0)
        let raw = baseDelaySeconds * exp
        let capped = min(90.0, max(baseDelaySeconds, raw))
        let jitter = Double.random(in: 0...(min(1.2, capped * 0.25)))
        return capped + jitter
    }

    // MARK: - Foreground and background

    func handleScenePhaseChange(_ phase: ScenePhase) async {
        switch phase {
        case .active:
            await enterForeground()
        case .inactive:
            // Also happens for Control Center, an alert or the app switcher, so nothing stops yet.
            isAppActive = false
        case .background:
            await enterBackground()
        @unknown default:
            break
        }
    }

    private func enterForeground() async {
        let isReturning = isInBackground && startTask != nil
        isAppActive = true
        isInBackground = false
        backgroundHold?.end()
        backgroundHold = nil
        GMLog.debug(.app, "Scene phase active returning=\(isReturning)")

        // A background sync uses the connection for itself.
        if let backgroundSync {
            backgroundSync.cancel()
            _ = await backgroundSync.value
        }
        if let reason = pendingInvalidationReason {
            pendingInvalidationReason = nil
            await invalidateSession(reason: reason)
            return
        }
        await start()
        guard isAppActive, screen == .ready, let client else { return }

        if isReturning {
            debugLogServer?.restart()
            updateDebugServer()
            if hasClosedConnection {
                await connect()
            } else {
                // Skip any pause before the next attempt; the network may be back.
                await client.retryConnectionNow()
                async let list: Void = refreshConversations()
                async let thread: Void = refreshOpenConversation()
                _ = await (list, thread)
            }
        }
        scheduleMarkRead()
        askToNotifyIfNeeded()
    }

    /// Doesn't wait, because the user may leave the system's question open for as long as they like.
    private func askToNotifyIfNeeded() {
        guard isAppActive, UserDefaults.standard.bool(forKey: GMPreferences.notificationsEnabled) else { return }
        Task { await GMNotifications.requestAuthorizationIfNeeded() }
    }

    private func enterBackground() async {
        isAppActive = false
        isInBackground = true
        guard startTask != nil else { return }
        GMLog.debug(.app, "Scene phase background")
        stopOutgoingTyping()
        // Ask for the time first: everything below happens while iOS could already suspend the app.
        let hold = GMBackgroundTime()
        backgroundHold?.end()
        backgroundHold = hold
        hold.begin(name: "Stay connected") { [weak self] in
            // iOS wants the time back now, which leaves no time to disconnect.
            guard let self, self.isInBackground else { return }
            self.stopConnecting()
            self.hasClosedConnection = true
            self.debugLogServer?.stop()
            self.debugLogServer = nil
            GMLog.saveNow()
        }
        await saveState()

        // Stay connected for as long as iOS allows, so a reply that comes right after switching apps
        // still arrives and notifies.
        var seconds = 0
        while isInBackground, backgroundHold === hold, hold.isActive, hold.secondsRemaining > 6,
              seconds < 25 || !sendQueues.isEmpty
        {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            seconds += 1
        }
        guard isInBackground, backgroundHold === hold else { return }
        debugLogServer?.stop()
        debugLogServer = nil
        if backgroundSync == nil, !hasClosedConnection { await closeConnection() }
        if isInBackground { await saveState() }
        hold.end()
    }

    /// Google replaces session cookies over time, so save the current ones before the app can be
    /// suspended. Otherwise the next launch would use stale cookies.
    func saveState() async {
        defer { GMLog.saveNow() }
        await cache.flushAll()
        await cache.saveDrafts(drafts)
        guard screen != .pairing, screen != .needsPairing, let client else { return }
        do {
            try await client.saveAuthData(to: store)
        } catch {
            GMLog.warn(.app, "Failed to save session: \(error.localizedDescription)")
        }
    }

    // MARK: - Pairing

    func startPairing() async {
        errorMessage = nil
        await stopPairingAttempt()
        pairingStatusText = "Requesting QR code..."
        connectionStatusText = ""
        screen = .pairing
        GMLog.info(.app, "Start pairing")

        let newClient = await clientFactory.makeClient(
            eventHandler: eventHandler,
            autoReconnectAfterPairing: false
        )
        client = newClient

        do {
            let qr = try await newClient.startLogin()
            guard client === newClient, screen == .pairing else { return }
            pairingQRCodeURL = qr
            pairingStatusText = "Waiting for phone to pair..."
            GMLog.info(.app, "Pairing QR received urlLen=\(qr.count)")
        } catch {
            guard client === newClient else { return }
            screen = .needsPairing
            pairingStatusText = ""
            errorMessage = "Pairing failed: \(error.localizedDescription)"
            GMLog.error(.app, "Pairing failed: \(error.localizedDescription)")
        }
    }

    /// Pairs using cookies from a signed-in Google account, then waits for the phone's emoji prompt.
    func startGooglePairing(credentials: GooglePairingCredentials) {
        googlePairingTask?.cancel()
        googlePairingTask = Task { [weak self] in
            await self?.runGooglePairing(
                cookies: credentials.cookies,
                botGuard: credentials.botGuard,
                attestationNote: credentials.attestationNote
            )
        }
    }

    func cancelPairing() async {
        googlePairingTask?.cancel()
        googlePairingTask = nil
        await stopPairingAttempt()
        try? store.delete()
        pairingStatusText = ""
        screen = .needsPairing
        GMLog.info(.app, "Pairing cancelled")
    }

    private func runGooglePairing(
        cookies: [String: String],
        botGuard: GMBotGuardToken?,
        attestationNote: String? = nil
    ) async {
        errorMessage = nil
        pairingReport = nil
        await stopPairingAttempt()
        guard !Task.isCancelled else { return }

        connectionStatusText = ""
        pairingStatusText = "Contacting your phone..."
        screen = .pairing
        GMLog.info(.app, "Start Google account pairing")

        let newClient = await clientFactory.makeClient(
            eventHandler: eventHandler,
            autoReconnectAfterPairing: false
        )
        client = newClient

        do {
            let emoji = try await newClient.startGooglePairing(cookies: cookies, botGuard: botGuard) { [weak self] phones in
                guard let self else { throw CancellationError() }
                return try await self.askForPairingPhone(phones)
            }
            guard !Task.isCancelled else {
                await newClient.cancelGooglePairing()
                await newClient.disconnect()
                return
            }
            pairingEmoji = emoji
            pairingStatusText = "Waiting for you to tap the emoji..."

            // The pairSuccessful event saves the session and moves to the ready screen.
            try await newClient.finishGooglePairing()
            pairingEmoji = nil
        } catch {
            await newClient.cancelGooglePairing()
            await newClient.disconnect()
            // A cancelled attempt has already been cleaned up by whoever cancelled it.
            guard !Task.isCancelled else { return }
            client = nil
            pairingEmoji = nil
            pairingStatusText = ""
            screen = .needsPairing
            pairingReport = GMPairingReport.make(
                for: error, cookies: cookies, hadBotGuard: botGuard != nil, attestationNote: attestationNote
            )
            errorMessage = Self.googlePairingErrorMessage(for: error)
            GMLog.error(.app, "Google account pairing failed: \(error.localizedDescription)")
        }
    }

    private func askForPairingPhone(_ phones: [GMPairablePhone]) async throws -> String {
        try Task.checkCancellation()
        GMLog.info(.app, "Choosing between \(phones.count) phones")
        defer { pairingPhones = [] }
        pairingPhones = phones
        pairingStatusText = ""
        let chosenID = try await withCheckedThrowingContinuation { pairingPhoneChoice = $0 }
        pairingStatusText = "Contacting your phone..."
        return chosenID
    }

    func choosePairingPhone(_ id: String) {
        pairingPhoneChoice?.resume(returning: id)
        pairingPhoneChoice = nil
    }

    private func stopPairingAttempt() async {
        pairingPhoneChoice?.resume(throwing: CancellationError())
        pairingPhoneChoice = nil
        stopConnecting()
        readEvents()
        pairingQRCodeURL = nil
        pairingEmoji = nil
        if let previous = client {
            client = nil
            await previous.cancelGooglePairing()
            await previous.disconnect()
        }
    }

    private func finishPairing() async {
        guard let pairedClient = client else { return }
        pairingStatusText = "Paired. Saving..."
        // The phone may not be the one that was paired before.
        await cache.clearAll()
        folderCompletedAt = [:]
        folderScans = [:]
        contactsRefreshedAt = nil
        UserDefaults.standard.removeObject(forKey: GMPreferences.inboxCompletedAt)
        UserDefaults.standard.removeObject(forKey: GMPreferences.inboxScan)
        UserDefaults.standard.removeObject(forKey: GMPreferences.contactsRefreshedAt)
        do {
            try await pairedClient.saveAuthData(to: store)
        } catch {
            errorMessage = "Paired, but failed to save the session: \(error.localizedDescription)"
            GMLog.error(.events, "Failed to save auth: \(error.localizedDescription)")
            return
        }

        pairingStatusText = "Finalizing pairing..."
        // Give the phone time to persist the pair data, then reconnect as a normal session.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        // Pairing may have been cancelled in the meantime.
        guard client === pairedClient, screen == .pairing || screen == .needsPairing else { return }
        pairingStatusText = ""
        pairingQRCodeURL = nil
        pairingEmoji = nil
        screen = .ready
        await connect()
        askToNotifyIfNeeded()
    }

    nonisolated static func googlePairingErrorMessage(for error: Error) -> String {
        let error = (error as? GMPairingStepError)?.underlying ?? error
        switch error {
        case PairingError.noDevicesFound:
            return "No phone found on this Google account. On your phone, open Google Messages, tap your profile picture, choose Device pairing and sign in with the same account."
        case PairingError.pairingInitTimeout:
            return "Your phone didn't respond. Make sure it's online, open Google Messages on it, and try again."
        case PairingError.incorrectEmoji:
            return "A different emoji was tapped on the phone. Try again."
        case PairingError.pairingCancelled:
            return "Pairing was cancelled on the phone."
        case PairingError.pairingTimeout:
            return "Pairing timed out. Try again and tap the emoji on your phone."
        case let httpError as GMHTTPError where httpError.googleErrorCode == 49:
            return "Google asked for a security check that this app can't complete. Opening Google Messages on your phone and trying again later sometimes works. (Google code 49)"
        case let httpError as GMHTTPError where httpError.isPermissionDenied:
            let code = httpError.googleErrorCode.map(String.init) ?? "none"
            return "Google didn't allow this account to pair. This can happen with work, school and supervised accounts, so try a personal Google account. (Google code \(code))"
        default:
            return "Pairing failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Ending the session

    func logout() async {
        GMLog.info(.app, "Logout")
        let oldClient = client
        // Remove everything here first. Telling the phone can take a while, or fail.
        await eraseSession()
        errorMessage = nil
        guard let oldClient else { return }
        do {
            try await oldClient.unpair()
            GMLog.info(.app, "Unpaired session on logout")
        } catch {
            GMLog.warn(.app, "Unpair failed during logout: \(error.localizedDescription)")
            if screen == .needsPairing {
                errorMessage = "Logged out here, but your phone couldn't be told. On your phone, open Google Messages, then Device pairing, and remove this device."
            }
        }
        await oldClient.disconnect()
    }

    /// Google or the phone has ended the session, so nothing saved from it works any more.
    func invalidateSession(reason: String) async {
        GMLog.warn(.app, "Session invalidation reason=\(reason) background=\(isInBackground)")
        if isInBackground {
            // Not while the user isn't looking: check again, and say so, when the app is opened.
            pendingInvalidationReason = reason
            stopConnecting()
            return
        }
        let oldClient = client
        await eraseSession()
        errorMessage = reason
        await oldClient?.disconnect()
    }

    private func eraseSession() async {
        stopConnecting()
        client = nil
        screen = .needsPairing
        connectionStatusText = ""
        pairingQRCodeURL = nil
        pairingEmoji = nil
        pairingStatusText = ""
        pendingInvalidationReason = nil
        hasClosedConnection = false

        conversationsRefresh?.task.cancel()
        conversationsRefresh = nil
        delayedConversationsRefreshTask?.cancel()
        loadMoreConversationsTask?.cancel()
        loadMoreConversationsTask = nil
        folderCompletedAt = [:]
        folderScans = [:]
        isLoadingConversations = false
        messagesLoad?.task.cancel()
        messagesLoad = nil
        markReadTask?.cancel()
        outgoingTypingStopTask?.cancel()
        outgoingTyping = nil
        remoteTypingClearTask?.cancel()
        pushRegistrationTask?.cancel()
        linkPrefetchTask?.cancel()
        linkMetadataTasks.values.forEach { $0.cancel() }
        linkMetadataTasks = [:]
        linkMetadataMemory = [:]
        sendQueues.values.forEach { $0.task.cancel() }
        sendQueues = [:]

        conversationFolder = .inbox
        conversations = []
        selectedConversationID = nil
        messages = []
        messagesCursor = nil
        messagesLoadFailed = false
        isLoadingMessages = false
        syncProgressText = ""
        typingIndicatorText = nil
        contacts = []
        topContacts = []
        contactsStatusText = ""
        contactsRefreshedAt = nil
        phoneSettings = nil
        simChoices = [:]
        drafts = [:]
        pendingSends = [:]
        lastMarkedReadByConversation = [:]
        handledNotificationIDs = []
        conversationToOpen = nil

        pushConfiguration.lastRegisteredFingerprint = nil
        pushConfiguration.lastRegisteredAt = nil
        pushConfiguration.saveToDefaults()
        setPushRegistrationStatus("")
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedConversationKey)
        UserDefaults.standard.removeObject(forKey: GMPreferences.notificationWatermark)
        UserDefaults.standard.removeObject(forKey: GMPreferences.inboxCompletedAt)
        UserDefaults.standard.removeObject(forKey: GMPreferences.inboxScan)
        UserDefaults.standard.removeObject(forKey: GMPreferences.contactsRefreshedAt)
        GMNotifications.removeAllDelivered()

        do {
            try store.delete()
        } catch {
            GMLog.warn(.app, "Failed to delete the saved session: \(error.localizedDescription)")
        }
        await cache.clearAll()
        GMLog.info(.cache, "Cache cleared")
    }

    // MARK: - Events

    func handle(_ event: GMEvent) async {
        switch event {
        case .qrCode(let url):
            guard screen == .pairing || screen == .needsPairing else { return }
            pairingQRCodeURL = url
            screen = .pairing
            GMLog.info(.events, "Event qrCode urlLen=\(url.count)")

        case .pairSuccessful:
            GMLog.info(.events, "Event pairSuccessful")
            // On its own, so events that arrive while connecting aren't held up.
            Task { await self.finishPairing() }

        case .gaiaPairingEmoji:
            // runGooglePairing shows the emoji it gets back from the client.
            break

        case .message(let message, let isOld):
            await handleMessage(message, isOld: isOld)

        case .conversation(let conversation):
            handleConversationUpdate(conversation)

        case .typing(let data):
            handleTypingEvent(data)

        case .listenTemporaryError(let error):
            connectionStatusText = "Reconnecting..."
            GMLog.warn(.events, "Event listenTemporaryError: \(error.localizedDescription)")

        case .listenFatalError(let error):
            GMLog.warn(.events, "Event listenFatalError: \(error.localizedDescription)")
            guard await !handleSessionError(error) else { return }
            // In the background the connection is opened again on return, or by the next sync.
            guard screen == .ready, !hasClosedConnection, backgroundSync == nil else { return }
            scheduleReconnect()

        case .listenRecovered, .phoneRespondingAgain:
            connectionStatusText = Self.connectedText
            GMLog.info(.events, "Event connection recovered")

        case .pingFailed(let error, let count):
            GMLog.warn(.events, "Event pingFailed count=\(count) err=\(error.localizedDescription)")

        case .phoneNotResponding:
            connectionStatusText = "Phone not responding"
            GMLog.warn(.events, "Event phoneNotResponding")

        case .settings(let settings):
            await handleSettings(settings)

        case .gaiaLoggedOut:
            GMLog.warn(.events, "Event gaiaLoggedOut")
            guard screen == .ready || isInBackground else { return }
            await invalidateSession(reason: "This device was unpaired. Pair your phone again.")

        case .requestError(let info):
            GMLog.warn(.events, "Event requestError action=\(info.action)")

        case .httpError(let info):
            GMLog.warn(.events, "Event httpError action=\(info.action) status=\(info.statusCode)")

        case .authTokenRefreshed:
            guard screen == .ready || isInBackground else { return }
            await saveState()

        case .noDataReceived, .userAlert, .browserActive, .accountChange:
            break
        }
    }

    // MARK: - Web push

    func updatePushConfiguration(_ mutate: (inout GMPushConfiguration) -> Void) {
        var updated = pushConfiguration
        mutate(&updated)
        updated = updated.sanitized()
        if !updated.canAttemptRegistration() {
            updated.lastRegisteredFingerprint = nil
            updated.lastRegisteredAt = nil
        }
        guard updated != pushConfiguration else { return }
        pushConfiguration = updated
        pushConfiguration.saveToDefaults()
        schedulePushRegistration(reason: "config_changed", force: false, debounceSeconds: 0.8)
    }

    func registerPushNow() async {
        await registerPushIfNeeded(force: true, reason: "manual")
    }

    private func schedulePushRegistration(reason: String, force: Bool, debounceSeconds: TimeInterval) {
        pushRegistrationTask?.cancel()
        guard pushConfiguration.enabled else { return }
        pushRegistrationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounceSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.registerPushIfNeeded(force: force, reason: reason)
        }
    }

    private func registerPushIfNeeded(force: Bool, reason: String) async {
        guard let client else {
            if force { setPushRegistrationStatus("Push registration failed: not connected.") }
            return
        }
        guard pushConfiguration.enabled else {
            if force { setPushRegistrationStatus("Push registration skipped: disabled.") }
            return
        }

        do {
            let keys = try pushConfiguration.makePushKeys()
            let fingerprint = try pushConfiguration.registrationFingerprint()
            if !force, pushConfiguration.lastRegisteredFingerprint == fingerprint {
                GMLog.debug(.network, "Skip push registration (unchanged) reason=\(reason)")
                return
            }

            GMLog.info(.network, "Registering push reason=\(reason)")
            try await client.registerPush(keys: keys)
            guard self.client === client else { return }

            let now = Date()
            pushConfiguration.lastRegisteredFingerprint = fingerprint
            pushConfiguration.lastRegisteredAt = now
            pushConfiguration.saveToDefaults()
            setPushRegistrationStatus("Push registered (\(now.formatted(date: .numeric, time: .shortened))).")
        } catch {
            setPushRegistrationStatus("Push registration failed: \(error.localizedDescription)")
            if force {
                errorMessage = "Push registration failed: \(error.localizedDescription)"
            }
            GMLog.error(.network, "Push registration failed reason=\(reason): \(error.localizedDescription)")
        }
    }

    private func setPushRegistrationStatus(_ text: String) {
        pushRegistrationStatusText = text
        UserDefaults.standard.set(text, forKey: GMPreferences.pushRegistrationStatus)
    }

    // MARK: - Debug log server

    /// Starts or stops the opt-in LAN log server from the stored preference, and refreshes its URL.
    /// The log to send to someone who is helping: what the app looks like now, then the recent lines.
    /// It has IDs, counts and timings, but no message text, names or numbers.
    func logReport(lineLimit: Int? = nil) -> String {
        let now = Date()
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var report = [
            "SwiftGMessages log",
            "Exported: \(now.formatted(.iso8601)) = [\(String(format: "%.3f", now.timeIntervalSince1970))]",
            "Version: \(version) (\(build)), system \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Connection: \(connectionStatusText)",
            "Conversations: \(conversations.count), contacts: \(contacts.count), SIMs: \(sims.count)",
            "Background checks: \(backgroundSyncHistory.count)",
        ]
        report += backgroundSyncHistory.map { record in
            "  \(record.startedAt.formatted(.iso8601)) \(record.trigger.rawValue)"
                + " \(String(format: "%.1f", record.seconds))s notified=\(record.notificationCount)"
                + " problem=\(record.problem ?? "none")"
        }
        var lines = GMLog.linesSince(0).lines
        if let lineLimit, lines.count > lineLimit {
            report.append("Showing the last \(lineLimit) of \(lines.count) lines")
            lines = lines.suffix(lineLimit)
        }
        return (report + [""] + lines).joined(separator: "\n") + "\n"
    }

    func updateDebugServer() {
        guard UserDefaults.standard.bool(forKey: GMPreferences.debugServerEnabled) else {
            debugLogServer?.stop()
            debugLogServer = nil
            debugServerURL = nil
            // An address shared earlier stops working once the server has been turned off.
            UserDefaults.standard.removeObject(forKey: GMPreferences.debugServerToken)
            return
        }
        var token = UserDefaults.standard.string(forKey: GMPreferences.debugServerToken) ?? ""
        if token.isEmpty {
            token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
            UserDefaults.standard.set(token, forKey: GMPreferences.debugServerToken)
        }
        if debugLogServer == nil {
            let server = GMDebugLogServer(port: Self.debugServerPort, token: token)
            server.start()
            debugLogServer = server
        }
        let ip = GMDebugLogServer.lanIPAddress() ?? "<device-ip>"
        debugServerURL = "http://\(ip):\(Self.debugServerPort)/logs?token=\(token)"
    }
}

func shortID(_ s: String) -> String {
    if s.isEmpty { return "?" }
    return String(s.suffix(6))
}
