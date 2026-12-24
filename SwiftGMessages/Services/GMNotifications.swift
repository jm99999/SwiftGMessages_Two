import Foundation
import UserNotifications

/// Handles notifications while the app is running, and taps on them.
@MainActor
final class GMNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = GMNotificationDelegate()

    /// Called with the conversation ID when a message notification is tapped.
    var onOpenConversation: ((String) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // The app model has already decided this one should be shown.
        var opts: UNNotificationPresentationOptions = [.banner, .list]
        if notification.request.content.sound != nil {
            opts.insert(.sound)
        }
        return opts
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let conversationID = response.notification.request.content.threadIdentifier
        guard !conversationID.isEmpty else { return }
        onOpenConversation?(conversationID)
    }
}

nonisolated struct GMMessageNotification: Equatable, Sendable {
    var messageID: String
    var conversationID: String
    var title: String
    var subtitle: String?
    var body: String
    var playSound: Bool
}

enum GMNotifications {
    static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Asks for permission if the user hasn't been asked yet. Only call this with the app on screen.
    @discardableResult
    static func requestAuthorizationIfNeeded() async -> Bool {
        switch await authorizationStatus() {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            let granted = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .badge, .sound])
            return granted ?? false
        default:
            return false
        }
    }

    static func post(_ notification: GMMessageNotification) async {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = notification.body
        content.categoryIdentifier = "gm.message.incoming"
        content.threadIdentifier = notification.conversationID
        content.interruptionLevel = .active
        content.relevanceScore = 1.0
        if notification.playSound {
            content.sound = .default
        }
        // Without permission this fails, and there's nothing more to do.
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: notification.messageID, content: content, trigger: nil)
        )
    }

    /// Takes a conversation's notifications off the lock screen once it has been opened.
    static func removeDelivered(conversationID: String) async {
        let center = UNUserNotificationCenter.current()
        let identifiers = await center.deliveredNotifications()
            .filter { $0.request.content.threadIdentifier == conversationID }
            .map(\.request.identifier)
        if !identifiers.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    static func removeAllDelivered() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}
