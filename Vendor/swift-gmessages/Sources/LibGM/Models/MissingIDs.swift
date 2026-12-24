import Foundation
import GMProto
@preconcurrency import SwiftProtobuf

extension SwiftProtobuf.Message {
    /// Some phones leave the usual ID fields empty and send the IDs only in a second place.
    func fillingMissingIDs() -> Self {
        func same(_ message: any SwiftProtobuf.Message) -> Self { message as? Self ?? self }

        switch self as any SwiftProtobuf.Message {
        case var message as Events_UpdateEvents:
            switch message.event {
            case .conversationEvent(var event):
                for index in event.data.indices { event.data[index].fillMissingIDs() }
                message.event = .conversationEvent(event)
            case .messageEvent(var event):
                for index in event.data.indices { event.data[index].fillMissingIDs() }
                message.event = .messageEvent(event)
            default:
                break
            }
            return same(message)
        case var message as Client_ListConversationsResponse:
            for index in message.conversations.indices { message.conversations[index].fillMissingIDs() }
            return same(message)
        case var message as Client_ListMessagesResponse:
            for index in message.messages.indices { message.messages[index].fillMissingIDs() }
            return same(message)
        case var message as Client_GetConversationResponse:
            if message.hasConversation { message.conversation.fillMissingIDs() }
            return same(message)
        case var message as Client_GetOrCreateConversationResponse:
            if message.hasConversation { message.conversation.fillMissingIDs() }
            return same(message)
        default:
            return self
        }
    }
}

extension Conversations_Conversation {
    mutating func fillMissingIDs() {
        if conversationID.isEmpty, hasSomeKindOfGroupID {
            conversationID = someKindOfGroupID.conversationID
        }
        if latestMessageID.isEmpty, hasLatestMessageAnoherID {
            latestMessageID = latestMessageAnoherID.messageID
        }
    }
}

extension Conversations_Message {
    mutating func fillMissingIDs() {
        if messageID.isEmpty, hasAnotherMessageID {
            messageID = anotherMessageID.messageID
        }
        if conversationID.isEmpty, hasSomeKindOfGroupID {
            conversationID = someKindOfGroupID.conversationID
        }
    }
}
