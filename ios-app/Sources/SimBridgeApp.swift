import AVFoundation
import SwiftUI
import UIKit
import UserNotifications

@main
struct SimBridgeApp: App {
    @UIApplicationDelegateAdaptor(SimBridgeAppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

final class SimBridgeAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Initialize CallKit singleton early so iOS knows we are a CallKit provider immediately
        _ = NativeCallKitManager.shared

        // Request Notification permission for Lock-Screen SMS & Low-Battery alerts
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }

        // Request Microphone permission upfront once so first call answers instantly
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }

        // Start persistent LAN WebSocket + Lock-Screen keep-alive if already paired
        if !BridgeConfig.shared.authToken.isEmpty {
            BridgeSessionManager.shared.start()
        }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        if !BridgeConfig.shared.authToken.isEmpty {
            BackgroundKeepAlive.shared.startIfEnabled()
        }
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        if !BridgeConfig.shared.authToken.isEmpty {
            BridgeSessionManager.shared.reconnect()
        }
    }

    // Show SMS/Battery notifications even when app is open
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }
}
