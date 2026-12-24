import CoreTransferable
import GMProto
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct SettingsView: View {
    @EnvironmentObject private var model: GMAppModel

    @AppStorage(GMPreferences.notificationsEnabled) private var notificationsEnabled: Bool = true
    @AppStorage(GMPreferences.notificationsPreview) private var notificationsPreview: Bool = true
    @AppStorage(GMPreferences.notificationsWhenActive) private var notificationsWhenActive: Bool = false
    @AppStorage(GMPreferences.notificationsSound) private var notificationsSound: Bool = true

    @AppStorage(GMPreferences.showTypingIndicators) private var showTypingIndicators: Bool = true
    @AppStorage(GMPreferences.sendTypingIndicators) private var sendTypingIndicators: Bool = true
    @AppStorage(GMPreferences.sendReadReceipts) private var sendReadReceipts: Bool = true

    @AppStorage(GMPreferences.autoLoadImagePreviews) private var autoLoadImagePreviews: Bool = true
    @AppStorage(GMPreferences.linkPreviewsEnabled) private var linkPreviewsEnabled: Bool = true
    @AppStorage(GMPreferences.autoLoadLinkPreviews) private var autoLoadLinkPreviews: Bool = true
    @AppStorage(GMPreferences.debugServerEnabled) private var debugServerEnabled: Bool = false

    @AppStorage(GMPreferences.backgroundRefreshEnabled) private var backgroundRefreshEnabled: Bool = true

    @State private var isConfirmingLogout = false
    @State private var didCopyLog = false
    @State private var systemNotificationStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        Form {
            Section("Notifications") {
                Toggle("Enable notifications", isOn: $notificationsEnabled)
                    .onChange(of: notificationsEnabled) { _, enabled in
                        if enabled {
                            Task { await ensureNotificationPermission() }
                        }
                    }

                Toggle("Include message preview", isOn: $notificationsPreview)
                    .disabled(!notificationsEnabled)

                Toggle("Notify while app is active", isOn: $notificationsWhenActive)
                    .disabled(!notificationsEnabled)

                Toggle("Play sound", isOn: $notificationsSound)
                    .disabled(!notificationsEnabled)

                HStack {
                    Text("System permission")
                    Spacer()
                    Text(notificationStatusText(systemNotificationStatus))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Button("Request Notification Permission") {
                    Task { await ensureNotificationPermission() }
                }
                .disabled(!notificationsEnabled)
            }

            Section("Messaging") {
                Toggle("Show typing indicators", isOn: $showTypingIndicators)

                Toggle("Send typing indicators", isOn: $sendTypingIndicators)

                Toggle("Send read receipts (mark read)", isOn: $sendReadReceipts)

                Divider()

                if let rcs = model.phoneSettings?.rcssettings {
                    LabeledContent("Phone RCS enabled") { Text(rcs.isEnabled ? "Yes" : "No") }
                    LabeledContent("Phone send read receipts") { Text(rcs.sendReadReceipts ? "Yes" : "No") }
                    LabeledContent("Phone show typing indicators") { Text(rcs.showTypingIndicators ? "Yes" : "No") }
                    LabeledContent("Phone default SMS app") { Text(rcs.isDefaultSmsapp ? "Yes" : "No") }
                } else {
                    Text("Phone settings have not been received yet.")
                        .foregroundStyle(.secondary)
                }
            }

            if !model.sims.isEmpty {
                Section("Phone SIMs") {
                    ForEach(model.sims) { sim in
                        LabeledContent(sim.shortLabel) {
                            Text([sim.carrierName, sim.phoneNumber].filter { !$0.isEmpty }.joined(separator: " · "))
                        }
                    }
                }
            }

            Section("Media") {
                Toggle("Auto-load image previews", isOn: $autoLoadImagePreviews)
            }

            Section("Links") {
                Toggle("Show link previews", isOn: $linkPreviewsEnabled)
                Toggle("Auto-load link previews", isOn: $autoLoadLinkPreviews)
                    .disabled(!linkPreviewsEnabled)
            }

            #if os(iOS)
            Section {
                Toggle("Check for messages in the background", isOn: $backgroundRefreshEnabled)
                    .onChange(of: backgroundRefreshEnabled) { _, _ in GMBackgroundRefresh.schedule() }

                LabeledContent("iPad setting") { Text(backgroundRefreshStatusText) }

                Button("Check Now") {
                    Task { await model.runBackgroundSyncNow() }
                }
                .disabled(model.isBackgroundSyncRunning)

                if model.backgroundSyncHistory.isEmpty {
                    Text("iOS hasn't run a check yet.")
                        .foregroundStyle(.secondary)
                } else {
                    DisclosureGroup("Recent checks") {
                        ForEach(model.backgroundSyncHistory) { record in
                            LabeledContent(record.startedAt.formatted(date: .abbreviated, time: .shortened)) {
                                Text(backgroundSyncResultText(record))
                            }
                        }
                    }
                }
            } header: {
                Text("Background Refresh")
            } footer: {
                Text("iOS decides when these checks happen, usually from every 15 minutes to every few hours. They stop if you swipe the app away in the app switcher, until you open it again.")
            }
            #endif

            Section("Web Push (Advanced)") {
                DisclosureGroup("Forward to your own push server") {
                    Toggle("Enable push registration", isOn: pushBinding(\.enabled))

                    TextField("Push endpoint URL", text: pushBinding(\.endpointURL))

                    TextField("p256dh (base64 or base64url)", text: pushBinding(\.p256dh), axis: .vertical)
                        .lineLimit(1...3)
                        .font(.system(.caption, design: .monospaced))

                    TextField("auth (base64 or base64url)", text: pushBinding(\.auth), axis: .vertical)
                        .lineLimit(1...2)
                        .font(.system(.caption, design: .monospaced))

                    Button("Register Push Now") {
                        Task { await model.registerPushNow() }
                    }

                    LabeledContent("Status") {
                        Text(model.pushRegistrationStatusText.isEmpty ? "Not registered" : model.pushRegistrationStatusText)
                    }
                }
            }

            Section {
                Button {
                    copyToClipboard(model.logReport(lineLimit: 500))
                    didCopyLog = true
                } label: {
                    Label(
                        didCopyLog ? "Copied" : "Copy Recent Log",
                        systemImage: didCopyLog ? "checkmark" : "doc.on.doc"
                    )
                }
                .task(id: didCopyLog) {
                    guard didCopyLog else { return }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    didCopyLog = false
                }

                ShareLink(
                    item: GMLogFile(makeText: { await model.logReport() }),
                    preview: SharePreview("SwiftGMessages log", image: Image(systemName: "doc.text"))
                ) {
                    Label("Share Full Log as a File", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("Log")
            } footer: {
                Text("For reporting a problem. The log has times, counts and shortened IDs, but no message text, names or phone numbers.")
            }

            Section("Debug") {
                LabeledContent("Connection") { Text(model.connectionStatusText.isEmpty ? "Unknown" : model.connectionStatusText) }
                LabeledContent("Current folder") { Text(model.conversationFolder.title) }
                LabeledContent("Conversations loaded") { Text("\(model.conversations.count)") }
                LabeledContent("Contacts") { Text(model.contactsStatusText.isEmpty ? "Not loaded" : model.contactsStatusText) }

                Button("Refresh Messages and Contacts") {
                    Task {
                        await model.refreshConversations()
                        await model.refreshContacts()
                    }
                }

                if let version = model.phoneSettings?.bugleVersion, !version.isEmpty {
                    LabeledContent("Bugle version") { Text(version) }
                }

                Toggle("Serve logs over LAN", isOn: $debugServerEnabled)
                    .onChange(of: debugServerEnabled) { _, _ in model.updateDebugServer() }
                if debugServerEnabled {
                    if let url = model.debugServerURL {
                        LabeledContent("Log URL") {
                            Text(url).textSelection(.enabled).font(.caption.monospaced())
                        }
                    }
                    Text("On the same network, open this URL or curl it; use /tail?since=N to follow. Leave off unless debugging — it exposes log lines (IDs and timings, not message text) to your LAN.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Account") {
                Button(role: .destructive) {
                    isConfirmingLogout = true
                } label: {
                    Label("Logout and unpair this device", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .confirmationDialog(
                    "Log out and unpair?",
                    isPresented: $isConfirmingLogout,
                    titleVisibility: .visible
                ) {
                    Button("Log Out", role: .destructive) {
                        Task { await model.logout() }
                    }
                } message: {
                    Text("This removes your messages from this device. You'll have to pair with your phone again to use the app.")
                }
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(minWidth: 620, minHeight: 620)
        #endif
        .task {
            systemNotificationStatus = await GMNotifications.authorizationStatus()
            model.updateDebugServer()
        }
    }

    private func copyToClipboard(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }

    private func ensureNotificationPermission() async {
        await GMNotifications.requestAuthorizationIfNeeded()
        systemNotificationStatus = await GMNotifications.authorizationStatus()

        // If the user turned the toggle on but the system permission is denied, turn it back off.
        if notificationsEnabled, systemNotificationStatus == .denied {
            notificationsEnabled = false
        }
    }

    private func notificationStatusText(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "Not determined"
        case .denied: return "Denied"
        case .authorized: return "Authorized"
        case .provisional: return "Provisional"
        case .ephemeral: return "Ephemeral"
        @unknown default: return "Unknown"
        }
    }

    private func pushBinding<Value>(_ keyPath: WritableKeyPath<GMPushConfiguration, Value>) -> Binding<Value> {
        Binding(
            get: { model.pushConfiguration[keyPath: keyPath] },
            set: { value in model.updatePushConfiguration { $0[keyPath: keyPath] = value } }
        )
    }

    #if os(iOS)
    private var backgroundRefreshStatusText: String {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: "Allowed"
        case .denied: "Off in iPad Settings"
        case .restricted: "Not allowed on this iPad"
        @unknown default: "Unknown"
        }
    }

    private func backgroundSyncResultText(_ record: GMBackgroundSyncRecord) -> String {
        if let problem = record.problem { return problem }
        switch record.notificationCount {
        case 0: return "Nothing new"
        case 1: return "1 notification"
        default: return "\(record.notificationCount) notifications"
        }
    }
    #endif
}

/// The log as a text file, written only once it's really shared.
private nonisolated struct GMLogFile: Transferable {
    let makeText: @MainActor @Sendable () async -> String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftGMessages-log.txt")
            try await Data(file.makeText().utf8).write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

#Preview("Settings", traits: .fixedLayout(width: 720, height: 760)) {
    GMPreviewHost(model: GMPreviewData.readyModel()) {
        SettingsView()
    }
}

#if os(iOS)
#Preview("iPhone — Settings") {
    GMPreviewHost(model: GMPreviewData.readyModel()) {
        NavigationStack {
            SettingsView()
                .navigationTitle("Settings")
        }
    }
    .frame(width: 393, height: 852)
}
#endif
