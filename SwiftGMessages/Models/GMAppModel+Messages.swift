import Foundation
import GMProto
import LibGM

// The open conversation: its messages, read state and typing.
extension GMAppModel {
    // MARK: - Opening a conversation

    /// Opens a conversation, or closes the open one. The selection changes at once; messages follow.
    func openConversation(_ conversationID: String?) {
        guard selectedConversationID != conversationID else { return }
        changeSelection(to: conversationID)
        Task { await self.loadSelectedConversation(conversationID) }
    }

    /// Shows a conversation's saved messages, then fetches the newest ones.
    func selectConversation(_ conversationID: String?) async {
        guard selectedConversationID != conversationID else { return }
        changeSelection(to: conversationID)
        await loadSelectedConversation(conversationID)
    }

    /// Shows what is saved for a conversation, without asking the phone.
    func showConversation(_ conversationID: String) async {
        changeSelection(to: conversationID)
        await showSavedMessages(conversationID: conversationID)
    }

    private func loadSelectedConversation(_ conversationID: String?) async {
        guard let conversationID else { return }
        await showSavedMessages(conversationID: conversationID)
        guard selectedConversationID == conversationID else { return }
        await refreshOpenConversation()
    }

    private func changeSelection(to conversationID: String?) {
        stopOutgoingTyping()
        linkPrefetchTask?.cancel()
        remoteTypingClearTask?.cancel()
        typingIndicatorText = nil
        markReadTask?.cancel()

        selectedConversationID = conversationID
        messages = []
        messagesCursor = nil
        messagesLoadFailed = false
        hasReadMessagesCache = conversationID == nil
        isLoadingMessages = conversationID != nil
        UserDefaults.standard.set(conversationID, forKey: Self.lastSelectedConversationKey)
        GMLog.info(.app, "Select conversation conv=\(conversationID.map(shortID) ?? "nil")")
    }

    private func showSavedMessages(conversationID: String) async {
        let saved = await cache.loadMessages(conversationID: conversationID)
        guard selectedConversationID == conversationID, !hasReadMessagesCache else { return }
        hasReadMessagesCache = true
        if let saved {
            // Messages that arrived during the wait are in `messages`.
            messages = Self.mergeMessages(existing: saved.messages, incoming: messages)
            messagesCursor = saved.cursor
            markInterruptedSends()
        }
        messagesDidChange()
        await GMNotifications.removeDelivered(conversationID: conversationID)
    }

    /// Opens the conversation of a tapped notification.
    func openConversationFromNotification(_ conversationID: String) {
        guard screen == .ready else {
            conversationToOpen = conversationID
            return
        }
        Task {
            let isSwitching = conversationFolder != .inbox
            await showConversationFolder(.inbox)
            openConversation(conversationID)
            if isSwitching { await refreshConversations() }
        }
    }

    // MARK: - Fetching messages

    func refreshOpenConversation() async {
        guard let conversationID = selectedConversationID else { return }
        if let messagesLoad, messagesLoad.conversationID == conversationID {
            return await messagesLoad.task.value
        }
        let task = Task { await self.fetchNewestMessages(conversationID: conversationID) }
        messagesLoad = (conversationID, task)
        isLoadingMessages = true
        messagesLoadFailed = false
        await task.value
        if messagesLoad?.task == task { messagesLoad = nil }
        if selectedConversationID == conversationID, messagesLoad == nil { isLoadingMessages = false }
    }

    private func fetchNewestMessages(conversationID: String) async {
        guard let client else { return }
        let page: (messages: [Conversations_Message], cursor: Client_Cursor?)
        do {
            page = try await client.fetchMessages(conversationID: conversationID, count: 75, cursor: nil)
        } catch {
            guard !Task.isCancelled, await !handleSessionError(error) else { return }
            GMLog.warn(.network, "Failed to load messages conv=\(shortID(conversationID)): \(error.localizedDescription)")
            // Only shown if there's nothing saved to show instead.
            if selectedConversationID == conversationID { messagesLoadFailed = true }
            return
        }
        guard self.client === client else { return }
        GMLog.info(.network, "Fetched messages conv=\(shortID(conversationID)) count=\(page.messages.count) more=\(page.cursor != nil)")

        guard selectedConversationID == conversationID else {
            // The user has moved on, but the next visit can use these.
            await cache.updateMessagesIfCached(conversationID: conversationID) { messages, cursor in
                (messages, cursor) = Self.mergeNewestPage(
                    existing: messages, cursor: cursor, page: page.messages, pageCursor: page.cursor
                )
            }
            return
        }
        (messages, messagesCursor) = Self.mergeNewestPage(
            existing: messages, cursor: messagesCursor, page: page.messages, pageCursor: page.cursor
        )
        // The page may have shown that a message without an answer did go out.
        let shownIDs = Set(messages.map(\.messageID))
        pendingSends = pendingSends.filter { $0.value.conversationID != conversationID || shownIDs.contains($0.key) }
        messagesDidChange()
    }

    var hasOlderMessages: Bool { messagesCursor != nil }

    func loadOlderMessages() async {
        await fetchOlderMessages(count: 75)
    }

    /// Returns false if there's nothing more to fetch now.
    @discardableResult
    private func fetchOlderMessages(count: Int) async -> Bool {
        guard let client, let conversationID = selectedConversationID, let cursor = messagesCursor,
              !isLoadingOlderMessages
        else { return false }
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        do {
            let page = try await client.fetchMessages(conversationID: conversationID, count: count, cursor: cursor)
            // If the conversation was closed or reset meanwhile, this page no longer fits.
            guard selectedConversationID == conversationID, messagesCursor == cursor else { return false }
            messages = Self.mergeMessages(existing: messages, incoming: page.messages)
            messagesCursor = page.messages.isEmpty || page.cursor == cursor ? nil : page.cursor
            messagesDidChange()
            return messagesCursor != nil
        } catch {
            guard selectedConversationID == conversationID, await !handleSessionError(error) else { return false }
            errorMessage = "Couldn't load older messages: \(error.localizedDescription)"
            return false
        }
    }

    /// Fetches everything before the messages that are already here.
    func syncAllMessagesForSelected() async {
        guard let conversationID = selectedConversationID, !isSyncingAllMessages else { return }
        isSyncingAllMessages = true
        syncProgressText = "Syncing..."
        defer {
            isSyncingAllMessages = false
            syncProgressText = ""
        }
        await refreshOpenConversation()
        while selectedConversationID == conversationID, await fetchOlderMessages(count: 200) {
            syncProgressText = "Fetched \(messages.count) messages..."
        }
    }

    /// Call after changing `messages`.
    func messagesDidChange() {
        guard hasReadMessagesCache, let conversationID = selectedConversationID else { return }
        Task { [messages, messagesCursor, cache] in
            await cache.saveMessages(conversationID: conversationID, messages: messages, cursor: messagesCursor)
        }
        scheduleMarkRead()
        prefetchLinkPreviews()
    }

    /// Changes one message wherever it is: on screen, or in the saved copy of another conversation.
    func updateMessage(
        id: String,
        conversationID: String,
        _ change: @escaping @Sendable (inout Conversations_Message) -> Void
    ) async {
        if selectedConversationID == conversationID, hasReadMessagesCache {
            guard let index = messages.firstIndex(where: { $0.messageID == id }) else { return }
            change(&messages[index])
            messagesDidChange()
        } else {
            await cache.updateMessagesIfCached(conversationID: conversationID) { messages, _ in
                guard let index = messages.firstIndex(where: { $0.messageID == id }) else { return }
                change(&messages[index])
            }
        }
    }

    func removeMessage(id: String, conversationID: String) async {
        if selectedConversationID == conversationID, hasReadMessagesCache {
            messages.removeAll { $0.messageID == id }
            messagesDidChange()
        } else {
            await cache.updateMessagesIfCached(conversationID: conversationID) { messages, _ in
                messages.removeAll { $0.messageID == id }
            }
        }
    }

    // MARK: - Merging

    /// Combines two lists of messages, oldest first. Incoming messages replace existing ones with the
    /// same ID, and the temporary copy of a message sent from here.
    nonisolated static func mergeMessages(
        existing: [Conversations_Message],
        incoming: [Conversations_Message]
    ) -> [Conversations_Message] {
        var merged = existing
        var indexByID: [String: Int] = [:]
        var placeholderByTmpID: [String: Int] = [:]
        for (index, message) in existing.enumerated() {
            indexByID[message.messageID] = index
            if message.isLocalPlaceholder { placeholderByTmpID[message.messageID] = index }
        }
        for message in incoming {
            if let index = indexByID[message.messageID] {
                merged[index] = message
            } else if let index = placeholderByTmpID.removeValue(forKey: message.tmpID) {
                merged[index] = message
                indexByID[message.messageID] = index
            } else {
                indexByID[message.messageID] = merged.count
                merged.append(message)
            }
        }
        return merged.enumerated()
            .sorted { ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset) }
            .map(\.element)
    }

    /// Adds the newest page of a conversation to the messages that are already here.
    ///
    /// The page is complete for the time it covers, so messages missing from it were deleted on the
    /// phone. If it starts after the last message we have, there are messages in between that we don't
    /// have; what's here is dropped then, and can be fetched again by scrolling back.
    nonisolated static func mergeNewestPage(
        existing: [Conversations_Message],
        cursor: Client_Cursor?,
        page: [Conversations_Message],
        pageCursor: Client_Cursor?
    ) -> (messages: [Conversations_Message], cursor: Client_Cursor?) {
        guard let oldest = page.map(\.timestamp).min(), let newest = page.map(\.timestamp).max() else {
            return (existing, cursor)
        }
        let pageIDs = Set(page.map(\.messageID))
        let placeholders = existing.filter(\.isLocalPlaceholder)
        let known = existing.filter { !$0.isLocalPlaceholder }
        let isConnected = pageCursor == nil || known.contains { pageIDs.contains($0.messageID) }

        let kept = known.filter { message in
            if pageIDs.contains(message.messageID) || message.timestamp > newest { return true }
            return isConnected && message.timestamp < oldest
        }
        let waiting = removingDelivered(placeholders, known: known, page: page)
        let messages = mergeMessages(existing: kept + waiting, incoming: page)
        guard isConnected, kept.contains(where: { $0.timestamp < oldest }) else { return (messages, pageCursor) }
        return (messages, cursor)
    }

    /// Drops temporary messages whose real copy is in the page. That usually shows from the temporary
    /// ID, but the phone doesn't always send that back.
    private nonisolated static func removingDelivered(
        _ placeholders: [Conversations_Message],
        known: [Conversations_Message],
        page: [Conversations_Message]
    ) -> [Conversations_Message] {
        let knownIDs = Set(known.map(\.messageID))
        let sentHere = Set(placeholders.map(\.messageID))
        var candidates = page.filter {
            $0.isFromMe && !knownIDs.contains($0.messageID) && !sentHere.contains($0.tmpID)
        }
        func isCopy(_ message: Conversations_Message, of placeholder: Conversations_Message) -> Bool {
            let minute: Int64 = 60_000_000
            return message.isFromMe
                && message.plainText == placeholder.plainText && message.hasMedia == placeholder.hasMedia
                && message.timestamp > placeholder.timestamp - minute
                && message.timestamp < placeholder.timestamp + 5 * minute
        }
        return placeholders.filter { placeholder in
            if let match = candidates.firstIndex(where: { isCopy($0, of: placeholder) }) {
                candidates.remove(at: match)
                return false
            }
            // The phone has confirmed this one, so its real copy exists and may have come in earlier.
            return !(placeholder.messageStatus.status == .outgoingComplete
                && page.contains { isCopy($0, of: placeholder) })
        }
    }

    /// Adds one message that the phone reported by itself.
    nonisolated static func mergeReportedMessage(
        existing: [Conversations_Message],
        message: Conversations_Message
    ) -> [Conversations_Message] {
        let placeholders = existing.filter(\.isLocalPlaceholder)
        guard message.isFromMe, !placeholders.isEmpty else {
            return mergeMessages(existing: existing, incoming: [message])
        }
        let known = existing.filter { !$0.isLocalPlaceholder }
        let waiting = removingDelivered(placeholders, known: known, page: [message])
        return mergeMessages(existing: known + waiting, incoming: [message])
    }

    // MARK: - Changes from the phone

    func handleMessage(_ message: Conversations_Message, isOld: Bool) async {
        GMLog.debug(.events, "Event message conv=\(shortID(message.conversationID)) id=\(shortID(message.messageID)) old=\(isOld)")
        guard !message.conversationID.isEmpty, !message.messageID.isEmpty else { return }

        if message.messageStatus.status == .messageDeleted {
            await removeMessage(id: message.messageID, conversationID: message.conversationID)
            refreshConversationsSoon()
            return
        }

        if message.conversationID == selectedConversationID {
            messages = Self.mergeReportedMessage(existing: messages, message: message)
            messagesDidChange()
        } else {
            await cache.updateMessagesIfCached(conversationID: message.conversationID) { messages, _ in
                messages = Self.mergeReportedMessage(existing: messages, message: message)
            }
        }
        if !message.tmpID.isEmpty { pendingSends[message.tmpID] = nil }

        let isReading = isAppActive && message.conversationID == selectedConversationID
        let isNew = message.messageStatus.status.isIncoming && !isOld
        let isListed = updateConversationPreview(from: message, markUnread: isNew && !isReading)
        if !isListed, conversationFolder == .inbox { refreshConversationsSoon() }

        if backgroundSyncMessages != nil {
            backgroundSyncMessages?.append(message)
        } else if isNew {
            await notifyIfNeeded(about: message)
        }
    }

    // MARK: - Actions

    func deleteMessage(messageID: String) async {
        guard let conversationID = selectedConversationID else { return }
        if messageID.hasPrefix("tmp_") {
            // It only exists here.
            pendingSends[messageID] = nil
            await removeMessage(id: messageID, conversationID: conversationID)
            refreshConversationsSoon()
            return
        }
        guard let client else { return }
        do {
            guard try await client.deleteMessage(messageID: messageID) else {
                errorMessage = "Your phone didn't delete the message."
                return
            }
            GMLog.info(.network, "Deleted message id=\(shortID(messageID))")
            await removeMessage(id: messageID, conversationID: conversationID)
            refreshConversationsSoon()
        } catch {
            guard await !handleSessionError(error) else { return }
            errorMessage = "Failed to delete message: \(error.localizedDescription)"
            GMLog.error(.network, "Failed to delete message id=\(shortID(messageID)): \(error.localizedDescription)")
        }
    }

    func react(to messageID: String, emoji: String) async {
        guard let client, let conversationID = selectedConversationID else { return }
        do {
            let accepted = try await client.sendReaction(
                messageID: messageID,
                emoji: emoji,
                action: .add,
                simPayload: outgoingSIM(forConversation: conversationID)?.payload
            )
            GMLog.info(.network, "React message id=\(shortID(messageID)) accepted=\(accepted)")
            if !accepted { errorMessage = "Your phone didn't send the reaction." }
        } catch {
            guard await !handleSessionError(error) else { return }
            errorMessage = "Failed to send reaction: \(error.localizedDescription)"
            GMLog.error(.network, "Failed to react message id=\(shortID(messageID)): \(error.localizedDescription)")
        }
    }

    // MARK: - Marking as read

    /// Tells the phone that the open conversation has been read, once it has been on screen for a
    /// moment. Nothing is marked while the app isn't in front of the user.
    func scheduleMarkRead() {
        guard isAppActive, UserDefaults.standard.bool(forKey: GMPreferences.sendReadReceipts),
              let conversationID = selectedConversationID,
              let newest = messages.last(where: { $0.messageStatus.status.isIncoming }),
              lastMarkedReadByConversation[conversationID] != newest.messageID
        else { return }

        markReadTask?.cancel()
        markReadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, let self, self.isAppActive, let client = self.client,
                  self.selectedConversationID == conversationID
            else { return }
            do {
                try await client.markRead(conversationID: conversationID, messageID: newest.messageID)
                self.lastMarkedReadByConversation[conversationID] = newest.messageID
                GMLog.info(.network, "Mark read conv=\(shortID(conversationID)) msg=\(shortID(newest.messageID))")
                if let index = self.conversations.firstIndex(where: { $0.conversationID == conversationID }),
                   self.conversations[index].unread
                {
                    self.conversations[index].unread = false
                    self.saveConversations()
                }
            } catch {
                GMLog.debug(.network, "Mark read failed conv=\(shortID(conversationID)): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Typing

    func userDraftTextDidChange(_ text: String, conversationID: String) async {
        guard let client, UserDefaults.standard.bool(forKey: GMPreferences.sendTypingIndicators) else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            stopOutgoingTyping()
            return
        }

        if let outgoingTyping, outgoingTyping.conversationID != conversationID { stopOutgoingTyping() }
        // Say so when the typing pauses.
        outgoingTypingStopTask?.cancel()
        outgoingTypingStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.stopOutgoingTyping()
        }

        if let outgoingTyping, outgoingTyping.sentAt.timeIntervalSinceNow > -2 { return }
        outgoingTyping = (conversationID, Date())
        try? await client.setTyping(
            conversationID: conversationID,
            isTyping: true,
            simPayload: outgoingSIM(forConversation: conversationID)?.payload
        )
    }

    /// Returns right away; nothing should wait for the other side to hear about this.
    func stopOutgoingTyping() {
        outgoingTypingStopTask?.cancel()
        outgoingTypingStopTask = nil
        guard let typing = outgoingTyping else { return }
        outgoingTyping = nil
        guard let client else { return }
        let simPayload = outgoingSIM(forConversation: typing.conversationID)?.payload
        Task {
            try? await client.setTyping(
                conversationID: typing.conversationID,
                isTyping: false,
                simPayload: simPayload
            )
        }
    }

    func handleTypingEvent(_ data: Events_TypingData) {
        guard UserDefaults.standard.bool(forKey: GMPreferences.showTypingIndicators) else { return }
        guard !data.conversationID.isEmpty, data.conversationID == selectedConversationID else { return }

        remoteTypingClearTask?.cancel()
        guard data.type == .startedTyping else {
            typingIndicatorText = nil
            return
        }

        let name = typingUserName(number: data.hasUser ? data.user.number : "", conversationID: data.conversationID)
        typingIndicatorText = name.map { "\($0) is typing..." } ?? "Typing..."
        remoteTypingClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.typingIndicatorText = nil
        }
    }

    private func typingUserName(number: String, conversationID: String) -> String? {
        guard let conversation = conversations.first(where: { $0.conversationID == conversationID }) else { return nil }
        let normalized = GMPhoneNumber.normalize(number)
        return conversation.participants
            .first { participant in
                !participant.isMe && [participant.id.number, participant.formattedNumber].contains {
                    $0 == number || (!normalized.isEmpty && GMPhoneNumber.normalize($0) == normalized)
                }
            }
            .flatMap(Self.participantName)
    }
}
