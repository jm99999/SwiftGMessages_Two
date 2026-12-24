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

    // MARK: - Recent lines (for the log export and the debug log server)

    private static let bufferLock = NSLock()
    // These are only used with the lock held.
    private nonisolated(unsafe) static var buffer: [(seq: UInt64, line: String)] = []
    private nonisolated(unsafe) static var nextSeq: UInt64 = 1
    private nonisolated(unsafe) static var fileURL: URL?
    private nonisolated(unsafe) static var isSaveScheduled = false
    private static let bufferCapacity = 3000
    private static let saveQueue = DispatchQueue(label: "gm.log.save", qos: .utility)

    private static func record(_ level: String, _ category: GMLogCategory, _ message: String) {
        let line = "[\(stamp())] [\(category.rawValue)] \(level): \(message)"
        bufferLock.lock()
        buffer.append((nextSeq, line))
        nextSeq &+= 1
        if buffer.count > bufferCapacity {
            buffer.removeFirst(buffer.count - bufferCapacity)
        }
        let shouldSchedule = fileURL != nil && !isSaveScheduled
        if shouldSchedule { isSaveScheduled = true }
        bufferLock.unlock()
        if shouldSchedule {
            saveQueue.asyncAfter(deadline: .now() + 5) { writeFile() }
        }
    }

    /// Keeps the recent lines in a file, starting with those from the previous runs, so they survive
    /// iOS closing the app. Call it before anything is logged.
    static func keepOnDisk(at url: URL) {
        let saved = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let earlier = saved.split(separator: "\n").map(String.init)
        bufferLock.lock()
        let lines = (earlier + ["[\(stamp())] ---- app started ----"] + buffer.map(\.line)).suffix(bufferCapacity)
        buffer = zip(UInt64(1)..., lines).map { (seq: $0, line: $1) }
        nextSeq = UInt64(lines.count) + 1
        fileURL = url
        bufferLock.unlock()
    }

    /// Writes the file now, because iOS may be about to suspend the app.
    static func saveNow() {
        saveQueue.sync { writeFile() }
    }

    /// Runs on `saveQueue`.
    private static func writeFile() {
        bufferLock.lock()
        isSaveScheduled = false
        let url = fileURL
        let lines = buffer.map(\.line)
        bufferLock.unlock()
        guard let url else { return }
        #if os(iOS)
        // Background checks also run while the iPad is locked.
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: options)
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
