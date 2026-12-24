import CryptoKit
import Foundation
import GMProto
import LibGM
import LinkPresentation
import UniformTypeIdentifiers

// Attachments and link previews.
extension GMAppModel {
    // MARK: - Attachments

    /// Ensure the attachment bytes exist on disk and return a local file URL.
    ///
    /// Prefer using `preferThumbnail=true` for inline display to avoid pulling full-res media eagerly.
    func ensureAttachmentFileURL(
        _ media: Conversations_MediaContent,
        preferThumbnail: Bool
    ) async throws -> URL {
        guard let client else {
            throw NSError(domain: "SwiftGMessages", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not connected"])
        }

        // Media can arrive in multiple shapes:
        // - Full attachment: mediaID + decryptionKey
        // - Thumbnail only: thumbnailMediaID + thumbnailDecryptionKey
        // - Inline media: mediaData is already embedded (no download step)
        let fullID = media.mediaID
        let thumbID = media.thumbnailMediaID
        let fullKey = media.decryptionKey
        let thumbKey = media.thumbnailDecryptionKey
        let inlineBytes = media.mediaData

        var mimeType = media.mimeType
        if mimeType.isEmpty {
            let ext = MediaTypes.extensionFor(format: media.format)
            mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }

        // Inline is always best if present (no network).
        if !inlineBytes.isEmpty {
            let digest = await Task.detached(priority: .userInitiated) {
                let d = SHA256.hash(data: inlineBytes)
                return d.map { String(format: "%02x", $0) }.joined()
            }.value
            let cacheKey = "inline:\(digest)"

            if let cached = await cache.cachedMediaURL(mediaID: cacheKey) {
                return cached
            }

            let url = await cache.storeMedia(
                data: inlineBytes,
                mediaID: cacheKey,
                mimeType: mimeType,
                suggestedName: media.mediaName.isEmpty ? nil : media.mediaName
            ) ?? makeTempMediaURL(mimeType: mimeType)

            if !FileManager.default.fileExists(atPath: url.path) {
                try inlineBytes.write(to: url, options: .atomic)
            }
            return url
        }

        enum RemoteChoice {
            case full
            case thumbnail

            var label: String { self == .full ? "full" : "thumb" }
        }

        let order: [RemoteChoice] = preferThumbnail ? [.thumbnail, .full] : [.full, .thumbnail]
        for choice in order {
            switch choice {
            case .full:
                if !fullID.isEmpty, !fullKey.isEmpty {
                    if let cached = await cache.cachedMediaURL(mediaID: fullID) {
                        return cached
                    }
                    GMLog.info(.media, "Downloading media kind=full id=\(shortID(fullID)) mime=\(mimeType) keyLen=\(fullKey.count)")
                    let data = try await client.downloadMedia(mediaID: fullID, decryptionKey: fullKey)
                    GMLog.info(.media, "Downloaded media kind=full id=\(shortID(fullID)) bytes=\(data.count)")

                    let url = await cache.storeMedia(
                        data: data,
                        mediaID: fullID,
                        mimeType: mimeType,
                        suggestedName: media.mediaName.isEmpty ? nil : media.mediaName
                    ) ?? makeTempMediaURL(mimeType: mimeType)

                    if !FileManager.default.fileExists(atPath: url.path) {
                        try data.write(to: url, options: .atomic)
                    }
                    return url
                }
            case .thumbnail:
                if !thumbID.isEmpty, !thumbKey.isEmpty {
                    if let cached = await cache.cachedMediaURL(mediaID: thumbID) {
                        return cached
                    }
                    GMLog.info(.media, "Downloading media kind=thumb id=\(shortID(thumbID)) mime=\(mimeType) keyLen=\(thumbKey.count)")
                    let data = try await client.downloadMedia(mediaID: thumbID, decryptionKey: thumbKey)
                    GMLog.info(.media, "Downloaded media kind=thumb id=\(shortID(thumbID)) bytes=\(data.count)")

                    let url = await cache.storeMedia(
                        data: data,
                        mediaID: thumbID,
                        mimeType: mimeType,
                        suggestedName: media.mediaName.isEmpty ? nil : media.mediaName
                    ) ?? makeTempMediaURL(mimeType: mimeType)

                    if !FileManager.default.fileExists(atPath: url.path) {
                        try data.write(to: url, options: .atomic)
                    }
                    return url
                }
            }
        }

        throw NSError(
            domain: "SwiftGMessages",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Attachment isn't available to download yet. Open Google Messages on your phone and download it there first, then try again."]
        )
    }

    /// A copy of the full attachment under its own name, for viewing and sharing.
    func previewFileURL(for media: Conversations_MediaContent) async throws -> URL {
        let source = try await ensureAttachmentFileURL(media, preferThumbnail: false)
        let name = media.mediaName.split(whereSeparator: { "/\\:".contains($0) }).last.map(String.init) ?? ""
        var fileName = name.isEmpty || name.hasPrefix(".") ? "Attachment" : name
        if URL(fileURLWithPath: fileName).pathExtension.isEmpty { fileName += "." + source.pathExtension }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Previews", isDirectory: true)
            .appendingPathComponent(source.deletingPathExtension().lastPathComponent, isDirectory: true)
        let copy = folder.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: copy.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: copy)
        }
        return copy
    }

    // MARK: - Link previews

    func linkMetadata(for url: URL) async -> LPLinkMetadata? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }

        let key = url.absoluteString
        if let cached = linkMetadataMemory[key] {
            return cached
        }
        if let task = linkMetadataTasks[key] {
            return await task.value
        }

        let task = Task<LPLinkMetadata?, Never> { [weak self] in
            guard let self else { return nil }

            if let data = await self.cache.loadLinkMetadataData(urlString: key),
               let metadata = try? NSKeyedUnarchiver.unarchivedObject(ofClass: LPLinkMetadata.self, from: data)
            {
                return metadata
            }

            let metadata = await self.fetchLinkMetadataFromNetwork(url)
            if let metadata,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: metadata, requiringSecureCoding: true)
            {
                await self.cache.saveLinkMetadataData(urlString: key, data: data)
            }
            return metadata
        }

        linkMetadataTasks[key] = task
        let metadata = await task.value
        linkMetadataTasks[key] = nil

        if let metadata {
            linkMetadataMemory[key] = metadata
        }
        return metadata
    }

    func prefetchLinkPreviews() {
        // Fetching a link tells its sender that this number is in use, so not for spam.
        guard conversationFolder != .spam, isAppActive else { return }
        guard UserDefaults.standard.bool(forKey: GMPreferences.linkPreviewsEnabled) else { return }
        guard UserDefaults.standard.bool(forKey: GMPreferences.autoLoadLinkPreviews) else { return }

        // Prefetch a small number of recent unique URLs to make previews feel instant.
        var urls: [URL] = []
        for message in messages.suffix(25).reversed() {
            for url in extractURLs(from: message.plainText ?? "")
                where urls.count < 8 && !urls.contains(url) && linkMetadataMemory[url.absoluteString] == nil
            {
                urls.append(url)
            }
        }

        guard !urls.isEmpty else { return }

        linkPrefetchTask?.cancel()
        linkPrefetchTask = Task { [weak self] in
            guard let self else { return }
            for url in urls {
                guard !Task.isCancelled else { break }
                _ = await self.linkMetadata(for: url)
                // Space out fetches a bit to avoid bursts.
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }
    }

    private func fetchLinkMetadataFromNetwork(_ url: URL) async -> LPLinkMetadata? {
        let provider = LPMetadataProvider()
        provider.shouldFetchSubresources = true
        provider.timeout = 15

        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { cont in
                provider.startFetchingMetadata(for: url) { metadata, error in
                    if let error {
                        GMLog.debug(.network, "Link preview fetch failed err=\(error.localizedDescription)")
                    }
                    cont.resume(returning: metadata)
                }
            }
        }, onCancel: {
            provider.cancel()
        })
    }

    private static let urlDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    private func extractURLs(from text: String) -> [URL] {
        guard let detector = Self.urlDetector else { return [] }
        let ns = text as NSString
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        return matches.compactMap(\.url).filter { url in
            let scheme = url.scheme?.lowercased()
            return scheme == "http" || scheme == "https"
        }
    }
}

private func makeTempMediaURL(mimeType: String) -> URL {
    let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension
    let safeExt = (ext?.isEmpty == false) ? ext! : "bin"
    return FileManager.default.temporaryDirectory
        .appendingPathComponent("gm-\(UUID().uuidString)")
        .appendingPathExtension(safeExt)
}
