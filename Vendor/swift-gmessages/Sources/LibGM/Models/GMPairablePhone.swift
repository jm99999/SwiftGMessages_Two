import Foundation

/// A phone on the Google account that this device can be paired with.
///
/// Google doesn't say what the phone is called or which model it is.
public struct GMPairablePhone: Identifiable, Equatable, Sendable {
    public let id: String
    /// When Google last heard from Google Messages on it, if known.
    public let lastActive: Date?

    public init(id: String, lastActive: Date?) {
        self.id = id
        self.lastActive = lastActive
    }
}
