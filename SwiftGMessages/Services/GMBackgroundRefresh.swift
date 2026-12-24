#if os(iOS)
import BackgroundTasks
import Foundation

/// Asks iOS to wake the app now and then to check for messages.
///
/// iOS decides when: usually somewhere between every 15 minutes and every few hours, depending on how
/// often the app is used and on the battery. So this is for catching up, not for instant alerts.
/// Closing the app from the app switcher stops the wake-ups until it is opened again.
enum GMBackgroundRefresh {
    // Both must be listed in Info.plist under BGTaskSchedulerPermittedIdentifiers. They aren't tied to
    // the bundle ID, so they keep working when the .ipa is signed with a different one.

    /// Short checks during the day.
    static let refreshIdentifier = "com.swiftgmessages.refresh"
    /// Extra checks, which iOS mostly runs while the device isn't being used.
    static let processingIdentifier = "com.swiftgmessages.sync"

    /// iOS gives a refresh about 30 seconds. Stopping by ourselves leaves time to save.
    private static let timeLimit: UInt64 = 24

    /// Must be called before the app finishes launching.
    static func register(model: GMAppModel) {
        for identifier in [refreshIdentifier, processingIdentifier] {
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                MainActor.assumeIsolated { handle(task, model: model) }
            }
            if !registered { GMLog.error(.app, "Couldn't register background task \(identifier)") }
        }
    }

    /// Asks for the next wake-ups, or cancels them if background refresh is turned off.
    static func schedule() {
        guard UserDefaults.standard.bool(forKey: GMPreferences.backgroundRefreshEnabled) else {
            BGTaskScheduler.shared.cancelAllTaskRequests()
            return
        }
        let refresh = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        let processing = BGProcessingTaskRequest(identifier: processingIdentifier)
        processing.requiresNetworkConnectivity = true
        processing.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        for request in [refresh, processing] {
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                GMLog.warn(.app, "Couldn't schedule \(request.identifier): \(error.localizedDescription)")
            }
        }
    }

    private static func handle(_ task: BGTask, model: GMAppModel) {
        // Ask for the next one first, in case this one doesn't get to finish.
        schedule()

        let trigger: GMBackgroundSyncRecord.Trigger = task is BGAppRefreshTask ? .refresh : .processing
        let sync = Task { await model.performBackgroundRefresh(trigger: trigger) }
        let limit = Task {
            try await Task.sleep(nanoseconds: timeLimit * 1_000_000_000)
            sync.cancel()
        }
        let completion = GMTaskCompletion(task)
        task.expirationHandler = { @Sendable in
            // iOS wants the time back now, and stops waking apps that don't return it.
            sync.cancel()
            completion.finish(success: false)
        }
        Task {
            let success = await sync.value
            limit.cancel()
            completion.finish(success: success)
        }
    }
}

/// Reports a task as completed exactly once, from whichever place gets there first.
private nonisolated final class GMTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var task: BGTask?

    init(_ task: BGTask) {
        self.task = task
    }

    func finish(success: Bool) {
        lock.lock()
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.setTaskCompleted(success: success)
    }
}
#endif
