import GMProto

nonisolated extension Conversations_MessageStatusType {
    var isOutgoingFailure: Bool {
        switch self {
        case .outgoingFailedGeneric, .outgoingFailedEmergencyNumber, .outgoingCanceled, .outgoingFailedTooLarge,
             .outgoingFailedRecipientLostRcs, .outgoingFailedNoRetryNoFallback, .outgoingFailedRecipientDidNotDecrypt,
             .outgoingFailedRecipientLostEncryption, .outgoingFailedRecipientDidNotDecryptNoMoreRetry,
             .outgoingFailedRecipientNegativeDelivery,
             .messageStatusOutgoingFailedEmergencyProtocolDeterminationMessage,
             .outgoingRestricted, .outgoingFailedToEncrypt:
            return true
        default:
            return false
        }
    }

    var isIncomingFailure: Bool {
        switch self {
        case .incomingDownloadFailed, .incomingExpiredOrNotAvailable, .incomingDownloadCanceled,
             .incomingDownloadFailedTooLarge, .incomingDownloadFailedSimHasNoData, .incomingFailedToDecrypt,
             .incomingDecryptionAborted, .incomingDownloadRestricted:
            return true
        default:
            return false
        }
    }

    /// A message someone sent us, as opposed to our own, a group notice or a deleted message.
    var isIncoming: Bool { (100..<200).contains(rawValue) && self != .incomingDeleted }
}

nonisolated extension Conversations_MessageStatusType {
    /// A line the phone adds to a conversation, such as "Texting with..." or someone joining a group.
    var isNotice: Bool { (200..<300).contains(rawValue) }
}

nonisolated extension Conversations_Message {
    /// Shown on this device before the phone has confirmed it exists.
    var isLocalPlaceholder: Bool { messageID.hasPrefix("tmp_") }

    /// A message we sent, whether from here or from the phone.
    var isFromMe: Bool {
        switch messageStatus.status.rawValue {
        case 1..<100: true
        case 100..<300: false
        default: hasSenderParticipant && senderParticipant.isMe
        }
    }

    var plainText: String? {
        for info in messageInfo {
            if case .messageContent(let content)? = info.data, !content.content.isEmpty { return content.content }
        }
        return nil
    }

    var hasMedia: Bool {
        messageInfo.contains { info in
            if case .mediaContent? = info.data { return true }
            return false
        }
    }
}
