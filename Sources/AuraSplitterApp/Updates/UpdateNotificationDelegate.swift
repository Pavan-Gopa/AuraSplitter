@preconcurrency import AppKit
@preconcurrency import Foundation
@preconcurrency import UserNotifications

/// Bridges system update notifications to the app:
/// - requests authorization once, up front, so the launch-time auto check can post a banner;
/// - shows the banner even while AuraSplitter is the active app;
/// - activates AuraSplitter when the user clicks the notification, so the
///   pulsing header pill ("Update x.y.z") is immediately visible.
@preconcurrency
@MainActor
final class UpdateNotificationDelegate: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    static let shared = UpdateNotificationDelegate()

    /// Ask once at launch; remembered by the system. Called before the first auto check.
    func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [center] settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func configure() {
        UNUserNotificationCenter.current().delegate = self
        requestAuthorizationIfNeeded()
    }

    /// Show the banner even when the app is frontmost (default suppresses it).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// Clicking the banner focuses AuraSplitter; the header pill offers download/install.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.isVisible {
            window.makeKeyAndOrderFront(self)
        }
        completionHandler()
    }
}
