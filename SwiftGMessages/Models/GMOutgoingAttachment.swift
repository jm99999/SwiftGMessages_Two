import Foundation
import UniformTypeIdentifiers

/// A file the user has picked, held in memory so it can still be sent, or sent again, after the
/// original stops being readable.
nonisolated struct GMOutgoingAttachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    let data: Data
    let fileName: String
    let mimeType: String

    init(data: Data, fileName: String, mimeType: String) {
        self.data = data
        self.fileName = fileName
        self.mimeType = mimeType
    }

    /// Names a picked photo or video. The data is checked because Photos can convert the item to a
    /// more compatible format than the one it advertises.
    init(photoData data: Data, advertisedType: UTType?) {
        let type: UTType = if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            .jpeg
        } else if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            .png
        } else {
            advertisedType ?? .data
        }
        self.init(
            data: data,
            fileName: "attachment.\(type.preferredFilenameExtension ?? "bin")",
            mimeType: type.preferredMIMEType ?? "application/octet-stream"
        )
    }

    /// Reads a file off the main actor. Files chosen in the Files app are outside the sandbox and
    /// can only be read between the start and stop calls.
    static func load(from url: URL) async throws -> GMOutgoingAttachment {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return GMOutgoingAttachment(
                data: try Data(contentsOf: url),
                fileName: url.lastPathComponent,
                mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            )
        }.value
    }
}
