import UIKit
import AVFoundation
import UserNotifications
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Video sound plays even with the ringer switch on silent, like Instagram's own app.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        UNUserNotificationCenter.current().delegate = Alerts.shared
        BackgroundCheck.register()
        Expiry.scheduleReminder()
        return true
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    /// A window of its own, above the app's, so sheets and alerts opened later stay underneath it.
    private var cover: UIWindow?
    private let lockScreen = LockScreen()
    private var mediaSuspended = false
    private var settingsWanted = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.overrideUserInterfaceStyle = .dark // app + Instagram page are always dark
        window.rootViewController = BrowserViewController()
        window.makeKeyAndVisible()
        self.window = window

        let cover = UIWindow(windowScene: windowScene)
        cover.windowLevel = .alert + 1
        cover.overrideUserInterfaceStyle = .dark
        cover.rootViewController = lockScreen
        cover.isHidden = true
        self.cover = cover
        lockScreen.onUnlock = { [weak self] in self?.unlock() }
        // Cover before the first frame is drawn, so nothing flashes.
        AppLock.shared.coldLaunch()
        if AppLock.shared.locked { showCover() }

        if connectionOptions.shortcutItem != nil { openSettingsSoon() }
    }

    // Long-press the home-screen icon → "Privacy".
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        openSettingsSoon()
        completionHandler(true)
    }

    private func openSettingsSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            // Not behind the lock: open it once you're in.
            if AppLock.shared.locked { self.settingsWanted = true; return }
            (self.window?.rootViewController as? BrowserViewController)?.showSettings()
        }
    }

    // Hide the feed/DMs in the app switcher and from screenshots iOS takes of the app.
    func sceneWillResignActive(_ scene: UIScene) { showCover() }

    private func showCover() {
        guard let cover else { return }
        let locked = AppLock.shared.locked
        cover.isHidden = false
        lockScreen.show(locked: locked)
        guard locked else { return }
        window?.accessibilityElementsHidden = true // VoiceOver must not read what's underneath
        window?.endEditing(true) // the keyboard would sit above the cover
        cover.makeKey() // so a shake can't reach the app underneath
        suspendMedia(true)
    }

    private func hideCover() {
        guard let cover, !cover.isHidden else { return }
        let wasKey = cover.isKeyWindow
        cover.isHidden = true
        window?.accessibilityElementsHidden = false
        if wasKey { window?.makeKey() }
        suspendMedia(false)
    }

    /// No video sound from behind the lock.
    private func suspendMedia(_ suspend: Bool) {
        guard suspend != mediaSuspended else { return }
        mediaSuspended = suspend
        func visit(_ view: UIView) {
            if let web = view as? WKWebView { web.setAllMediaPlaybackSuspended(suspend) }
            view.subviews.forEach(visit)
        }
        if let window { visit(window) }
    }

    private func unlock() {
        AppLock.shared.unlock { [weak self] unlocked, problem in
            guard let self else { return }
            guard unlocked else { lockScreen.show(locked: true, problem: problem); return }
            hideCover()
            if settingsWanted { settingsWanted = false; openSettingsSoon() }
        }
    }

    // After you leave the app, keep listening for ~25 s (new messages still trigger banners),
    // then hand over to Background App Refresh.
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var graceTimer: DispatchWorkItem?
    func sceneDidEnterBackground(_ scene: UIScene) {
        settingsWanted = false
        AppLock.shared.leftApp()
        if AppLock.shared.locked { showCover() }
        BackgroundCheck.schedule()
        Expiry.scheduleReminder()
        endGrace() // each trip away gets its own full 25 s
        grace = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endGrace() }
        let timer = DispatchWorkItem { [weak self] in self?.endGrace() }
        graceTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: timer)
    }

    private func endGrace() {
        graceTimer?.cancel()
        graceTimer = nil
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    // Decided here, before a home-screen shortcut is delivered and before anything is uncovered.
    func sceneWillEnterForeground(_ scene: UIScene) {
        AppLock.shared.returning()
        if AppLock.shared.locked { showCover() }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        endGrace()
        guard AppLock.shared.locked else { hideCover(); return }
        showCover()
        if AppLock.shared.wantsPrompt { unlock() }
    }
}
