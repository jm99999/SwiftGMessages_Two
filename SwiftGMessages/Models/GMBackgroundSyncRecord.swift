import Foundation

/// What happened in one background sync. A few are kept so Settings can show how often iOS lets the
/// app run.
nonisolated struct GMBackgroundSyncRecord: Codable, Equatable, Identifiable, Sendable {
    enum Trigger: String, Codable, Sendable {
        case refresh
        case processing
        case manual
    }

    var startedAt: Date
    var trigger: Trigger
    var seconds: Double
    var notificationCount: Int
    /// Nil if it worked.
    var problem: String?

    var id: Date { startedAt }

    static func loadHistory() -> [GMBackgroundSyncRecord] {
        guard let data = UserDefaults.standard.data(forKey: GMPreferences.backgroundSyncHistory) else { return [] }
        return (try? JSONDecoder().decode([GMBackgroundSyncRecord].self, from: data)) ?? []
    }

    static func saveHistory(_ history: [GMBackgroundSyncRecord]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(history), forKey: GMPreferences.backgroundSyncHistory)
    }
}
