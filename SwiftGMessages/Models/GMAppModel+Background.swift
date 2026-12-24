import Foundation
import GMProto
import LibGM

// Checking for messages while the app isn't open, and notifications.
extension GMAppModel {
    // MARK: - Background sync

    /// Checks for new messages when iOS wakes the app, and notifies about them. Cancel the calling
    /// task when iOS wants the time back. Returns whether it worked.
    func performBackgroundRefresh(trigger: GMBackgroundSyncRecord.Trigger) async -> Bool {
        guard UserDefaults.standard.bool(forKey: GMPreferences.backgroundRefreshEnabled) else { return true }
        // With the app open, or only just closed, the live connection does this.
        guard !isAppActive, !isConnectedInBackground else { return true }
        isInBackground = true
        guard let client = await loadSessionInBackground(), !Task.isCancelled, !isAppActive else { return false }
        return await runBackgroundSync(client: client, trigger: trigger)
    }

    /// Does the same as a background refresh, but with the app open.
    func runBackgroundSyncNow() async {
        guard screen == .ready, let client else { return }
        _ = await runBackgroundSync(client: client, trigger: .manual)
        // It has replaced the live connection.
        if !isInBackground { await connect() }
    }

    private func runBackgroundSync(
        client: any GMClientProtocol,
        trigger: GMBackgroundSyncRecord.Trigger
    ) async -> Bool {
        if let backgroundSync { return await backgroundSync.value }
        let task = Task { await self.sync(client: client, trigger: trigger) }
        backgroundSync = task
        isBackgroundSyncRunning = true
        defer {
            backgroundSync = nil
            isBackgroundSyncRunning = false
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func sync(client: any GMClientProtocol, trigger: GMBackgroundSyncRecord.Trigger) async -> Bool {
        let start = Date()
        GMLog.info(.network, "Background sync start trigger=\(trigger.rawValue)")
        backgroundSyncMessages = []
        let inbox = GMFetchedPage()
        var problem: String?
        do {
            try await client.connectBackground {
                do {
                    await inbox.set(try await client.listConversationsPage(count: 25, folder: .inbox, cursor: nil))
                } catch {
                    // The messages Google had waiting may still have come through.
                    GMLog.warn(.network, "Background sync couldn't get the conversations: \(error.localizedDescription)")
                }
            }
        } catch is CancellationError {
            problem = "Stopped early"
        } catch {
            problem = error.localizedDescription
            _ = await handleSessionError(error)
        }

        // Use whatever arrived, even if the end was cut short.
        await eventHandler.waitUntilHandled()
        let messages = backgroundSyncMessages ?? []
        backgroundSyncMessages = nil
        let page = await inbox.page
        if let page { applyNewestConversations(page, folder: .inbox) }
        let count = await notifyAfterSync(messages: messages, inbox: page?.conversations)
        if page == nil, problem == nil { problem = "Your phone didn't answer" }

        let record = GMBackgroundSyncRecord(
            startedAt: start,
            trigger: trigger,
            seconds: Date().timeIntervalSince(start),
            notificationCount: count,
            problem: problem
        )
        backgroundSyncHistory = Array(([record] + backgroundSyncHistory).prefix(20))
        GMBackgroundSyncRecord.saveHistory(backgroundSyncHistory)
        await saveState()
        GMLog.info(.network, "Background sync done seconds=\(String(format: "%.1f", record.seconds)) messages=\(messages.count) notified=\(count) problem=\(problem ?? "none")")
        return problem == nil
    }

    // MARK: - Notifications

    private var notificationWatermark: Int64 {
        Int64(UserDefaults.standard.integer(forKey: GMPreferences.notificationWatermark))
    }

    func advanceNotificationWatermark(to timestamp: Int64) {
        guard timestamp > notificationWatermark else { return }
        UserDefaults.standard.set(Int(timestamp), forKey: GMPreferences.notificationWatermark)
    }

    /// Notifies about what a background sync found. Returns the number of notifications.
    ///
    /// The conversation list shows which conversations are still unread on the phone, but only the
    /// last message of each. Messages that came through one by one fill in the others.
    private func notifyAfterSync(
        messages: [Conversations_Message],
        inbox: [Conversations_Conversation]?
    ) async -> Int {
        let watermark = notificationWatermark
        let newest = (messages.map(\.timestamp) + (inbox ?? []).map(\.lastMessageTimestamp)).max() ?? 0
        advanceNotificationWatermark(to: newest)
        // Before the first look there's nothing to compare with, and everything would seem new.
        guard watermark > 0, !isAppActive else { return 0 }

        var count = 0
        let listed = Dictionary((inbox ?? []).map { ($0.conversationID, $0) }, uniquingKeysWith: { $1 })
        for message in Self.mergeMessages(existing: [], incoming: messages)
            where message.messageStatus.status.isIncoming && message.timestamp > watermark
        {
            // Already read on the phone.
            if let conversation = listed[message.conversationID], !conversation.unread { continue }
            if await notifyIfNeeded(about: message) { count += 1 }
        }
        for conversation in (inbox ?? []).reversed()
            where conversation.unread && conversation.latestMessage.fromMe == 0
                && conversation.lastMessageTimestamp > watermark
        {
            if await notifyIfNeeded(about: conversation) { count += 1 }
        }
        return count
    }

    /// Whether a message should be notified about, remembering that it has been dealt with.
    private func shouldNotify(messageID: String, conversationID: String) -> Bool {
        guard UserDefaults.standard.bool(forKey: GMPreferences.notificationsEnabled) else { return false }
        if isAppActive {
            if conversationID == selectedConversationID { return false }
            if !UserDefaults.standard.bool(forKey: GMPreferences.notificationsWhenActive) { return false }
        }
        guard !handledNotificationIDs.contains(messageID) else { return false }
        handledNotificationIDs = Array((handledNotificationIDs + [messageID]).suffix(500))
        return true
    }

    @discardableResult
    func notifyIfNeeded(about message: Conversations_Message) async -> Bool {
        advanceNotificationWatermark(to: message.timestamp)
        let conversation = conversations.first { $0.conversationID == message.conversationID }
        if let conversation, ConversationFolder(conversation.status) == .spam { return false }
        guard shouldNotify(messageID: message.messageID, conversationID: message.conversationID) else { return false }

        let sender = Self.participantName(message.senderParticipant)
            ?? conversation.map(Self.displayName) ?? "Message"
        await post(
            messageID: message.messageID,
            conversation: conversation,
            conversationID: message.conversationID,
            sender: sender,
            text: Self.previewText(for: message)
        )
        return true
    }

    private func notifyIfNeeded(about conversation: Conversations_Conversation) async -> Bool {
        guard shouldNotify(messageID: conversation.latestMessageID, conversationID: conversation.conversationID) else {
            return false
        }
        let name = conversation.latestMessage.displayName
        await post(
            messageID: conversation.latestMessageID,
            conversation: conversation,
            conversationID: conversation.conversationID,
            sender: Self.isGroup(conversation) && !name.isEmpty ? name : Self.displayName(conversation),
            text: conversation.latestMessage.displayContent
        )
        return true
    }

    private func post(
        messageID: String,
        conversation: Conversations_Conversation?,
        conversationID: String,
        sender: String,
        text: String
    ) async {
        let showsText = UserDefaults.standard.bool(forKey: GMPreferences.notificationsPreview) && !text.isEmpty
        await postNotification(GMMessageNotification(
            messageID: messageID,
            conversationID: conversationID,
            title: sender,
            subtitle: conversation.flatMap { Self.isGroup($0) ? Self.displayName($0) : nil },
            body: showsText ? text : "New message",
            playSound: UserDefaults.standard.bool(forKey: GMPreferences.notificationsSound)
        ))
    }

    private static func isGroup(_ conversation: Conversations_Conversation) -> Bool {
        conversation.isGroupChat || conversation.participants.filter { !$0.isMe }.count > 1
    }

    private static func displayName(_ conversation: Conversations_Conversation) -> String {
        let name = conversation.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let names = conversation.participants.filter { !$0.isMe }.compactMap(participantName)
        return names.isEmpty ? "Group message" : names.prefix(3).joined(separator: ", ")
    }
}

/// Carries the conversation list out of the background connection.
private actor GMFetchedPage {
    private(set) var page: Client_ListConversationsResponse?

    func set(_ page: Client_ListConversationsResponse) {
        self.page = page
    }
}
