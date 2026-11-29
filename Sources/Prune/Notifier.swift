import AppKit
import UserNotifications

/// Local notifications: scan results, scheduled reminders, low disk space, cleaning done.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Opens the main window when a notification is clicked; set by the app at launch.
    var onOpen: (() -> Void)?
    /// Opens a cleanup rule's review. A click that arrives before this is set (it launched Prune) waits for it.
    var onRule: ((UUID) -> Void)? {
        didSet { deliverPendingRule() }
    }
    private var pendingRule: UUID?
    private var didSetup = false

    func setup() {
        guard !didSetup else { return }
        didSetup = true
        UNUserNotificationCenter.current().delegate = self
    }

    /// Asks once, the first time Prune has something to tell (the user's first scan).
    func requestPermissionIfNeeded() {
        guard Prefs.notifications else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    private func deliverPendingRule() {
        guard let id = pendingRule, let onRule else { return }
        pendingRule = nil
        onRule(id)
    }

    /// `rule` makes a click open that cleanup rule's review.
    func post(_ id: String, title: String, body: String, rule: UUID? = nil) {
        guard Prefs.notifications else { return }
        let content = UNMutableNotificationContent()
        content.title = tr(title)
        content.body = tr(body)
        content.sound = .default
        if let rule { content.userInfo = ["rule": rule.uuidString] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let rule = (response.notification.request.content.userInfo["rule"] as? String).flatMap(UUID.init(uuidString:))
        Task { @MainActor in
            NSApp.activate()
            self.onOpen?()
            if let rule {
                self.pendingRule = rule
                self.deliverPendingRule()
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
