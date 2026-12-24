//
//  SwiftGMessagesApp.swift
//  SwiftGMessages
//
//  Created by Max Weinbach on 12/6/25.
//

import SwiftUI
import UserNotifications

@main
struct SwiftGMessagesApp: App {
    @StateObject private var model: GMAppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let model = GMAppModel()
        _model = StateObject(wrappedValue: model)
        UNUserNotificationCenter.current().delegate = GMNotificationDelegate.shared
        #if os(iOS)
        GMBackgroundRefresh.register(model: model)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task {
                    await model.start()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    Task { await model.handleScenePhaseChange(newPhase) }
                    #if os(iOS)
                    if newPhase == .background { GMBackgroundRefresh.schedule() }
                    #endif
                }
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
