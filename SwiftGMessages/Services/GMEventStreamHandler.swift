import Foundation
import LibGM

/// Bridges LibGM's push-style callbacks into one ordered stream for the app model to read.
nonisolated final class GMEventStreamHandler: GMEventHandler {
    enum Item: Sendable {
        case event(GMEvent)
        case marker(CheckedContinuation<Void, Never>)
    }

    /// Can only be read once. Events that arrive before anyone reads it are kept.
    let items: AsyncStream<Item>
    private let continuation: AsyncStream<Item>.Continuation

    init() {
        (items, continuation) = AsyncStream.makeStream(of: Item.self)
    }

    deinit {
        continuation.finish()
    }

    func handleEvent(_ event: GMEvent) async {
        continuation.yield(.event(event))
    }

    /// Returns once the reader has handled everything received so far.
    func waitUntilHandled() async {
        await withCheckedContinuation { marker in
            if case .terminated = continuation.yield(.marker(marker)) {
                marker.resume()
            }
        }
    }
}
