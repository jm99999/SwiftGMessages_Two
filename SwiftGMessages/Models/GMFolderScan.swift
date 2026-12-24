import Foundation
import GMProto

/// How far the app has got with fetching a whole folder. That takes the phone a minute or more, so it
/// goes on where it was after the app has been closed.
nonisolated struct GMFolderScan: Codable, Equatable, Sendable {
    /// Where the next page starts.
    var cursorID: String
    var cursorTimestamp: Int64
    /// The conversations that are known to be in the folder.
    var found: Set<String>
    /// The time of the last message in the folder when the scan started.
    let newestTimestamp: Int64
    let startedAt: Date

    init(newestPage page: Client_ListConversationsResponse) {
        cursorID = page.cursor.lastItemID
        cursorTimestamp = page.cursor.lastItemTimestamp
        found = Set(page.conversations.map(\.conversationID))
        newestTimestamp = page.conversations.map(\.lastMessageTimestamp).max() ?? 0
        startedAt = Date()
    }

    var cursor: Client_Cursor {
        var cursor = Client_Cursor()
        cursor.lastItemID = cursorID
        cursor.lastItemTimestamp = cursorTimestamp
        return cursor
    }

    /// Too much may have changed on the phone after a day.
    var isUsable: Bool { abs(startedAt.timeIntervalSinceNow) < 24 * 3600 }

    static func load() -> GMFolderScan? {
        guard let data = UserDefaults.standard.data(forKey: GMPreferences.inboxScan),
              let scan = try? JSONDecoder().decode(GMFolderScan.self, from: data)
        else { return nil }
        return scan
    }

    static func save(_ scan: GMFolderScan?) {
        UserDefaults.standard.set(scan.flatMap { try? JSONEncoder().encode($0) }, forKey: GMPreferences.inboxScan)
    }
}
