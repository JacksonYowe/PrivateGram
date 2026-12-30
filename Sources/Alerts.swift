import UIKit
import UserNotifications

/// Instagram's indicator often reads 0 for a moment while a page redraws, which cleared the badge
/// and then announced old messages again. So a drop to nothing has to hold before it counts.
/// Plain values and an injected clock, so it can be tested on its own.
struct UnreadFilter {
    static let readings = 3
    static let span: TimeInterval = 4

    private let now: () -> TimeInterval
    private var zeros = 0
    private var firstZero: TimeInterval = 0

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    /// The value to believe, given a new reading and the value believed so far.
    mutating func accept(_ reading: Int, last: Int) -> Int {
        // Anything above zero is taken as it is, and starts the count over.
        guard reading == 0, last > 0 else { zeros = 0; return reading }
        if zeros == 0 { firstZero = now() }
        zeros += 1
        guard zeros >= Self.readings, now() - firstZero >= Self.span else { return last }
        zeros = 0
        return 0
    }

    mutating func reset() { zeros = 0 }
}

/// Local notifications for new Instagram messages and activity, plus the app-icon badge.
/// Everything is generated on the phone from Instagram's own unread indicators — no server,
/// no push token, nothing sent anywhere.
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()

    /// Called when a notification is tapped, with the Instagram path to open.
    var onOpen: ((String) -> Void)?

    private let defaults = UserDefaults.standard
    private let enabledKey = "alertsEnabled", dmsKey = "alertsLastDMs", activityKey = "alertsLastActivity"

    private var dmsFilter = UnreadFilter(), activityFilter = UnreadFilter()

    /// The unread message count after filtering out passing zeros.
    var unreadMessages: Int { defaults.integer(forKey: dmsKey) }
    var hasActivity: Bool { defaults.bool(forKey: activityKey) }

    var enabled: Bool {
        get { defaults.object(forKey: enabledKey) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: enabledKey)
            if !newValue { clear() }
        }
    }

    func requestPermissionIfNeeded() {
        guard enabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// New unread counts from Instagram. Shows a banner when they go up and keeps the badge in sync.
    /// `currentPath` suppresses message banners while you're already in Messages.
    /// nil means "this screen doesn't show that indicator" — the previous value is kept.
    /// A drop to zero only counts once it has been read several times (see UnreadFilter), so
    /// callers must keep sending readings, not just changes.
    func update(dms newDMs: Int?, activity newActivity: Bool?, currentPath: String? = nil) {
        guard enabled, newDMs != nil || newActivity != nil else { return }
        let lastDMs = defaults.integer(forKey: dmsKey)
        let lastActivity = defaults.bool(forKey: activityKey)
        let dms = newDMs.map { dmsFilter.accept($0, last: lastDMs) } ?? lastDMs
        let activity = newActivity.map { activityFilter.accept($0 ? 1 : 0, last: lastActivity ? 1 : 0) == 1 } ?? lastActivity
        defaults.set(dms, forKey: dmsKey)
        defaults.set(activity, forKey: activityKey)

        // Behind the lock you can't see Messages, so the banner still matters.
        let inMessages = !AppLock.shared.locked && (currentPath.map { $0.hasPrefix("/direct") } ?? false)
        if dms > lastDMs, !inMessages {
            post(id: "dms", title: "Instagram", path: "/direct/inbox/",
                 body: dms == 1 ? "You have a new message." : "You have \(dms) unread messages.")
        }
        if activity, !lastActivity {
            post(id: "activity", title: "Instagram", path: "/",
                 body: "New likes, comments or follows. Tap the heart to see them.")
        }
        if dms == 0 {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["dms"])
        }
        UNUserNotificationCenter.current().setBadgeCount(dms + (activity ? 1 : 0))
    }

    func clear() {
        dmsFilter.reset()
        activityFilter.reset()
        defaults.removeObject(forKey: dmsKey)
        defaults.removeObject(forKey: activityKey)
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.setBadgeCount(0)
    }

    private func post(id: String, title: String, path: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = id
        content.userInfo = ["path": path]
        // Same identifier replaces the previous banner instead of stacking duplicates.
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // Show full banners with sound even while the app is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String,
           path.range(of: #"^/[A-Za-z0-9/._-]*$"#, options: .regularExpression) != nil {
            DispatchQueue.main.async { self.onOpen?(path) }
        }
        completionHandler()
    }
}
