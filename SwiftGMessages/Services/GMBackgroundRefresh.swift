#if os(iOS)
import Foundation
import BackgroundTasks

/// Uses iOS Background App Refresh (`BGAppRefreshTask`) to opportunistically fetch new messages and
/// post local notifications while the app is suspended. iOS decides when these run — typically every
/// few minutes to a few hours, throttled by how the app is used — so this is catch-up, not real-time.
enum GMBackgroundRefresh {
    /// Must be listed in Info.plist under BGTaskSchedulerPermittedIdentifiers. Not tied to the bundle
    /// ID, so it survives re-signing the .ipa with a different identifier.
    static let taskIdentifier = "com.swiftgmessages.refresh"

    /// Register the task handler. Must be called during launch (before the app finishes launching).
    static func register(model: GMAppModel) {
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refreshTask, model: model)
        }
        GMLog.info(.app, "Background refresh registration ok=\(ok)")
    }

    /// Ask iOS to schedule the next refresh (no sooner than ~15 minutes from now).
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            GMLog.info(.app, "Background refresh scheduled")
        } catch {
            GMLog.warn(.app, "Background refresh scheduling failed: \(error.localizedDescription)")
        }
    }

    private static func handle(_ task: BGAppRefreshTask, model: GMAppModel) {
        // Always schedule the next one so the chain continues.
        schedule()

        let work = Task { @MainActor in
            await model.performBackgroundRefresh()
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
        }
    }
}
#endif
