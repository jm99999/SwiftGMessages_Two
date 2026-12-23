import Crypto
import Foundation
import GMProto

/// Protocol-level fields used when constructing an outgoing message.
public struct GMSendMessageOptions: Sendable {
    public var temporaryID: String?
    public var participantID: String
    public var simPayload: Settings_SIMPayload?
    public var forceRCS: Bool
    public var replyToMessageID: String?

    public init(
        temporaryID: String? = nil,
        participantID: String = "",
        simPayload: Settings_SIMPayload? = nil,
        forceRCS: Bool = false,
        replyToMessageID: String? = nil
    ) {
        self.temporaryID = temporaryID
        self.participantID = participantID
        self.simPayload = simPayload
        self.forceRCS = forceRCS
        self.replyToMessageID = replyToMessageID
    }
}

enum GMSendMessageBuilder {
    static func make(
        conversationID: String,
        messageInfo: [Conversations_MessageInfo],
        options: GMSendMessageOptions
    ) -> Client_SendMessageRequest {
        let temporaryID = (options.temporaryID ?? UUID().uuidString).lowercased()

        var payload = Client_MessagePayload()
        payload.tmpID = temporaryID
        payload.tmpID2 = temporaryID
        payload.conversationID = conversationID
        payload.participantID = options.participantID
        payload.messageInfo = messageInfo

        var request = Client_SendMessageRequest()
        request.conversationID = conversationID
        request.messagePayload = payload
        request.tmpID = temporaryID
        request.forceRcs = options.forceRCS
        if let simPayload = options.simPayload {
            request.simpayload = simPayload
        }
        if let replyID = options.replyToMessageID {
            var reply = Client_ReplyPayload()
            reply.messageID = replyID
            request.reply = reply
        }
        return request
    }

    static func textInfo(_ text: String) -> Conversations_MessageInfo {
        var info = Conversations_MessageInfo()
        var content = Conversations_MessageContent()
        content.content = text
        info.messageContent = content
        return info
    }
}

/// A durable, conversation-ID-independent identity suitable for local indexing.
public struct GMStableConversationIdentity: Sendable, Equatable {
    public let stableID: String
    public let rcsGroupID: String
    public let rcsConferenceURI: String
    public let participantHash: String
    public let participantCount: Int

    public static func make(
        conversation: Conversations_Conversation,
        selfNumbers: Set<String> = []
    ) -> GMStableConversationIdentity {
        let nested = conversation.someKindOfGroupID.nestedID
        let normalizedSelf = Set(selfNumbers.map(normalizeIdentifier))
        var all = Set<String>()
        var others = Set<String>()

        for participant in conversation.participants {
            let identifier = normalizeIdentifier(participant.id.number)
            guard !identifier.isEmpty, identifier != "unknown_sender!" else { continue }
            all.insert(identifier)
            if !participant.isMe && !normalizedSelf.contains(identifier) {
                others.insert(identifier)
            }
        }
        if others.isEmpty { others = all }

        let joined = others.sorted().joined(separator: "\n")
        let hash = joined.isEmpty ? "" : SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
        let stableID: String
        if !nested.id.isEmpty {
            stableID = "rcs:\(nested.id)"
        } else if others.count == 1 {
            stableID = "dm:\(hash)"
        } else if others.count > 1 {
            stableID = "ph:\(hash)"
        } else {
            stableID = ""
        }

        return GMStableConversationIdentity(
            stableID: stableID,
            rcsGroupID: nested.id,
            rcsConferenceURI: nested.conferenceUri,
            participantHash: hash,
            participantCount: others.count
        )
    }

    private static func normalizeIdentifier(_ value: String) -> String {
        let lowercased = value.lowercased()
        if lowercased.contains("@") || lowercased.rangeOfCharacter(from: .letters) != nil {
            return lowercased
        }
        let hasLeadingPlus = lowercased.hasPrefix("+")
        let digits = lowercased.filter(\.isNumber)
        return hasLeadingPlus ? "+\(digits)" : digits
    }
}

public extension Conversations_MessageStatusType {
    var isSuccessfullySent: Bool {
        self == .outgoingDelivered || self == .outgoingComplete || self == .outgoingDisplayed
    }

    var sendFailureDescription: String? {
        switch self {
        case .outgoingFailedTooLarge: return "Message is too large"
        case .outgoingFailedRecipientLostRcs: return "Recipient lost RCS support"
        case .outgoingFailedRecipientLostEncryption: return "Recipient lost encryption support"
        case .outgoingFailedRecipientDidNotDecrypt,
             .outgoingFailedRecipientDidNotDecryptNoMoreRetry:
            return "Recipient failed to decrypt the message"
        case .outgoingFailedGeneric: return "Generic carrier error; check Google Messages and try again"
        case .outgoingFailedNoRetryNoFallback: return "Message failed with no fallback available"
        case .outgoingFailedEmergencyNumber: return "Emergency number messages are not supported"
        case .outgoingCanceled: return "Message was canceled"
        case .outgoingFailedRecipientNegativeDelivery: return "Recipient reported negative delivery"
        case .outgoingRestricted: return "Message sending is restricted"
        case .outgoingFailedToEncrypt: return "Message could not be encrypted"
        default: return nil
        }
    }
}

/// Describes how an incoming attachment can currently be obtained.
public enum GMIncomingMediaSource: Sendable, Equatable {
    case inline(Data)
    case full(mediaID: String, decryptionKey: Data)
    case thumbnail(mediaID: String, decryptionKey: Data, needsFullSizeRequest: Bool)
    case unavailable
}

public extension Conversations_MediaContent {
    var incomingSource: GMIncomingMediaSource {
        if !mediaData.isEmpty { return .inline(mediaData) }
        if !mediaID.isEmpty { return .full(mediaID: mediaID, decryptionKey: decryptionKey) }
        if !thumbnailMediaID.isEmpty {
            return .thumbnail(
                mediaID: thumbnailMediaID,
                decryptionKey: thumbnailDecryptionKey,
                needsFullSizeRequest: true
            )
        }
        return .unavailable
    }
}
