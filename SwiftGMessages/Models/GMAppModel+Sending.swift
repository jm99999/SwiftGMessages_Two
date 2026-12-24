import Foundation
import GMProto
import LibGM

/// What it takes to send a message, kept until the phone has accepted it.
nonisolated struct GMPendingSend: Sendable {
    var conversationID: String
    var text: String?
    var attachment: GMOutgoingAttachment?
    /// The attachment once it has been uploaded, so trying again doesn't upload it again.
    var media: Conversations_MediaContent?
}

nonisolated enum GMSendError: LocalizedError, Equatable {
    case noOutgoingNumber
    case refused(Int)
    case invalidNumber
    case noConversation

    var errorDescription: String? {
        switch self {
        case .noOutgoingNumber:
            "Your phone hasn't said which number to send from. Refresh the conversations and try again."
        case .refused(let code):
            "Your phone refused to send it (code \(code))."
        case .invalidNumber:
            "Enter a phone number, or pick a contact from the list."
        case .noConversation:
            "Your phone couldn't open a conversation with that number."
        }
    }
}

// Drafts, sending, new conversations and the choice of SIM.
extension GMAppModel {
    static let unconfirmedText = "Not confirmed. Check your phone before sending it again."

    // MARK: - Drafts

    func draft(for conversationID: String) -> String {
        drafts[conversationID] ?? ""
    }

    func setDraft(_ text: String, for conversationID: String) {
        drafts[conversationID] = text.isEmpty ? nil : text
    }

    // MARK: - Sending

    func sendMessage(text: String, to conversationID: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await send(GMPendingSend(conversationID: conversationID, text: trimmed))
    }

    func sendMedia(_ attachment: GMOutgoingAttachment, caption: String?, to conversationID: String) async {
        let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        await send(GMPendingSend(
            conversationID: conversationID,
            text: caption.isEmpty ? nil : caption,
            attachment: attachment
        ))
    }

    /// Sends a message again that failed, either here or on the phone.
    func retryMessage(_ message: Conversations_Message) async {
        var pending = pendingSends.removeValue(forKey: message.messageID)
            ?? GMPendingSend(conversationID: message.conversationID, text: message.plainText)
        if pending.attachment == nil, pending.media == nil, message.hasMedia {
            for info in message.messageInfo {
                if case .mediaContent(let media)? = info.data, !media.mediaID.isEmpty { pending.media = media }
            }
            guard pending.media != nil else {
                errorMessage = "The attachment is no longer available here. Choose it again to send it."
                return
            }
        }
        if message.isLocalPlaceholder {
            await removeMessage(id: message.messageID, conversationID: message.conversationID)
        }
        await send(pending)
    }

    /// Shows the message right away, then sends it after any earlier ones for the same conversation.
    private func send(_ pending: GMPendingSend) async {
        let tmpID = String(format: "tmp_%012lld", Int64.random(in: 0..<1_000_000_000_000))
        let conversationID = pending.conversationID
        pendingSends[tmpID] = pending
        if outgoingTyping?.conversationID == conversationID { stopOutgoingTyping() }

        let placeholder = makePlaceholder(for: pending, tmpID: tmpID)
        if selectedConversationID == conversationID {
            messages = Self.mergeMessages(existing: messages, incoming: [placeholder])
            messagesDidChange()
        }
        updateConversationPreview(from: placeholder, markUnread: false)

        let previous = sendQueues[conversationID]?.task
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            // Finish sending even if the user switches to another app now.
            let time = GMBackgroundTime()
            time.begin(name: "Send message")
            await self.deliver(tmpID: tmpID)
            time.end()
        }
        sendQueues[conversationID] = (tmpID, task)
        await task.value
        if sendQueues[conversationID]?.tmpID == tmpID { sendQueues[conversationID] = nil }
    }

    private func deliver(tmpID: String) async {
        guard let client, var pending = pendingSends[tmpID] else { return }
        let conversationID = pending.conversationID
        /// Whether the phone may have received the message although no answer came back.
        var mayHaveArrived = false
        do {
            let conversation = try await conversationForSending(conversationID, client: client)
            if pending.media == nil, let attachment = pending.attachment {
                let media = try await client.uploadMedia(
                    data: attachment.data, fileName: attachment.fileName, mimeType: attachment.mimeType
                )
                GMLog.info(.media, "Uploaded media conv=\(shortID(conversationID)) bytes=\(attachment.data.count) mime=\(attachment.mimeType)")
                pending.media = media
                // The user may have deleted the message while it was uploading.
                guard pendingSends[tmpID] != nil else { return }
                pendingSends[tmpID] = pending
            }

            let request = makeSendRequest(for: pending, conversation: conversation, tmpID: tmpID)
            mayHaveArrived = true
            let response = try await client.sendMessage(request)
            mayHaveArrived = false
            GMLog.info(.network, "Send message conv=\(shortID(conversationID)) tmpID=\(shortID(tmpID)) status=\(response.status.rawValue)")
            guard response.status == .success else { throw GMSendError.refused(response.status.rawValue) }

            pendingSends[tmpID] = nil
            // The phone sends the real message separately, which replaces this one.
            await setPlaceholderStatus(.outgoingComplete, text: "", tmpID: tmpID, conversationID: conversationID)
        } catch {
            guard self.client === client else { return }
            GMLog.error(.network, "Failed to send conv=\(shortID(conversationID)) tmpID=\(shortID(tmpID)) uncertain=\(mayHaveArrived): \(error.localizedDescription)")
            guard await !handleSessionError(error) else { return }
            if (error as? URLError)?.requestWasNeverSent == true { mayHaveArrived = false }
            // If the real message has already shown up, there's nothing wrong.
            guard pendingSends[tmpID] != nil else { return }

            let text = mayHaveArrived ? Self.unconfirmedText : "Not sent. \(error.localizedDescription)"
            await setPlaceholderStatus(.outgoingFailedGeneric, text: text, tmpID: tmpID, conversationID: conversationID)
            if selectedConversationID != conversationID {
                let name = conversations.first { $0.conversationID == conversationID }?.name ?? ""
                errorMessage = "Message to \(name.isEmpty ? "another conversation" : name): \(text)"
            }
        }
    }

    /// Has no effect once the real message has replaced the temporary one.
    private func setPlaceholderStatus(
        _ status: Conversations_MessageStatusType,
        text: String,
        tmpID: String,
        conversationID: String
    ) async {
        await updateMessage(id: tmpID, conversationID: conversationID) { message in
            message.messageStatus.status = status
            message.messageStatus.statusText = text
        }
    }

    /// Marks messages that were still being sent when the app was closed.
    func markInterruptedSends() {
        for index in messages.indices where messages[index].isLocalPlaceholder {
            guard messages[index].messageStatus.status == .outgoingSending,
                  pendingSends[messages[index].messageID] == nil
            else { continue }
            messages[index].messageStatus.status = .outgoingFailedGeneric
            messages[index].messageStatus.statusText = Self.unconfirmedText
        }
    }

    private func conversationForSending(
        _ conversationID: String,
        client: any GMClientProtocol
    ) async throws -> Conversations_Conversation {
        if let known = conversations.first(where: { $0.conversationID == conversationID }),
           !known.defaultOutgoingID.isEmpty
        {
            return known
        }
        let fetched = try await client.getConversation(id: conversationID)
        handleConversationUpdate(fetched)
        guard !fetched.defaultOutgoingID.isEmpty else { throw GMSendError.noOutgoingNumber }
        return fetched
    }

    private func makeSendRequest(
        for pending: GMPendingSend,
        conversation: Conversations_Conversation,
        tmpID: String
    ) -> Client_SendMessageRequest {
        var request = Client_SendMessageRequest()
        request.conversationID = conversation.conversationID
        request.tmpID = tmpID

        let sim = outgoingSIM(for: conversation)
        if let sim {
            request.simpayload = sim.payload
        } else if conversation.simCard.simdata.hasSimpayload {
            // The phone's SIM list hasn't arrived yet; use what the conversation carries.
            request.simpayload = conversation.simCard.simdata.simpayload
        } else if let me = conversation.participants.first(where: { $0.isMe }), me.hasSimPayload {
            request.simpayload = me.simPayload
        }

        var payload = Client_MessagePayload()
        payload.tmpID = tmpID
        payload.tmpID2 = tmpID
        payload.conversationID = conversation.conversationID
        payload.participantID = sim?.id ?? conversation.defaultOutgoingID
        payload.messageInfo = Self.messageInfo(text: pending.text, media: pending.media)
        request.messagePayload = payload
        return request
    }

    private static func messageInfo(
        text: String?,
        media: Conversations_MediaContent?
    ) -> [Conversations_MessageInfo] {
        var parts: [Conversations_MessageInfo] = []
        if let media {
            var part = Conversations_MessageInfo()
            part.mediaContent = media
            parts.append(part)
        }
        if let text {
            var part = Conversations_MessageInfo()
            part.messageContent.content = text
            parts.append(part)
        }
        return parts
    }

    /// The copy shown until the phone sends back the real message.
    private func makePlaceholder(for pending: GMPendingSend, tmpID: String) -> Conversations_Message {
        let conversation = conversations.first { $0.conversationID == pending.conversationID }
        var message = Conversations_Message()
        message.messageID = tmpID
        message.tmpID = tmpID
        message.conversationID = pending.conversationID
        // Keep it at the bottom even if this device's clock is behind the phone's.
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        message.timestamp = max(
            now,
            selectedConversationID == pending.conversationID ? (messages.last?.timestamp ?? 0) + 1 : 0
        )
        message.messageStatus.status = .outgoingSending
        if let conversation {
            message.participantID = outgoingSIM(for: conversation)?.id ?? conversation.defaultOutgoingID
        }
        if let me = conversation?.participants.first(where: { $0.isMe }) {
            message.senderParticipant = me
        } else {
            message.senderParticipant.isMe = true
        }

        var media = pending.media
        if media == nil, let attachment = pending.attachment {
            var preview = Conversations_MediaContent()
            preview.mediaName = attachment.fileName
            preview.mimeType = attachment.mimeType
            preview.size = Int64(attachment.data.count)
            // Shows the picture itself right away. Larger files are listed by name.
            if attachment.data.count < 5_000_000 { preview.mediaData = attachment.data }
            media = preview
        }
        message.messageInfo = Self.messageInfo(text: pending.text, media: media)
        return message
    }

    // MARK: - New conversations

    /// Opens the conversation with a number, starting it if there is none, and sends the message.
    /// Throws if the conversation couldn't be opened; nothing has been sent then.
    func createConversation(phoneNumberRaw: String, initialMessage: String?, simID: String?) async throws {
        guard let number = GMPhoneNumber.sendable(phoneNumberRaw) else { throw GMSendError.invalidNumber }
        guard let client else { throw GMClientError.notLoggedIn }
        let conversation: Conversations_Conversation
        do {
            let response = try await client.getOrCreateConversation(
                numbers: [number],
                rcsGroupName: nil,
                createRCSGroup: false
            )
            guard response.hasConversation, !response.conversation.conversationID.isEmpty else {
                throw GMSendError.noConversation
            }
            conversation = response.conversation
        } catch {
            GMLog.error(.network, "Failed to create conversation: \(error.localizedDescription)")
            _ = await handleSessionError(error)
            throw error
        }
        let conversationID = conversation.conversationID
        GMLog.info(.network, "Created/loaded conversation conv=\(shortID(conversationID))")

        await showConversationFolder(.inbox)
        if !conversations.contains(where: { $0.conversationID == conversationID }) {
            conversations.insert(conversation, at: 0)
        }
        if let simID { chooseSIM(simID, forConversation: conversationID) }
        openConversation(conversationID)
        refreshConversationsSoon()
        if let initialMessage {
            Task { await self.sendMessage(text: initialMessage, to: conversationID) }
        }
    }

    // MARK: - SIMs

    func handleSettings(_ settings: Settings_Settings) async {
        var merged = settings
        // Some updates leave the SIM list out; that doesn't mean the SIMs are gone.
        if merged.simcards.isEmpty, let known = phoneSettings?.simcards {
            merged.simcards = known
        }
        phoneSettings = merged
        await cache.savePhoneSettings(merged)
        GMLog.debug(.events, "Event settings (bugleVersion=\(settings.bugleVersion) simcards=\(settings.simcards.count) usable=\(sims.count))")
    }

    /// The phone's SIMs. More than one means the user has a choice to make.
    var sims: [GMSIM] { GMSIM.sims(from: phoneSettings) }

    /// The SIM the next message in this conversation goes out on, or nil if the phone hasn't said.
    func outgoingSIM(forConversation conversationID: String) -> GMSIM? {
        conversations.first { $0.conversationID == conversationID }.flatMap(outgoingSIM(for:))
    }

    private func outgoingSIM(for conversation: Conversations_Conversation) -> GMSIM? {
        let sims = self.sims
        if let choice = simChoices[conversation.conversationID],
           choice.applies(whenPhoneDefaultIs: conversation.defaultOutgoingID),
           let chosen = sims.first(where: { $0.id == choice.simID })
        {
            return chosen
        }
        return sims.first { $0.id == conversation.defaultOutgoingID }
    }

    /// Whether the SIM can be switched here. An RCS group belongs to the number that joined it.
    func canChooseSIM(forConversation conversationID: String) -> Bool {
        guard sims.count > 1,
              let conversation = conversations.first(where: { $0.conversationID == conversationID })
        else { return false }
        return !(conversation.isGroupChat && conversation.type == .rcs)
    }

    func chooseSIM(_ simID: String, forConversation conversationID: String) {
        guard sims.contains(where: { $0.id == simID }) else { return }
        let phoneDefault = conversations.first { $0.conversationID == conversationID }?.defaultOutgoingID ?? ""
        simChoices[conversationID] = GMSIMChoice(simID: simID, phoneDefaultID: phoneDefault)
        GMLog.info(.app, "SIM chosen conv=\(shortID(conversationID)) sameAsPhone=\(simID == phoneDefault)")
    }
}
