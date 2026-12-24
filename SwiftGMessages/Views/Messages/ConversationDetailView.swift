import Foundation
import GMProto
import LinkPresentation
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AVFoundation)
import AVFoundation
#endif

#if canImport(GameController)
import GameController
#endif

#if os(macOS)
import AppKit
private typealias PlatformImage = NSImage
#else
import UIKit
private typealias PlatformImage = UIImage
#endif

struct ConversationDetailView: View {
    @EnvironmentObject private var model: GMAppModel

    var body: some View {
        if let conversationID = model.selectedConversationID {
            // A fresh view per conversation, so a draft, recording, picked file or scroll position
            // can never carry over to someone else's thread.
            ConversationThreadView(conversationID: conversationID)
                .id(conversationID)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(.secondary)

                Text("Select a conversation")
                    .font(.headline)

                Text("Choose a conversation from the list or start a new message.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct ConversationThreadView: View {
    @EnvironmentObject private var model: GMAppModel
    let conversationID: String

    private let bottomAnchorID = "gm-conversation-bottom-anchor"

    private var messageSpacing: CGFloat {
        #if os(iOS)
        5
        #else
        12
        #endif
    }

    private var transcriptHorizontalPadding: CGFloat {
        #if os(iOS)
        10
        #else
        14
        #endif
    }

    @State private var isPickingFile = false
    @State private var isPickingPhoto = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var attachment: GMOutgoingAttachment?
    @State private var isLoadingAttachment = false
    @State private var isNearBottom = true
    @State private var isLoadingOlder = false
    @State private var isRecordingVoice = false
    @State private var voiceRecordingFileURL: URL?
    #if canImport(AVFoundation)
    @State private var voiceRecorder: AVAudioRecorder?
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if model.isSyncingAllMessages, !model.syncProgressText.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(model.syncProgressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
            }

            transcript
        }
        .background(IMStyle.chatBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComposerBar(
                initialText: model.draft(for: conversationID),
                attachment: $attachment,
                isLoadingAttachment: isLoadingAttachment,
                isRecordingVoice: isRecordingVoice,
                sims: model.sims,
                selectedSIM: model.outgoingSIM(forConversation: conversationID),
                canChooseSIM: model.canChooseSIM(forConversation: conversationID),
                onChooseSIM: { model.chooseSIM($0, forConversation: conversationID) },
                onTextChange: { text in
                    model.setDraft(text, for: conversationID)
                    Task { await model.userDraftTextDidChange(text, conversationID: conversationID) }
                },
                onPickPhoto: { isPickingPhoto = true },
                onPickFile: { isPickingFile = true },
                onSend: send,
                onVoiceAction: { Task { await toggleVoiceRecording() } }
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .navigationTitle(conversationTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onDisappear {
            Task { await stopVoiceRecording(send: false) }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section("Conversation") {
                        Button {
                            Task { await model.refreshOpenConversation() }
                        } label: {
                            Label("Refresh messages and participants", systemImage: "arrow.clockwise")
                        }

                        Button {
                            Task { await model.syncAllMessagesForSelected() }
                        } label: {
                            Label("Sync entire conversation history", systemImage: "arrow.down.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("Chat Actions")
                }
            }
        }
        .photosPicker(
            isPresented: $isPickingPhoto,
            selection: $pickedPhoto,
            matching: .any(of: [.images, .videos]),
            // Android phones can't generally show HEIC; this asks Photos for JPEG and H.264.
            preferredItemEncoding: .compatible
        )
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            loadAttachment {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                return GMOutgoingAttachment(photoData: data, advertisedType: item.supportedContentTypes.first)
            }
        }
        .fileImporter(
            isPresented: $isPickingFile,
            allowedContentTypes: [.image, .movie, .audio, .pdf, .text, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                loadAttachment { try await GMOutgoingAttachment.load(from: url) }
            case .failure(let error):
                model.errorMessage = "File import failed: \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder
    private var transcript: some View {
        if model.messages.isEmpty, model.messagesLoadFailed {
            ContentUnavailableView {
                Label("Couldn't Load Messages", systemImage: "exclamationmark.bubble")
            } description: {
                Text("Your phone didn't answer. Check that it's on and online.")
            } actions: {
                Button("Try Again") { Task { await model.refreshOpenConversation() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.messages.isEmpty, model.isLoadingMessages {
            ProgressView("Loading messages...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            messageList
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: messageSpacing) {
                    if model.hasOlderMessages {
                        Button {
                            loadOlder(proxy: proxy)
                        } label: {
                            if isLoadingOlder {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Load Earlier Messages", systemImage: "arrow.up")
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(isLoadingOlder)
                    }

                    let messages = model.messages
                    let headers = Self.dateHeaders(for: messages)
                    let isGroupChat = conversation?.isGroupChat ?? false
                    let lastOutgoingID = messages.last(where: { $0.isFromMe })?.messageID
                    ForEach(messages, id: \.messageID) { msg in
                        VStack(spacing: messageSpacing) {
                            if let header = headers[msg.messageID] {
                                Text(header)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 12)
                                    .padding(.bottom, 4)
                            }
                            if msg.messageStatus.status.isNotice {
                                if let text = msg.plainText {
                                    Text(text)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.vertical, 4)
                                }
                            } else {
                                MessageBubbleRow(
                                    model: model,
                                    message: msg,
                                    isGroupChat: isGroupChat,
                                    isLastOutgoing: msg.messageID == lastOutgoingID
                                )
                            }
                        }
                        .id(msg.messageID)
                    }

                    if let typing = model.typingIndicatorText {
                        HStack {
                            Text(typing)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.top, 4)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(bottomAnchorID)
                }
                .padding(.horizontal, transcriptHorizontalPadding)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - 120
            } action: { _, nearBottom in
                isNearBottom = nearBottom
            }
            .onChange(of: model.messages.last?.messageID) { _, _ in
                // Follow new messages only when already reading the newest ones, or after sending.
                let last = model.messages.last
                let sentByMe = last?.isFromMe ?? false
                guard isNearBottom || sentByMe else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                }
            }
        }
    }

    private var conversation: Conversations_Conversation? {
        model.conversations.first(where: { $0.conversationID == conversationID })
    }

    private var conversationTitle: String {
        guard let conversation, !conversation.name.isEmpty else { return "Conversation" }
        return conversation.name
    }

    /// A heading above the first message of each day, and after any gap of an hour or more.
    private static func dateHeaders(for messages: [Conversations_Message]) -> [String: String] {
        var headers: [String: String] = [:]
        var previous: Date?
        let calendar = Calendar.current
        for message in messages {
            let date = gmDate(from: message.timestamp)
            if let previous, date.timeIntervalSince(previous) < 3600, calendar.isDate(previous, inSameDayAs: date) {
                // Same stretch of conversation.
            } else {
                headers[message.messageID] = date.formatted(date: .abbreviated, time: .shortened)
            }
            previous = date
        }
        return headers
    }

    private func loadOlder(proxy: ScrollViewProxy) {
        guard !isLoadingOlder else { return }
        isLoadingOlder = true
        let firstID = model.messages.first?.messageID
        Task {
            await model.loadOlderMessages()
            isLoadingOlder = false
            // Stay on the message that was at the top instead of jumping.
            if let firstID { proxy.scrollTo(firstID, anchor: .top) }
        }
    }

    private func loadAttachment(_ load: @escaping () async throws -> GMOutgoingAttachment) {
        isLoadingAttachment = true
        Task {
            defer { isLoadingAttachment = false }
            do {
                attachment = try await load()
            } catch {
                model.errorMessage = "Couldn't read that file: \(error.localizedDescription)"
            }
        }
    }

    private func send(_ text: String) {
        let outgoing = attachment
        attachment = nil
        model.setDraft("", for: conversationID)
        Task {
            if let outgoing {
                await model.sendMedia(outgoing, caption: text, to: conversationID)
            } else {
                await model.sendMessage(text: text, to: conversationID)
            }
        }
    }

    @MainActor
    private func toggleVoiceRecording() async {
        if isRecordingVoice {
            await stopVoiceRecording(send: true)
        } else {
            await startVoiceRecording()
        }
    }

    @MainActor
    private func startVoiceRecording() async {
        #if canImport(AVFoundation)
        guard await requestMicrophonePermissionIfNeeded() else {
            if model.errorMessage == nil || model.errorMessage?.isEmpty == true {
                model.errorMessage = "Microphone permission was denied."
            }
            return
        }

        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            #endif

            let recordingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("voice-recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
            let fileURL = recordingsDir.appendingPathComponent("voice-\(UUID().uuidString).m4a")

            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]

            let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
            guard recorder.prepareToRecord(), recorder.record() else {
                throw NSError(
                    domain: "SwiftGMessages",
                    code: 6001,
                    userInfo: [NSLocalizedDescriptionKey: "Recorder failed to start."]
                )
            }

            voiceRecorder = recorder
            voiceRecordingFileURL = fileURL
            isRecordingVoice = true
            model.errorMessage = nil
        } catch {
            model.errorMessage = "Failed to start voice recording: \(error.localizedDescription)"
            await stopVoiceRecording(send: false)
        }
        #else
        model.errorMessage = "Voice recording isn't available on this platform."
        #endif
    }

    @MainActor
    private func stopVoiceRecording(send: Bool) async {
        #if canImport(AVFoundation)
        voiceRecorder?.stop()
        voiceRecorder = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        #endif

        isRecordingVoice = false

        guard let fileURL = voiceRecordingFileURL else { return }
        voiceRecordingFileURL = nil

        if !send {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }

        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize > 0 else {
            model.errorMessage = "Voice recording was empty."
            try? FileManager.default.removeItem(at: fileURL)
            return
        }

        do {
            // Loaded into memory first, so the recording can be sent again if the upload fails.
            let recording = try await GMOutgoingAttachment.load(from: fileURL)
            try? FileManager.default.removeItem(at: fileURL)
            await model.sendMedia(recording, caption: nil, to: conversationID)
        } catch {
            model.errorMessage = "Couldn't read the recording: \(error.localizedDescription)"
        }
    }

    @MainActor
    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        #if canImport(AVFoundation)
        #if os(iOS)
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            model.errorMessage = "Missing NSMicrophoneUsageDescription in app configuration."
            return false
        }

        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        #elseif os(macOS)
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            model.errorMessage = "Missing NSMicrophoneUsageDescription in app configuration."
            return false
        }

        return await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
        #else
        return false
        #endif
        #else
        return false
        #endif
    }
}

private struct MessageBubbleRow: View {
    @AppStorage(GMPreferences.linkPreviewsEnabled) private var linkPreviewsEnabled: Bool = true
    @AppStorage(GMPreferences.autoLoadLinkPreviews) private var autoLoadLinkPreviews: Bool = true

    // Held without observing it: a row only depends on its message, and observing the whole model
    // would redraw every visible bubble on each change anywhere in the app.
    let model: GMAppModel
    let message: Conversations_Message
    let isGroupChat: Bool
    let isLastOutgoing: Bool

    @State private var isShowingDetails = false
    @State private var isConfirmingDelete = false

    private var isOutgoing: Bool {
        message.hasSenderParticipant ? message.senderParticipant.isMe : false
    }

    var body: some View {
        let isOutgoing = self.isOutgoing
        let bubbleColor = isOutgoing ? IMStyle.outgoingBubble : IMStyle.incomingBubble
        let textColor: Color = isOutgoing ? .white : .primary
        let alignment: Alignment = isOutgoing ? .trailing : .leading

        HStack(alignment: .bottom, spacing: 10) {
            if isOutgoing { Spacer(minLength: 60) }

            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 4) {
                if isGroupChat, !isOutgoing, let senderName = messageSenderName {
                    Text(senderName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: 520, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 7) {
                    if let text = messageText, !text.isEmpty {
                        Text(linkedAttributedString(text))
                            .foregroundStyle(textColor)
                            .textSelection(.enabled)
                            .tint(isOutgoing ? .white.opacity(0.95) : IMStyle.outgoingBubble)
                    }

                    if linkPreviewsEnabled, let url = firstURL(in: messageText) {
                        InlineLinkPreview(
                            model: model,
                            url: url,
                            isOutgoing: isOutgoing,
                            // Loading a link tells its owner it was seen, so not for spam.
                            autoLoad: autoLoadLinkPreviews && model.conversationFolder != .spam
                        )
                    }

                    ForEach(mediaItems) { item in
                        if item.isImageLike {
                            InlineImageAttachment(model: model, media: item.media, isOutgoing: isOutgoing)
                        } else {
                            AttachmentCard(model: model, media: item.media, isOutgoing: isOutgoing)
                        }
                    }
                }
                .padding(.vertical, 9)
                .padding(.horizontal, 12)
                .background(bubbleColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    if !isOutgoing {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.secondary.opacity(0.12))
                    }
                }
                .frame(maxWidth: 520, alignment: alignment)
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isShowingDetails.toggle()
                    }
                }

                if let failure = failureText {
                    HStack(spacing: 8) {
                        Label(failure, systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        if isOutgoing {
                            Button("Send Again") {
                                Task { await model.retryMessage(message) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: 520, alignment: alignment)
                } else if isLastOutgoing, let status = deliveryStatusText {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: 520, alignment: .trailing)
                }

                if !reactionSummaries.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(reactionSummaries, id: \.key) { r in
                            ReactionCapsule(emoji: r.emoji, count: r.count)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: 520, alignment: alignment)
                }

                if isShowingDetails {
                    Text(timestampText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .padding(.horizontal, 8)
                        .frame(maxWidth: 520, alignment: alignment)
                        .transition(.opacity)
                }
            }

            if !isOutgoing { Spacer(minLength: 60) }
        }
        .contextMenu {
            if let text = messageText, !text.isEmpty {
                Button("Copy Text", systemImage: "doc.on.doc") {
                    copyToClipboard(text)
                }
            }

            if !message.isLocalPlaceholder {
                Menu("React") {
                    ForEach(["👍", "❤️", "😂", "😮", "😢", "😡"], id: \.self) { emoji in
                        Button(emoji) {
                            Task { await model.react(to: message.messageID, emoji: emoji) }
                        }
                    }
                }
            }

            Divider()

            Button("Delete Message", systemImage: "trash", role: .destructive) {
                isConfirmingDelete = true
            }
        }
        .confirmationDialog("Delete this message?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task { await model.deleteMessage(messageID: message.messageID) }
            }
        } message: {
            Text(message.isLocalPlaceholder ? "It hasn't been confirmed as sent." : "It will also be deleted on your phone.")
        }
    }

    private var messageSenderName: String? {
        guard message.hasSenderParticipant else { return nil }
        let p = message.senderParticipant
        if !p.firstName.isEmpty { return p.firstName }
        if !p.fullName.isEmpty { return p.fullName }
        if !p.formattedNumber.isEmpty { return p.formattedNumber }
        if !p.id.number.isEmpty { return p.id.number }
        if !message.participantID.isEmpty { return message.participantID }
        return nil
    }

    private var messageText: String? {
        for info in message.messageInfo {
            if case .messageContent(let content)? = info.data {
                if !content.content.isEmpty { return content.content }
            }
        }
        return nil
    }

    private var timestampText: String {
        gmDate(from: message.timestamp).formatted(date: .abbreviated, time: .shortened)
    }

    private var failureText: String? {
        let status = message.messageStatus
        if status.status.isOutgoingFailure {
            return status.statusText.isEmpty || !message.isLocalPlaceholder ? "Not sent" : status.statusText
        }
        return status.status.isIncomingFailure ? "Your phone couldn't download this message" : nil
    }

    private var deliveryStatusText: String? {
        switch message.messageStatus.status {
        case .outgoingDisplayed:
            return "Read"
        case .outgoingDelivered:
            return "Delivered"
        case .outgoingComplete:
            return "Sent"
        case .outgoingNotDeliveredYet:
            return "Sent, not delivered yet"
        case .outgoingScheduled:
            return "Scheduled"
        case .outgoingSending, .outgoingYetToSend, .outgoingValidating, .outgoingResending, .outgoingAwaitingRetry, .outgoingSendAfterProcessing:
            return "Sending..."
        default:
            return nil
        }
    }

    private var reactionSummaries: [(key: String, emoji: String, count: Int)] {
        var out: [(String, String, Int)] = []
        for (idx, entry) in message.reactions.enumerated() {
            let emoji = entry.data.unicode.isEmpty ? "?" : entry.data.unicode
            let count = max(1, entry.participantIds.count)
            let key = "\(idx)|\(emoji)|\(count)"
            out.append((key, emoji, count))
        }
        return out
    }

    private var mediaItems: [MediaItem] {
        var out: [MediaItem] = []
        out.reserveCapacity(message.messageInfo.count)
        for (idx, info) in message.messageInfo.enumerated() {
            guard case .mediaContent(let media)? = info.data else { continue }

            let id: String
            if info.hasActionMessageID, !info.actionMessageID.isEmpty {
                id = "part:\(info.actionMessageID)"
            } else if !media.mediaID.isEmpty {
                id = "media:\(media.mediaID)"
            } else if !media.thumbnailMediaID.isEmpty {
                id = "thumb:\(media.thumbnailMediaID)"
            } else {
                id = "idx:\(idx)"
            }

            out.append(MediaItem(id: id, media: media))
        }
        return out
    }

    private static let urlDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    private func linkedAttributedString(_ text: String) -> AttributedString {
        guard let detector = Self.urlDetector else { return AttributedString(text) }
        let ms = NSMutableAttributedString(string: text)
        let ns = text as NSString
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        for m in matches {
            guard let url = m.url else { continue }
            let scheme = url.scheme?.lowercased()
            guard scheme == "http" || scheme == "https" else { continue }
            ms.addAttribute(.link, value: url, range: m.range)
        }
        return AttributedString(ms)
    }

    private func firstURL(in text: String?) -> URL? {
        guard let text, !text.isEmpty else { return nil }
        guard let detector = Self.urlDetector else { return nil }
        let ns = text as NSString
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        for m in matches {
            guard let url = m.url else { continue }
            let scheme = url.scheme?.lowercased()
            guard scheme == "http" || scheme == "https" else { continue }
            return url
        }
        return nil
    }
}

private func copyToClipboard(_ s: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
    #else
    UIPasteboard.general.string = s
    #endif
}

private struct MediaItem: Identifiable {
    let id: String
    let media: Conversations_MediaContent

    var isImageLike: Bool {
        let mime = media.mimeType.lowercased()
        if mime.hasPrefix("image/") { return true }
        switch media.format {
        case .imageJpeg, .imageJpg, .imagePng, .imageGif, .imageWbmp, .imageXMsBmp, .imageUnspecified:
            return true
        default:
            return false
        }
    }
}

private struct InlineLinkPreview: View {
    @Environment(\.openURL) private var openURL

    let model: GMAppModel
    let url: URL
    let isOutgoing: Bool
    let autoLoad: Bool

    @State private var metadata: LPLinkMetadata?
    @State private var isLoading = false

    var body: some View {
        Button {
            openURL(url)
        } label: {
            ZStack(alignment: .topLeading) {
                if let metadata {
                    LPLinkViewRepresentable(metadata: metadata)
                        .frame(width: 320, height: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    placeholder
                }
            }
        }
        .buttonStyle(.plain)
        .task(id: taskID) {
            guard autoLoad else { return }
            await load()
        }
        .contextMenu {
            Button("Copy URL") {
                copyToClipboard(url.absoluteString)
            }
            Button("Open in Browser") { openURL(url) }
        }
    }

    private var taskID: String { url.absoluteString }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isOutgoing ? .white.opacity(0.9) : .secondary)

                Text(url.host ?? "Link")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isOutgoing ? .white : .primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if isLoading {
                    ProgressView().controlSize(.small)
                }
            }

            Text(url.absoluteString)
                .font(.caption2)
                .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                .lineLimit(2)

            if !autoLoad {
                Button("Load Preview") {
                    Task { await load() }
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(isOutgoing ? .white.opacity(0.9) : IMStyle.outgoingBubble)
            }
        }
        .padding(10)
        .frame(maxWidth: 320, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isOutgoing ? Color.white.opacity(0.16) : Color.secondary.opacity(0.12))
        }
    }

    private var cardBackground: Color {
        if isOutgoing {
            return Color.white.opacity(0.14)
        }
        return Color.black.opacity(0.05)
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        metadata = await model.linkMetadata(for: url)
    }
}

#if os(macOS)
private struct LPLinkViewRepresentable: NSViewRepresentable {
    let metadata: LPLinkMetadata

    func makeNSView(context: Context) -> LPLinkView { LPLinkView(metadata: metadata) }
    func updateNSView(_ nsView: LPLinkView, context: Context) {}
}
#else
private struct LPLinkViewRepresentable: UIViewRepresentable {
    let metadata: LPLinkMetadata

    func makeUIView(context: Context) -> LPLinkView {
        let view = LPLinkView(metadata: metadata)
        // The surrounding button opens the link.
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: LPLinkView, context: Context) {}
}
#endif

private struct InlineImageAttachment: View {
    let model: GMAppModel
    @AppStorage(GMPreferences.autoLoadImagePreviews) private var autoLoadImagePreviews: Bool = true
    let media: Conversations_MediaContent
    let isOutgoing: Bool

    @State private var image: PlatformImage?
    @State private var previewURL: URL?
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    var body: some View {
        ZStack {
            if let image {
                platformImage(image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 320, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isOutgoing ? Color.white.opacity(0.18) : Color.secondary.opacity(0.14))
                    }
                    .shadow(color: .black.opacity(0.08), radius: 10, x: 0, y: 3)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isOutgoing ? Color.white.opacity(0.14) : Color.black.opacity(0.06))
                    .frame(maxWidth: 320, minHeight: 160, maxHeight: 260)
                    .overlay {
                        VStack(spacing: 8) {
                            if isLoading {
                                ProgressView()
                            } else {
                                Image(systemName: errorText == nil ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(isOutgoing ? .white.opacity(0.9) : .secondary)
                            }

                            Text(errorText ?? "Loading attachment...")
                                .font(.caption)
                                .foregroundStyle(isOutgoing ? .white.opacity(0.9) : .secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .frame(maxWidth: 260)
                        }
                        .padding(.vertical, 18)
                        .padding(.horizontal, 14)
                    }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            Task { await openFullSize() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Photo")
        .accessibilityAddTraits(.isButton)
        .quickLookPreview($previewURL)
        .task(id: taskID) {
            guard autoLoadImagePreviews else { return }
            await load(preferThumbnail: true)
        }
    }

    private var taskID: String {
        // Stable enough for view lifecycle; real caching is done on disk by the model.
        let full = media.mediaID
        let thumb = media.thumbnailMediaID
        let inlineCount = media.mediaData.count
        return "\(full)|\(thumb)|\(inlineCount)|\(media.mimeType)|\(media.mediaName)|\(media.size)"
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    private func openFullSize() async {
        await load(preferThumbnail: false)
        guard errorText == nil else { return }
        do {
            previewURL = try await model.previewFileURL(for: media)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func load(preferThumbnail: Bool) async {
        // Keep whatever image we have already; just avoid parallel downloads.
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let url = try await model.ensureAttachmentFileURL(media, preferThumbnail: preferThumbnail)
            let loaded = await Task.detached(priority: .userInitiated) {
                PlatformImage(contentsOfFile: url.path)
            }.value

            if let loaded {
                image = loaded
                errorText = nil
            } else {
                errorText = "Couldn't decode image"
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}
private struct AttachmentCard: View {
    let model: GMAppModel
    let media: Conversations_MediaContent
    let isOutgoing: Bool

    @State private var isLoading = false
    @State private var errorText: String?
    @State private var previewURL: URL?

    var body: some View {
        Button {
            Task { await open() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isOutgoing ? .white.opacity(0.95) : .secondary)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(media.mediaName.isEmpty ? "Attachment" : media.mediaName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isOutgoing ? .white : .primary)
                        .lineLimit(1)

                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                            .lineLimit(errorText == nil ? 1 : 3)
                    }
                }

                Spacer(minLength: 8)

                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isOutgoing ? .white.opacity(0.95) : .secondary)
                }
            }
            .padding(10)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .quickLookPreview($previewURL)
    }

    private func open() async {
        isLoading = true
        defer { isLoading = false }
        do {
            previewURL = try await model.previewFileURL(for: media)
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private var subtitleText: String {
        if let errorText { return errorText }
        var parts: [String] = []
        if !media.mimeType.isEmpty { parts.append(media.mimeType) }
        if media.size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file)) }
        return parts.joined(separator: "  ")
    }

    private var cardBackground: Color {
        if isOutgoing {
            return Color.white.opacity(0.18)
        }
        return Color.black.opacity(0.06)
    }

    private var iconName: String {
        let mime = media.mimeType.lowercased()
        if mime.hasPrefix("image/") { return "photo" }
        if mime.hasPrefix("video/") { return "video" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime == "application/pdf" { return "doc.richtext" }
        return "doc"
    }
}

private struct ReactionCapsule: View {
    let emoji: String
    let count: Int

    var body: some View {
        HStack(spacing: 4) {
            Text(emoji)
            if count > 1 {
                Text("\(count)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.thinMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.secondary.opacity(0.12))
        }
    }
}

/// Shows which SIM a text goes out on, and lets it be switched.
private struct SIMMenu: View {
    let sims: [GMSIM]
    let selectedID: String?
    let isEnabled: Bool
    let onChoose: (String) -> Void

    private var selected: GMSIM? { sims.first(where: { $0.id == selectedID }) }

    var body: some View {
        Menu {
            Picker("Send with", selection: Binding(
                get: { selectedID ?? "" },
                set: { onChoose($0) }
            )) {
                ForEach(sims) { sim in
                    Text(sim.label).tag(sim.id)
                }
            }
        } label: {
            Label(selected?.shortLabel ?? "SIM", systemImage: "simcard")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .disabled(!isEnabled)
        .help(isEnabled ? "Choose which SIM to send with" : "This group stays on the SIM it was joined with")
        .accessibilityLabel("Sending with \(selected?.label ?? "the phone's choice of SIM")")
    }
}

private struct ComposerBar: View {
    let initialText: String
    @Binding var attachment: GMOutgoingAttachment?
    let isLoadingAttachment: Bool
    let isRecordingVoice: Bool
    let sims: [GMSIM]
    let selectedSIM: GMSIM?
    let canChooseSIM: Bool
    let onChooseSIM: (String) -> Void
    let onTextChange: (String) -> Void
    let onPickPhoto: () -> Void
    let onPickFile: () -> Void
    let onSend: (String) -> Void
    let onVoiceAction: () -> Void

    // Kept here, not in the thread view, so typing doesn't redraw the transcript.
    @State private var text = ""
    @State private var didRestoreDraft = false
    @FocusState private var isFocused: Bool

    private var canSend: Bool {
        attachment != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isLoadingAttachment || attachment != nil {
                attachmentChip
            }

            HStack(alignment: .bottom, spacing: 6) {
                Menu {
                    Button("Photo or Video", systemImage: "photo", action: onPickPhoto)
                    Button("File", systemImage: "doc", action: onPickFile)
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.white.opacity(0.16)).interactive(), in: Circle())
                .accessibilityLabel("Attach")

                if sims.count > 1 {
                    SIMMenu(
                        sims: sims,
                        selectedID: selectedSIM?.id,
                        isEnabled: canChooseSIM,
                        onChoose: onChooseSIM
                    )
                }

                HStack(alignment: .bottom, spacing: 4) {
                    TextField("Message", text: $text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...6)
                        .font(.body)
                        .padding(.leading, 14)
                        .padding(.vertical, 11)
                        .focused($isFocused)
                        .onKeyPress(.return, phases: .down) { press in
                            // Return sends; Shift-Return starts a new line.
                            guard !press.modifiers.contains(.shift) else { return .ignored }
                            send()
                            return .handled
                        }

                    if canSend, !isRecordingVoice {
                        Button(action: send) {
                            Image(systemName: "arrow.up")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(IMStyle.outgoingBubble, in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel("Send message")
                    } else {
                        Button(action: onVoiceAction) {
                            Image(systemName: isRecordingVoice ? "stop.fill" : "waveform")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isRecordingVoice ? Color.red : Color.secondary)
                                .frame(width: 30, height: 30)
                                .background {
                                    if isRecordingVoice {
                                        Circle().fill(Color.red.opacity(0.14))
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isRecordingVoice ? "Stop recording and send voice message" : "Record voice message")
                    }
                }
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
        .onChange(of: text) { _, newValue in
            guard didRestoreDraft else { return }
            onTextChange(newValue)
        }
        .task {
            text = initialText
            // Let the restored draft settle, so it isn't reported to the other side as typing.
            try? await Task.sleep(for: .milliseconds(100))
            didRestoreDraft = true
            // With a keyboard attached, be ready to type. Without one this would pop up the
            // on-screen keyboard every time a conversation is opened.
            if Self.hasHardwareKeyboard { isFocused = true }
        }
    }

    private var attachmentChip: some View {
        HStack(spacing: 8) {
            if let attachment {
                Image(systemName: "paperclip")
                Text(attachment.fileName).lineLimit(1)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                    .foregroundStyle(.secondary)
                Button {
                    self.attachment = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove attachment")
            } else {
                ProgressView().controlSize(.small)
                Text("Loading attachment...")
            }
        }
        .font(.caption)
        .padding(.leading, 12)
        .frame(minHeight: 36)
        .background(.thinMaterial, in: Capsule())
    }

    private static var hasHardwareKeyboard: Bool {
        #if os(macOS)
        true
        #elseif canImport(GameController)
        GCKeyboard.coalesced != nil
        #else
        false
        #endif
    }

    private func send() {
        guard canSend, !isLoadingAttachment else { return }
        let outgoing = text
        text = ""
        onSend(outgoing)
    }
}

@MainActor
private enum ConversationDetailPreviewFactory {
    static func populatedModel() -> GMAppModel {
        let model = GMAppModel()
        let now = unixMillis(Date())
        let conversation = makeConversation(now: now)

        model.screen = .ready
        model.conversations = [conversation]
        model.selectedConversationID = conversation.conversationID
        model.messages = makeMessages(conversationID: conversation.conversationID, now: now)
        model.typingIndicatorText = "Maya is typing..."
        model.isSyncingAllMessages = true
        model.syncProgressText = "Syncing 24 of 80 messages..."
        return model
    }

    static func emptySelectionModel() -> GMAppModel {
        let model = GMAppModel()
        model.screen = .ready
        model.conversations = [makeConversation(now: unixMillis(Date()))]
        model.selectedConversationID = nil
        model.messages = []
        model.typingIndicatorText = nil
        model.isSyncingAllMessages = false
        model.syncProgressText = ""
        return model
    }

    private static func makeConversation(now: Int64) -> Conversations_Conversation {
        var conversation = Conversations_Conversation()
        conversation.conversationID = "preview-conversation"
        conversation.name = "UI Design Crew"
        conversation.isGroupChat = true
        conversation.avatarHexColor = "#1485FF"
        conversation.lastMessageTimestamp = now
        conversation.latestMessageID = "message-24"
        conversation.latestMessage.displayContent = "Now it behaves like Messages from the bottom."
        conversation.latestMessage.displayName = "Me"
        conversation.latestMessage.fromMe = 1
        conversation.defaultOutgoingID = "me"

        var me = Conversations_Participant()
        me.id.number = "me"
        me.isMe = true
        me.firstName = "Me"
        conversation.participants = [me]

        return conversation
    }

    private static func makeMessages(conversationID: String, now: Int64) -> [Conversations_Message] {
        let transcript: [(senderName: String, isMe: Bool, text: String, status: Conversations_MessageStatusType?)] = [
            ("Maya", false, "Can we tighten up the vertical spacing in the composer?", nil),
            ("Me", true, "Yep. I also want to tune the bubble corner radius on iOS.", .outgoingDelivered),
            ("Alex", false, "Let's verify both compact and regular layouts in previews.", nil),
            ("Maya", false, "Also check pointer hover states on macOS.", nil),
            ("Me", true, "I switched the field to a single capsule and removed stacked layers.", .outgoingDelivered),
            ("Alex", false, "Great. Did we keep the placeholder generic?", nil),
            ("Me", true, "Yes, it now says Message.", .outgoingDelivered),
            ("Maya", false, "Can we make the bar slightly smaller?", nil),
            ("Me", true, "Done. Reduced height and inner padding.", .outgoingDelivered),
            ("Alex", false, "How does it behave with many messages?", nil),
            ("Me", true, "Auto-scroll tracks new items, but I want to harden initial placement.", .outgoingDelivered),
            ("Maya", false, "Perfect, start from the latest like Messages.", nil),
            ("Me", true, "Implemented bottom anchoring plus scroll after first layout pass.", .outgoingDelivered),
            ("Alex", false, "Nice. Let's keep this as the default preview thread.", nil),
            ("Maya", false, "Looks good in both iPhone and Mac widths.", nil),
            ("Me", true, "Final tweak looks right. Shipping.", .outgoingDisplayed),
            ("Alex", false, "Can we stress it with an even longer thread preview?", nil),
            ("Me", true, "Added more rows so both platforms show realistic scroll behavior.", .outgoingDelivered),
            ("Maya", false, "Does it start at the latest message now?", nil),
            ("Me", true, "Yes. We anchor to bottom and keep new messages pinned there.", .outgoingDelivered),
            ("Alex", false, "Great. That should feel like native Messages.", nil),
            ("Me", true, "Now it behaves like Messages from the bottom.", .outgoingDisplayed),
            ("Maya", false, "Ship it.", nil),
            ("Me", true, "Done.", .outgoingDisplayed),
        ]

        let firstTimestamp = now - Int64(transcript.count - 1) * 95_000
        return transcript.enumerated().map { idx, entry in
            makeTextMessage(
                id: "message-\(idx + 1)",
                conversationID: conversationID,
                senderName: entry.senderName,
                isMe: entry.isMe,
                text: entry.text,
                timestamp: firstTimestamp + Int64(idx) * 95_000,
                status: entry.status
            )
        }
    }

    private static func makeTextMessage(
        id: String,
        conversationID: String,
        senderName: String,
        isMe: Bool,
        text: String,
        timestamp: Int64,
        status: Conversations_MessageStatusType? = nil
    ) -> Conversations_Message {
        var message = Conversations_Message()
        message.messageID = id
        message.conversationID = conversationID
        message.timestamp = timestamp
        message.participantID = isMe ? "me" : senderName.lowercased()

        var participant = Conversations_Participant()
        participant.isMe = isMe
        participant.firstName = senderName
        participant.fullName = senderName
        message.senderParticipant = participant

        var messageInfo = Conversations_MessageInfo()
        var messageContent = Conversations_MessageContent()
        messageContent.content = text
        messageInfo.messageContent = messageContent
        message.messageInfo = [messageInfo]

        if let status {
            var messageStatus = Conversations_MessageStatus()
            messageStatus.status = status
            message.messageStatus = messageStatus
        }

        return message
    }

    private static func unixMillis(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1_000)
    }
}

@MainActor
private struct ConversationDetailPreviewHost: View {
    @StateObject private var model: GMAppModel

    init(model: GMAppModel) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        NavigationStack {
            ConversationDetailView()
        }
        .environmentObject(model)
    }
}

#Preview("macOS - Conversation") {
    ConversationDetailPreviewHost(model: ConversationDetailPreviewFactory.populatedModel())
        .frame(width: 1_050, height: 700)
}

#Preview("iOS - Conversation") {
    ConversationDetailPreviewHost(model: GMPreviewData.readyModel())
        .frame(width: 393, height: 852)
}

#Preview("macOS - Empty State") {
    ConversationDetailPreviewHost(model: ConversationDetailPreviewFactory.emptySelectionModel())
        .frame(width: 1_050, height: 700)
}

#Preview("iOS - Empty State") {
    ConversationDetailPreviewHost(model: GMPreviewData.emptyReadyModel())
        .frame(width: 393, height: 852)
}

