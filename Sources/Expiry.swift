import Foundation
import UserNotifications

/// A free Apple account signs the app for 7 days. Reads when that runs out and reminds you.
enum Expiry {
    static let date: Date? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap(parse) // nil in the simulator: there is no profile

    /// The profile is a signed (CMS) blob with a plain XML plist inside, so cut the plist out.
    static func parse(_ profile: Data) -> Date? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    /// One reminder, 2 days ahead. Never asks for permission: it only uses what alerts already have.
    static func scheduleReminder() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["expiry"])
        guard Alerts.shared.enabled, let date else { return }
        let wait = date.addingTimeInterval(-2 * 86_400).timeIntervalSinceNow
        guard wait > 0 else { return }
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Renew the app soon"
            content.body = "It stops opening on \(date.formatted(date: .abbreviated, time: .shortened)). Renew it from your Mac."
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "expiry", content: content,
                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)))
        }
    }
}
