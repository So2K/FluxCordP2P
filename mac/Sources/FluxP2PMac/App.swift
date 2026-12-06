import AppKit
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct FluxP2PApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var hub = Hub()

    init() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run() ? 0 : 1) }
    }

    var body: some Scene {
        WindowGroup("FluxCord P2P") {
            RootView()
                .environmentObject(hub)
                .frame(minWidth: 940, minHeight: 580)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

enum Theme {
    static let bgChat = Color(red: 0x31 / 255, green: 0x33 / 255, blue: 0x38 / 255)
    static let bgSide = Color(red: 0x2B / 255, green: 0x2D / 255, blue: 0x31 / 255)
    static let bgDeep = Color(red: 0x1E / 255, green: 0x1F / 255, blue: 0x22 / 255)
    static let bgInput = Color(red: 0x38 / 255, green: 0x3A / 255, blue: 0x40 / 255)
    static let hover = Color.white.opacity(0.06)
    static let selected = Color.white.opacity(0.10)
    static let text = Color(red: 0xDB / 255, green: 0xDE / 255, blue: 0xE1 / 255)
    static let muted = Color(red: 0x94 / 255, green: 0x9B / 255, blue: 0xA4 / 255)
    static let blurple = Color(red: 0x58 / 255, green: 0x65 / 255, blue: 0xF2 / 255)
    static let green = Color(red: 0x23 / 255, green: 0xA5 / 255, blue: 0x59 / 255)
    static let red = Color(red: 0xDA / 255, green: 0x37 / 255, blue: 0x3C / 255)
}
