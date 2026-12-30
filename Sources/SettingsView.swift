import SwiftUI

struct SettingsView: View {
    @State var shieldsEnabled: Bool
    let onShieldsChange: (Bool) -> Void
    let onFeedChange: () -> Void
    let onHideChange: () -> Void
    let onClearCache: (@escaping () -> Void) -> Void
    let onWipe: () -> Void
    let onHome: () -> Void
    let onLoginLink: (URL) -> Void

    @State private var confirmWipe = false
    @State private var cacheCleared = false
    @State private var alertsOn = Alerts.shared.enabled
    @State private var loginText = ""
    @State private var loginError = false
    @State private var lockOn = AppLock.shared.enabled
    @State private var lockProblem: String?
    @AppStorage(AppLock.delayKey) private var lockDelay = AppLock.defaultDelay
    @AppStorage("followingOnly") private var followingOnly = false
    @AppStorage(Skin.hideKey) private var hideExtras = true

    private func signIn() {
        guard let url = Privacy.loginLink(from: loginText) else { loginError = true; return }
        loginError = false
        onLoginLink(url)
    }

    private func setLock(_ on: Bool) {
        AppLock.shared.setEnabled(on) { problem in
            lockOn = AppLock.shared.enabled // only moves if you proved it's you
            lockProblem = problem
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Paste the log-in link from the email", text: $loginText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit(signIn)
                    HStack {
                        // Apple's paste button: reads the clipboard only when you tap it, with no prompt.
                        PasteButton(payloadType: String.self) { strings in
                            if let first = strings.first { loginText = first; signIn() }
                        }
                        .buttonBorderShape(.capsule)
                        .labelStyle(.titleAndIcon)
                        Spacer()
                        Button("Sign In", action: signIn)
                            .disabled(loginText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("Sign in with email link")
                } footer: {
                    Text(loginError
                         ? "That isn't an Instagram link. Copy the log-in link from Instagram's email and try again."
                         : "In Instagram's \"log in\" email, press and hold the button or link, tap Copy Link, then paste it here. You'll be signed in inside this app, not in Safari.")
                        .foregroundStyle(loginError ? .red : .secondary)
                }

                Section {
                    Toggle("Message & activity alerts", isOn: $alertsOn)
                        .onChange(of: alertsOn) { _, value in
                            Alerts.shared.enabled = value
                            if value { Alerts.shared.requestPermissionIfNeeded(); BackgroundCheck.schedule() }
                            Expiry.scheduleReminder()
                        }
                } footer: {
                    Text("Banners and an app-icon badge for new messages and activity — instantly while the app is open, and from occasional background checks (iOS decides when, usually a few times a day). Made on your phone; nothing is sent anywhere.")
                }

                Section {
                    Toggle("Following feed only", isOn: $followingOnly)
                        .onChange(of: followingOnly) { onFeedChange() }
                    Toggle("Hide suggested posts and ads", isOn: $hideExtras)
                        .onChange(of: hideExtras) { onHideChange() }
                } header: {
                    Text("Feed")
                } footer: {
                    Text("Home shows only people you follow, newest first. If Instagram stops supporting it, the normal feed opens instead. Hiding goes by Instagram\u{2019}s own \u{201C}Suggested for you\u{201D} and \u{201C}Sponsored\u{201D} labels.")
                }

                Section {
                    Toggle("Lock with Face ID", isOn: Binding(get: { lockOn }, set: { setLock($0) }))
                    if lockOn {
                        Picker("Lock after", selection: $lockDelay) {
                            Text("Immediately").tag(0)
                            Text("1 minute").tag(60)
                            Text("5 minutes").tag(300)
                            Text("15 minutes").tag(900)
                        }
                    }
                } header: {
                    Text("App lock")
                } footer: {
                    Text(lockProblem ?? "Asks for Face ID, or your passcode, when you open the app. It hides the screen; it doesn't encrypt your login.")
                        .foregroundStyle(lockProblem == nil ? Color.secondary : Color.red)
                }

                Section {
                    Toggle("Block trackers & logging", isOn: $shieldsEnabled)
                        .onChange(of: shieldsEnabled) { _, value in onShieldsChange(value) }
                } footer: {
                    Text("Blocks every outside tracker, plus Instagram's own activity-logging. Only turn off if something on Instagram stops working.")
                }

                Section("Always on") {
                    Label("Shows Instagram a desktop Safari browser. Only the story upload page says it\u{2019}s an iPhone", systemImage: "theatermasks")
                    Label("No advertising ID, no device ID, no analytics", systemImage: "person.crop.circle.badge.xmark")
                    Label("Location, camera & motion sensors blocked. The mic works only for voice messages, and asks first", systemImage: "location.slash")
                    Label("Outside links open in your browser, tracking stripped", systemImage: "link")
                    Label("Data sealed in this app, never shared with Safari", systemImage: "lock.shield")
                    Label("Screen hidden in the app switcher", systemImage: "eye.slash")
                }
                .font(.subheadline)

                Section {
                    DisclosureGroup {
                        ForEach(Health.checks, id: \.key) { check in
                            switch Health.state(check.key) {
                            case .working: Label(check.name, systemImage: "checkmark.circle.fill").tint(.green)
                            case .broken: Label("\(check.name): not working", systemImage: "exclamationmark.triangle.fill").tint(.orange)
                            case .unknown: Label("\(check.name): not checked yet", systemImage: "circle.dotted").tint(.secondary)
                            }
                        }
                        .font(.subheadline)
                    } label: {
                        let broken = Health.broken.count
                        Text(broken == 0 ? "Everything checked is working" : "\(broken) not working")
                    }
                } header: {
                    Text("Instagram check")
                } footer: {
                    Text("Instagram changes its website often. Each feature is checked as you use the app, and marked after three misses in a row. Results stay on this phone.")
                }

                if let expires = Expiry.date {
                    Section {
                        Label("Works until \(expires.formatted(date: .abbreviated, time: .shortened))", systemImage: "calendar")
                    } footer: {
                        Text("Renew it from your Mac with tools/renew.sh.")
                    }
                }

                Section {
                    Button("Back to Home Feed", action: onHome)
                    Button(cacheCleared ? "Cache cleared" : "Clear cache (stay signed in)") {
                        onClearCache { cacheCleared = true }
                    }
                    .disabled(cacheCleared)
                    Button("Erase everything from this app", role: .destructive) { confirmWipe = true }
                }
            }
            .navigationTitle("Privacy")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Erase all cookies, logins and cached data from this app? You'll need to log in again. (To also end the session on Instagram's side, use Log out inside Instagram first.)",
                                isPresented: $confirmWipe, titleVisibility: .visible) {
                Button("Erase everything", role: .destructive, action: onWipe)
            }
        }
    }
}
