import UIKit
import LocalAuthentication

/// Optional lock: Face ID, with the phone passcode as backup. It hides the screen; it does not
/// encrypt the stored login. Use from the main thread only.
final class AppLock {
    static let shared = AppLock()
    static let enabledKey = "appLockEnabled", delayKey = "appLockDelay"
    /// Seconds away before it locks again, when nothing has been chosen.
    static let defaultDelay = 60

    private(set) var locked = false
    /// Ask by itself once per lock. Face ID's own prompt makes the app resign and become active
    /// again, so asking on every activation would loop after a cancel.
    private(set) var wantsPrompt = false
    private var awaySince: ContinuousClock.Instant? // keeps counting while the phone sleeps
    private var context: LAContext?

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    private var delay: Int { UserDefaults.standard.object(forKey: Self.delayKey) as? Int ?? Self.defaultDelay }

    private func lock() {
        locked = true
        wantsPrompt = true
    }

    func coldLaunch() {
        if enabled { lock() }
    }

    func leftApp() {
        // A prompt left open must not unlock anything later.
        context?.invalidate()
        context = nil
        guard enabled else { return }
        if locked || delay == 0 { lock() } else { awaySince = .now }
    }

    func returning() {
        if enabled, let since = awaySince, since.duration(to: .now) >= .seconds(delay) { lock() }
        awaySince = nil
    }

    func unlock(_ done: @escaping (_ unlocked: Bool, _ problem: String?) -> Void) {
        wantsPrompt = false
        authenticate("Unlock the app") { ok, problem in
            if ok { self.locked = false }
            done(ok, problem)
        }
    }

    /// Turning the lock on or off needs the same proof as opening it.
    func setEnabled(_ on: Bool, _ done: @escaping (_ problem: String?) -> Void) {
        authenticate(on ? "Turn on the app lock" : "Turn off the app lock") { ok, problem in
            if ok { UserDefaults.standard.set(on, forKey: Self.enabledKey) }
            done(problem)
        }
    }

    private func authenticate(_ reason: String, _ done: @escaping (Bool, String?) -> Void) {
        guard context == nil else { return } // a prompt is already up
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            let noPasscode = error?.code == LAError.passcodeNotSet.rawValue
            done(false, noPasscode ? "This iPhone has no passcode. Set one in the Settings app, then try again."
                                   : error?.localizedDescription ?? "This iPhone can't check who you are right now.")
            return
        }
        self.context = context
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async {
                let current = self.context === context // false if the app was left meanwhile
                if current { self.context = nil }
                done(ok && current, nil)
            }
        }
    }
}

/// The opaque cover: plain black in the app switcher, with an Unlock button when locked.
final class LockScreen: UIViewController {
    var onUnlock: (() -> Void)?
    private let button = UIButton(configuration: .filled())
    private let message = UILabel()

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black // fully opaque: nothing of the feed or DMs shows through
        button.setTitle("Unlock", for: .normal)
        button.isHidden = true
        button.addAction(UIAction { [weak self] _ in self?.onUnlock?() }, for: .touchUpInside)
        message.textColor = .secondaryLabel
        message.numberOfLines = 0
        message.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [button, message])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
        ])
    }

    func show(locked: Bool, problem: String? = nil) {
        loadViewIfNeeded()
        button.isHidden = !locked
        if !locked { message.text = nil }
        if let problem { message.text = problem }
    }
}
