import UIKit
import WebKit

/// Instagram's own upload page, opened just to post something made in the app. It shares the login
/// and the tracker blocking. The person taps Instagram's real buttons and does the posting; the
/// app only answers "which file?" when its upload button is tapped.
final class UploadViewController: UIViewController {

    enum Kind {
        /// Stories exist only on the phone website, which accepts one picture and no video. So this
        /// page is loaded plainly, as the iPhone it is, without the rest of the app's Mac disguise.
        case story
        /// Video goes through the desktop site's uploader, the same site the rest of the app uses.
        case reel

        var hint: String {
            switch self {
            case .story: return "Tap your picture with the +. To tag someone, use Instagram\u{2019}s Aa button."
            case .reel: return "Tap +, then Post, then the select button."
            }
        }
    }

    private let kind: Kind
    private let media: URL
    private let rules: WKContentRuleList?
    private(set) var webView: WKWebView!
    var onClose: (() -> Void)?

    init(kind: Kind, media: URL, rules: WKContentRuleList?) {
        self.kind = kind
        self.media = media
        self.rules = rules
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { try? FileManager.default.removeItem(at: media) }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { onClose?() }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    /// Instagram's uploader opens a chosen video out of sight and waits for its first frame, but
    /// iPhones load only a video's size until it plays, so it waited forever. This plays it
    /// silently for that one frame. Only touches videos that aren't on the page.
    static let videoFix = WKUserScript(source: """
    (() => {
      const make = Document.prototype.createElement;
      Document.prototype.createElement = function (name, ...rest) {
        const el = make.call(this, name, ...rest);
        if (String(name).toLowerCase() === 'video') {
          el.addEventListener('loadedmetadata', () => {
            if (el.isConnected || !el.paused || el.readyState > 1 || !/^blob:/.test(el.currentSrc)) return;
            const muted = el.muted;
            el.muted = true;
            el.addEventListener('loadeddata', () => { el.pause(); el.muted = muted; }, { once: true });
            el.play().catch(() => {});
          }, { once: true });
        }
        return el;
      };
    })();
    """, injectionTime: .atDocumentStart, forMainFrameOnly: true)

    /// What Safari on an iPhone sends (Apple froze the system version in it).
    private static var phoneUserAgent: String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 Mobile/15E148 Safari/604.1"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Privacy.dataStoreID)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = kind == .reel ? [] : .all
        config.preferences.isFraudulentWebsiteWarningEnabled = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        if kind == .reel {
            config.userContentController.addUserScript(
                WKUserScript(source: Privacy.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        if kind == .reel { config.userContentController.addUserScript(Self.videoFix) }
        if Privacy.shieldsEnabled, let rules { config.userContentController.add(rules) }

        webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = kind == .story ? Self.phoneUserAgent : Privacy.userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        let hint = UILabel()
        hint.text = kind.hint
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = .white
        hint.numberOfLines = 2
        let close = UIButton(type: .system)
        close.setTitle("Close", for: .normal)
        close.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        close.tintColor = .white
        close.setContentCompressionResistancePriority(.required, for: .horizontal)
        close.setContentHuggingPriority(.required, for: .horizontal)
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        let bar = UIStackView(arrangedSubviews: [hint, close])
        bar.spacing = 12
        bar.alignment = .center
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            bar.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        // Fail closed, like the rest of the app: no blocking rules, no page.
        guard !Privacy.shieldsEnabled || rules != nil else {
            hint.text = "Privacy protection couldn't start, so nothing was loaded."
            return
        }
        webView.load(URLRequest(url: URL(string: "https://www.instagram.com/")!))
    }
}

extension UploadViewController: WKNavigationDelegate, WKUIDelegate {

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if !(action.targetFrame?.isMainFrame ?? true) { return .allow }
        return url.scheme?.lowercased() == "https" && Privacy.isInAppPage(url) ? .allow : .cancel
    }

    /// The one thing this screen is for: Instagram asks for a file and gets the one just made.
    @available(iOS 18.4, *)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let ours = Privacy.host(frame.securityOrigin.host, isWithin: "instagram.com")
        completionHandler(ours ? [media] : nil)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
}
