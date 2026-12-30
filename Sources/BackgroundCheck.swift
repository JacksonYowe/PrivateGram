import UIKit
import WebKit
import BackgroundTasks

/// Background App Refresh: every so often (iOS decides when — typically a few times a day)
/// the app quietly loads Instagram in an invisible web view with the same protections as
/// normal, reads the unread indicators, and shows a notification if something is new.
enum BackgroundCheck {
    static var taskID: String { (Bundle.main.bundleIdentifier ?? "privategram") + ".refresh" }

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            schedule() // keep the chain going
            Task { @MainActor in
                let checker = Checker()
                task.expirationHandler = { Task { @MainActor in checker.cancel() } }
                let ok = await checker.run()
                task.setTaskCompleted(success: ok)
            }
        }
    }

    /// Ask iOS for the next background check (no sooner than 15 minutes).
    static func schedule() {
        guard Alerts.shared.enabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// One check: load Instagram's home page (fail-closed behind the blocking rules), read the
    /// unread indicators, post notifications.
    @MainActor
    final class Checker: NSObject, WKNavigationDelegate {
        private var webView: WKWebView?
        private var finished: CheckedContinuation<Bool, Never>?
        private var cancelled = false, failed = false
        private var started = ContinuousClock.now
        private var previous: (dms: Int, activity: Bool?)?

        /// Seconds between reads, when a zero starts to count, and when to give up.
        private static let interval = 2.0, zeroAfter = 8.0, limit = 22.0

        func run() async -> Bool {
            guard Alerts.shared.enabled else { return true }
            started = .now
            // Protection first: no rules, no load.
            guard let rules = await Privacy.compileRules() else { return false }
            guard !cancelled else { return false } // iOS ran out of time while the rules compiled
            let config = WKWebViewConfiguration()
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Privacy.dataStoreID)
            config.preferences.isFraudulentWebsiteWarningEnabled = false
            config.mediaTypesRequiringUserActionForPlayback = .all // never play anything
            config.userContentController.addUserScript(
                WKUserScript(source: Privacy.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            if Privacy.shieldsEnabled { config.userContentController.add(rules) }
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 440, height: 900), configuration: config)
            web.customUserAgent = Privacy.userAgent
            web.navigationDelegate = self
            webView = web
            web.load(URLRequest(url: URL(string: "https://www.instagram.com/")!))

            return await withCheckedContinuation { continuation in
                finished = continuation
                // The load may already have failed or been cancelled before we got here.
                if cancelled || failed { finish(false); return }
                scheduleRead()
                // Backstop in case a read never comes back.
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, Self.limit - elapsed)) { [weak self] in
                    self?.finish(false)
                }
            }
        }

        func cancel() {
            cancelled = true
            finish(false)
        }

        private var elapsed: Double {
            let d = started.duration(to: .now).components
            return Double(d.seconds) + Double(d.attoseconds) / 1e18
        }

        private func scheduleRead() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.interval) { [weak self] in self?.read() }
        }

        private func read() {
            guard finished != nil, let web = webView else { return }
            web.evaluateJavaScript(Skin.badgeJS, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, finished != nil else { return }
                var dms: Int?, activity: Bool?
                if case .success(let value) = result, let dict = value as? [String: Any] {
                    dms = ((dict["dms"] as? Int) ?? (dict["dms"] as? Double).map(Int.init)).map { max(0, min($0, 999)) }
                    activity = dict["activity"] as? Bool
                }
                // A freshly loaded page shows its menu (reading as zero) before the counts arrive.
                // So early zeros are ignored, and later ones must repeat, as Alerts requires,
                // before they clear the badge. A real count is passed on at once.
                let settled = elapsed >= Self.zeroAfter
                Alerts.shared.update(dms: dms == 0 && !settled ? nil : dms,
                                     activity: activity == false && !settled ? nil : activity)
                if let dms {
                    let agrees = previous.map { $0.dms == dms && $0.activity == activity } ?? false
                    // For zero, keep reading until Alerts has seen enough to believe it.
                    let enough = dms > 0 || (settled && Alerts.shared.unreadMessages == 0
                        && (activity != false || !Alerts.shared.hasActivity))
                    if agrees && enough { finish(true); return }
                    previous = (dms, activity)
                } else {
                    previous = nil
                }
                if elapsed + Self.interval < Self.limit { scheduleRead() } else { finish(previous != nil) }
            }
        }

        private func finish(_ ok: Bool) {
            webView?.stopLoading()
            webView = nil
            let continuation = finished
            finished = nil // so it can only resume once
            continuation?.resume(returning: ok)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            loadFailed(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            loadFailed(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            failed = true
            finish(false)
        }

        private func loadFailed(_ error: Error) {
            // A redirect replacing one load with another reports "cancelled"; that isn't a failure.
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            failed = true
            finish(false)
        }

        // Stay on Instagram only; never follow anything elsewhere.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            guard let url = action.request.url, action.targetFrame?.isMainFrame ?? true else { return (.allow, preferences) }
            let ok = url.scheme == "https" && Privacy.host(url.host, isWithin: "instagram.com")
            return (ok ? .allow : .cancel, preferences)
        }
    }
}
