import Foundation

#if os(iOS)
import UIKit
#endif

/// Extra running time after the app leaves the screen, which iOS grants for about 30 seconds.
/// Does nothing on other platforms, where apps aren't suspended.
@MainActor
final class GMBackgroundTime {
    #if os(iOS)
    private var identifier = UIBackgroundTaskIdentifier.invalid

    var isActive: Bool { identifier != .invalid }
    var secondsRemaining: TimeInterval { UIApplication.shared.backgroundTimeRemaining }

    func begin(name: String, onExpiration: @escaping @MainActor () -> Void = {}) {
        guard !isActive else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            // Called on the main thread. The app is terminated if the time isn't given back here.
            MainActor.assumeIsolated {
                onExpiration()
                self?.end()
            }
        }
    }

    func end() {
        guard isActive else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
    #else
    let isActive = false
    let secondsRemaining: TimeInterval = 0

    func begin(name: String, onExpiration: @escaping @MainActor () -> Void = {}) {}
    func end() {}
    #endif
}
