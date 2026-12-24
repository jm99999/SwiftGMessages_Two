import Foundation
import os

nonisolated enum GMLogCategory: String {
    case app
    case events
    case cache
    case media
    case dates
    case network
}

nonisolated enum GMLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "SwiftGMessages"

    private static func logger(_ category: GMLogCategory) -> Logger {
        Logger(subsystem: subsystem, category: category.rawValue)
    }

    private static func stamp() -> String {
        // Keep this cheap and thread-safe (DateFormatter is not thread-safe).
        let t = Date().timeIntervalSince1970
        return String(format: "%.3f", t)
    }

    // MARK: - In-memory ring buffer (for the opt-in debug log server)

    private static let bufferLock = NSLock()
    // Both are only used with the lock held.
    private nonisolated(unsafe) static var buffer: [(seq: UInt64, line: String)] = []
    private nonisolated(unsafe) static var nextSeq: UInt64 = 1
    private static let bufferCapacity = 3000

    private static func record(_ level: String, _ category: GMLogCategory, _ message: String) {
        let line = "[\(stamp())] [\(category.rawValue)] \(level): \(message)"
        bufferLock.lock()
        buffer.append((nextSeq, line))
        nextSeq &+= 1
        if buffer.count > bufferCapacity {
            buffer.removeFirst(buffer.count - bufferCapacity)
        }
        bufferLock.unlock()
    }

    /// Returns buffered lines with sequence greater than `since`, and the latest sequence.
    static func linesSince(_ since: UInt64) -> (lines: [String], lastSeq: UInt64) {
        bufferLock.lock(); defer { bufferLock.unlock() }
        let newer = buffer.filter { $0.seq > since }
        return (newer.map { $0.line }, buffer.last?.seq ?? since)
    }

    static func debug(_ category: GMLogCategory, _ message: String) {
        logger(category).debug("\(message, privacy: .public)")
        record("DEBUG", category, message)
        #if DEBUG
        print("[\(stamp())] [\(category.rawValue)] DEBUG: \(message)")
        #endif
    }

    static func info(_ category: GMLogCategory, _ message: String) {
        logger(category).info("\(message, privacy: .public)")
        record("INFO", category, message)
        #if DEBUG
        print("[\(stamp())] [\(category.rawValue)] INFO: \(message)")
        #endif
    }

    static func warn(_ category: GMLogCategory, _ message: String) {
        logger(category).warning("\(message, privacy: .public)")
        record("WARN", category, message)
        #if DEBUG
        print("[\(stamp())] [\(category.rawValue)] WARN: \(message)")
        #endif
    }

    static func error(_ category: GMLogCategory, _ message: String) {
        logger(category).error("\(message, privacy: .public)")
        record("ERROR", category, message)
        #if DEBUG
        print("[\(stamp())] [\(category.rawValue)] ERROR: \(message)")
        #endif
    }
}
