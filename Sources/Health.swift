import Foundation

/// Notices when Instagram changes something this app relies on. Each check says only "found" or
/// "not found" for one feature, on the screen where it belongs. The results stay on the phone.
enum Health {
    enum State { case working, broken, unknown }

    /// Key sent by the page script (see `health` in Skin.swift), and what it's called in the panel.
    static let checks: [(key: String, name: String)] = [
        ("feed", "Home feed"),
        ("bar", "Tab bar"),
        ("like", "Like button and double-tap"),
        ("share", "Share menu"),
        ("unread", "Unread message count"),
        ("activity", "Activity alerts"),
        ("reels", "Reels layout"),
        ("inbox", "Messages list"),
        ("chat", "Chat layout"),
        ("searchbox", "Search screen"),
        ("profileSearch", "Profile search"),
        ("shareProfile", "Share profile"),
        ("english", "Instagram is in English (needed by the others)"),
    ]

    private static let key = "healthMisses"
    /// One miss can be a slow page, so it takes this many visits in a row.
    static let limit = 3

    /// Misses in a row for each check seen so far; 0 means it was found last time.
    private static var misses: [String: Int] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func state(_ check: String) -> State {
        guard let count = misses[check] else { return .unknown }
        return count >= limit ? .broken : .working
    }

    static var broken: [String] { checks.filter { state($0.key) == .broken }.map(\.name) }

    /// Returns the names of anything that has just been judged broken.
    @discardableResult
    static func record(_ results: [String: Bool]) -> [String] {
        let (next, fresh) = apply(results, to: misses)
        misses = next
        return checks.filter { fresh.contains($0.key) }.map(\.name)
    }

    /// The rule on its own, so it can be tested: a success clears a check, misses add up.
    static func apply(_ results: [String: Bool], to old: [String: Int]) -> (misses: [String: Int], fresh: Set<String>) {
        var next = old, fresh = Set<String>()
        for (check, found) in results where checks.contains(where: { $0.key == check }) {
            let count = found ? 0 : min(limit, (old[check] ?? 0) + 1)
            if count == limit, old[check] != limit { fresh.insert(check) }
            next[check] = count
        }
        return (next, fresh)
    }
}
