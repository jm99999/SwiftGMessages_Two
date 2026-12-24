import Foundation
import GMProto
import LibGM

// The conversation list, and the contacts.
extension GMAppModel {
    // MARK: - Fetching the list

    func selectConversationFolder(_ folder: ConversationFolder) async {
        guard conversationFolder != folder else { return }
        await showConversationFolder(folder)
        await refreshConversations()
    }

    /// Switches folders and shows what is saved for the new one, without asking the phone.
    func showConversationFolder(_ folder: ConversationFolder) async {
        guard conversationFolder != folder else { return }
        conversationFolder = folder
        openConversation(nil)
        conversations = []
        // Whatever is being fetched is for the other folder.
        conversationsRefresh?.task.cancel()
        conversationsRefresh = nil
        loadMoreConversationsTask?.cancel()
        loadMoreConversationsTask = nil
        isLoadingConversations = true
        if folder == .inbox, let saved = await cache.loadConversations(), conversationFolder == folder {
            conversations = Self.mergeConversations(existing: saved, incoming: conversations)
        }
    }

    /// Fetches the newest conversations in the current folder. If that is already happening, it's done
    /// once more afterwards, because the running one may have missed whatever prompted this call.
    func refreshConversations() async {
        if let conversationsRefresh {
            needsAnotherConversationsRefresh = true
            return await conversationsRefresh.task.value
        }
        conversationsRefreshCount += 1
        let id = conversationsRefreshCount
        isLoadingConversations = true
        let task = Task {
            repeat {
                self.needsAnotherConversationsRefresh = false
                await self.fetchNewestConversations(refreshID: id)
            } while self.needsAnotherConversationsRefresh && self.conversationsRefresh?.id == id
            if self.conversationsRefresh?.id == id {
                self.conversationsRefresh = nil
                self.isLoadingConversations = false
            }
        }
        conversationsRefresh = (id, task)
        await task.value
    }

    private func fetchNewestConversations(refreshID: Int) async {
        guard let client else { return }
        let folder = conversationFolder
        let page: Client_ListConversationsResponse
        do {
            page = try await client.listConversationsPage(count: 75, folder: folder.requestFolder, cursor: nil)
        } catch {
            guard conversationsRefresh?.id == refreshID, await !handleSessionError(error) else { return }
            // The saved list is still showing, and the next refresh will probably work.
            GMLog.warn(.network, "Failed to refresh conversations: \(error.localizedDescription)")
            if connectionStatusText == Self.connectedText { connectionStatusText = "Couldn't refresh messages" }
            return
        }
        guard conversationsRefresh?.id == refreshID else { return }

        if connectionStatusText == "Couldn't refresh messages" { connectionStatusText = Self.connectedText }
        applyNewestConversations(page, folder: folder)
        GMLog.info(.network, "Refreshed conversations folder=\(folder.rawValue) page=\(page.conversations.count) more=\(page.hasCursor)")

        // Older conversations hardly change, so get them once and in the background.
        if page.hasCursor, !completeFolders.contains(folder), loadMoreConversationsTask == nil {
            loadMoreConversationsTask = Task(priority: .utility) { [weak self] in
                // Let the messages, contacts and live connection go first.
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                await self?.loadRemainingConversations(after: page.cursor, folder: folder)
                if !Task.isCancelled { self?.loadMoreConversationsTask = nil }
            }
        } else if !page.hasCursor {
            completeFolders.insert(folder)
        }
    }

    func applyNewestConversations(_ page: Client_ListConversationsResponse, folder: ConversationFolder) {
        guard folder == conversationFolder else { return }
        conversations = Self.mergeNewestPage(
            existing: conversations,
            page: page.conversations,
            isWholeFolder: !page.hasCursor,
            keeping: selectedConversationID
        )
        saveConversations()
        // Conversations the user can see here don't need notifications later.
        if isAppActive, folder == .inbox, let newest = conversations.first {
            advanceNotificationWatermark(to: newest.lastMessageTimestamp)
        }
    }

    private func loadRemainingConversations(after start: Client_Cursor, folder: ConversationFolder) async {
        guard let client else { return }
        var cursor = start
        for _ in 0..<30 {
            let page: Client_ListConversationsResponse
            do {
                page = try await client.listConversationsPage(count: 75, folder: folder.requestFolder, cursor: cursor)
            } catch {
                GMLog.warn(.network, "Background conversation page failed: \(error.localizedDescription)")
                return
            }
            guard !Task.isCancelled, conversationFolder == folder, self.client === client else { return }
            conversations = Self.mergeConversations(existing: conversations, incoming: page.conversations)
            saveConversations()
            guard page.hasCursor, !page.conversations.isEmpty else { break }
            cursor = page.cursor
        }
        completeFolders.insert(folder)
        GMLog.info(.network, "Background conversation backfill done total=\(conversations.count)")
    }

    /// For changes that come in bursts.
    func refreshConversationsSoon() {
        delayedConversationsRefreshTask?.cancel()
        delayedConversationsRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshConversations()
        }
    }

    func saveConversations() {
        // Only the inbox is kept, because that's what the app opens with.
        guard conversationFolder == .inbox else { return }
        Task { [conversations, cache] in await cache.saveConversations(conversations) }
    }

    // MARK: - Merging

    /// Combines two lists, newest first. For a conversation in both, the one with the later message
    /// wins, or the incoming one if they're equal.
    nonisolated static func mergeConversations(
        existing: [Conversations_Conversation],
        incoming: [Conversations_Conversation]
    ) -> [Conversations_Conversation] {
        var byID: [String: Conversations_Conversation] = [:]
        byID.reserveCapacity(existing.count + incoming.count)
        for conversation in existing + incoming where !conversation.conversationID.isEmpty {
            if let known = byID[conversation.conversationID],
               known.lastMessageTimestamp > conversation.lastMessageTimestamp
            {
                continue
            }
            byID[conversation.conversationID] = conversation
        }
        return sorted(Array(byID.values))
    }

    /// Adds the newest page of a folder to the list, and drops conversations that should have been in
    /// that page but weren't: they have been archived or deleted on the phone.
    nonisolated static func mergeNewestPage(
        existing: [Conversations_Conversation],
        page: [Conversations_Conversation],
        isWholeFolder: Bool,
        keeping keptID: String?
    ) -> [Conversations_Conversation] {
        let pageIDs = Set(page.map(\.conversationID))
        // Pinned conversations come first whatever their age, so they say nothing about the range.
        let oldest = page.filter { !$0.pinned }.map(\.lastMessageTimestamp).min() ?? .max
        let stillThere = existing.filter { conversation in
            if pageIDs.contains(conversation.conversationID) || conversation.conversationID == keptID { return true }
            return !isWholeFolder && conversation.lastMessageTimestamp < oldest
        }
        return mergeConversations(existing: stillThere, incoming: page)
    }

    private nonisolated static func sorted(
        _ conversations: [Conversations_Conversation]
    ) -> [Conversations_Conversation] {
        conversations.sorted {
            ($0.lastMessageTimestamp, $0.conversationID) > ($1.lastMessageTimestamp, $1.conversationID)
        }
    }

    // MARK: - Changes from the phone

    func handleConversationUpdate(_ conversation: Conversations_Conversation) {
        guard !conversation.conversationID.isEmpty else { return }
        GMLog.debug(.events, "Event conversation id=\(shortID(conversation.conversationID))")
        if ConversationFolder(conversation.status) == conversationFolder {
            conversations.removeAll { $0.conversationID == conversation.conversationID }
            conversations = Self.sorted(conversations + [conversation])
        } else {
            // It was archived, deleted or marked as spam, or belongs to a folder that isn't showing.
            conversations.removeAll { $0.conversationID == conversation.conversationID }
        }
        saveConversations()
    }

    /// Shows a message in the list. Returns false if its conversation isn't in the list.
    @discardableResult
    func updateConversationPreview(from message: Conversations_Message, markUnread: Bool) -> Bool {
        guard let index = conversations.firstIndex(where: { $0.conversationID == message.conversationID }) else {
            return false
        }

        var conversation = conversations[index]
        let isLatest = message.timestamp >= conversation.lastMessageTimestamp
            || conversation.latestMessageID.isEmpty
            || conversation.latestMessageID == message.messageID
        // An update to an older message, such as a read receipt, doesn't change the preview.
        if isLatest {
            conversation.latestMessage.displayContent = Self.previewText(for: message)
            conversation.latestMessage.fromMe = message.isFromMe ? 1 : 0
            if message.hasSenderParticipant, let name = Self.participantName(message.senderParticipant) {
                conversation.latestMessage.displayName = name
            }
            conversation.latestMessage.latestMessageStatus.status = message.messageStatus.status
            conversation.latestMessageID = message.messageID
        }
        conversation.lastMessageTimestamp = max(conversation.lastMessageTimestamp, message.timestamp)
        if markUnread { conversation.unread = true }

        conversations[index] = conversation
        conversations = Self.sorted(conversations)
        saveConversations()
        return true
    }

    nonisolated static func previewText(for message: Conversations_Message) -> String {
        if let text = message.plainText { return text }
        for info in message.messageInfo {
            if case .mediaContent(let media)? = info.data {
                return media.mediaName.isEmpty ? "Attachment" : media.mediaName
            }
        }
        return "(message)"
    }

    nonisolated static func participantName(_ participant: Conversations_Participant) -> String? {
        [participant.firstName, participant.fullName, participant.formattedNumber, participant.id.number]
            .first { !$0.isEmpty }
    }

    // MARK: - Actions

    func setConversationArchived(conversationID: String, archived: Bool) async {
        guard let client else { return }
        do {
            // The phone's answer isn't checked: the list fetched next shows what really happened.
            _ = try await client.updateConversationStatus(
                conversationID: conversationID,
                status: archived ? .archived : .active
            )
            GMLog.info(.network, "Set archived conv=\(shortID(conversationID)) archived=\(archived)")
            if selectedConversationID == conversationID { openConversation(nil) }
            await refreshConversations()
        } catch {
            guard await !handleSessionError(error) else { return }
            errorMessage = "Couldn't \(archived ? "archive" : "unarchive") the conversation: \(error.localizedDescription)"
            GMLog.error(.network, "Failed to archive conv=\(shortID(conversationID)): \(error.localizedDescription)")
        }
    }

    // MARK: - Contacts

    func refreshContacts() async {
        guard let client else { return }
        if contacts.isEmpty { contactsStatusText = "Loading contacts..." }
        do {
            async let frequent = try? client.listTopContacts()
            let all = try await client.listContacts()
            let top = await frequent
            guard self.client === client else { return }
            contacts = all.sorted {
                let lhs = $0.name.isEmpty ? $0.number.formattedNumber : $0.name
                let rhs = $1.name.isEmpty ? $1.number.formattedNumber : $1.name
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            if let top { topContacts = top }
            contactsRefreshedAt = Date()
            contactsStatusText = "\(contacts.count) contacts"
            await cache.saveContacts(contacts, top: topContacts)
            GMLog.info(.network, "Refreshed contacts count=\(contacts.count) top=\(topContacts.count)")
        } catch {
            guard self.client === client else { return }
            contactsStatusText = contacts.isEmpty ? "Contacts unavailable" : "\(contacts.count) contacts (not updated)"
            GMLog.warn(.network, "Failed to refresh contacts: \(error.localizedDescription)")
        }
    }
}
