//
//  SwiftGMessagesApp.swift
//  SwiftGMessages
//
//  Created by Max Weinbach on 12/6/25.
//

import SwiftUI
import UserNotifications

#if os(macOS)
import AppKit
#endif

@main
struct SwiftGMessagesApp: App {
    @StateObject private var model: GMAppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        if let folder = try? FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) {
            GMLog.keepOnDisk(at: folder.appendingPathComponent("SwiftGMessages-recent.log"))
        }
        let model = GMAppModel()
        _model = StateObject(wrappedValue: model)
        GMNotificationDelegate.shared.onOpenConversation = { model.openConversationFromNotification($0) }
        UNUserNotificationCenter.current().delegate = GMNotificationDelegate.shared
        #if os(iOS)
        GMBackgroundRefresh.register(model: model)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                #if os(iOS)
                // Becoming active also starts the model. It isn't started when the view appears,
                // because iOS can create the view while the app is in the background.
                .onChange(of: scenePhase, initial: true) { _, newPhase in
                    Task { await model.handleScenePhaseChange(newPhase) }
                    if newPhase == .background { GMBackgroundRefresh.schedule() }
                }
                #else
                .task {
                    await model.start()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await model.handleScenePhaseChange(.active) }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                    Task { await model.handleScenePhaseChange(.inactive) }
                }
                #endif
                #if os(macOS)
                .frame(minWidth: 980, minHeight: 640)
                #endif
        }

        #if os(macOS)
        Settings {
            SettingsView()
                .environmentObject(model)
        }
        #endif
    }
}
