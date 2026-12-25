import SwiftUI
import WebKit
import UIKit

/// Holds the web view and the home URL so the SwiftUI layer can drive it
/// (go home / reload / change domain / clear cache).
final class WebViewModel: ObservableObject {
    static let defaultHome = "https://www.kubb.tv"
    private static let homeKey = "homeURL"

    @Published var progress: Double = 0
    @Published var isLoading: Bool = false

    weak var webView: WKWebView?

    var homeURLString: String {
        get { UserDefaults.standard.string(forKey: Self.homeKey) ?? Self.defaultHome }
        set { UserDefaults.standard.set(newValue, forKey: Self.homeKey) }
    }

    var homeURL: URL {
        URL(string: homeURLString) ?? URL(string: Self.defaultHome)!
    }

    var homeHost: String {
        homeURL.host ?? "www.kubb.tv"
    }

    func loadHome() {
        webView?.load(URLRequest(url: homeURL))
    }

    func reload() {
        webView?.reload()
    }

    /// Accept "kubb.tv", "www.kubb.tv" or a full URL; store a normalized form.
    func changeHome(to raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        if !s.contains("://") { s = "https://" + s }
        guard let url = URL(string: s), url.host != nil else { return }
        homeURLString = s
        loadHome()
    }

    /// Clear cached files but keep cookies so the login state survives.
    func clearCache() {
        var types = WKWebsiteDataStore.allWebsiteDataTypes()
        types.remove(WKWebsiteDataTypeCookies)
        WKWebsiteDataStore.default().removeData(
            ofTypes: types,
            modifiedSince: Date(timeIntervalSince1970: 0)
        ) { [weak self] in
            DispatchQueue.main.async { self?.reload() }
        }
    }
}

struct WebView: UIViewRepresentable {
    @ObservedObject var model: WebViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default() // persistent: keeps login state

        // Report play/pause so the screen stays awake while watching.
        // Injected into all frames: the player may live in an iframe.
        let script = WKUserScript(
            source: """
            (function() {
              function notify(s) {
                if (window.webkit && window.webkit.messageHandlers.playback) {
                  window.webkit.messageHandlers.playback.postMessage(s);
                }
              }
              document.addEventListener('play', function() { notify('play'); }, true);
              document.addEventListener('pause', function() { notify('pause'); }, true);
              document.addEventListener('ended', function() { notify('pause'); }, true);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(script)
        config.userContentController.add(context.coordinator, name: "playback")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.alwaysBounceVertical = true
        // SwiftUI already insets the web view below the status bar;
        // stop UIKit from adding a second inset inside the scroll view.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        // Mobile Safari UA so the site serves its phone layout.
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator,
                          action: #selector(Coordinator.pullToRefresh),
                          for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        context.coordinator.refreshControl = refresh

        context.coordinator.progressObservation = webView.observe(\.estimatedProgress) { [weak model] view, _ in
            DispatchQueue.main.async {
                model?.progress = view.estimatedProgress
                model?.isLoading = view.isLoading
            }
        }

        model.webView = webView
        webView.load(URLRequest(url: model.homeURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "playback")
        coordinator.progressObservation?.invalidate()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let model: WebViewModel
        var progressObservation: NSKeyValueObservation?
        weak var refreshControl: UIRefreshControl?

        init(model: WebViewModel) {
            self.model = model
        }

        @objc func pullToRefresh() {
            model.webView?.reload()
        }

        // MARK: - Popup handling
        // New-window navigations (target=_blank / window.open): same-site
        // links load in place; cross-site popups are ads and get dropped.

        private func isHomeSite(_ url: URL) -> Bool {
            guard let host = url.host else { return false }
            let home = model.homeHost
            return host == home || host.hasSuffix("." + home)
                || home.hasSuffix("." + host)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame == nil,
               let url = navigationAction.request.url {
                if isHomeSite(url) {
                    webView.load(URLRequest(url: url))
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, isHomeSite(url) {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            refreshControl?.endRefreshing()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            refreshControl?.endRefreshing()
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            refreshControl?.endRefreshing()
        }

        // MARK: - Playback state (keep screen awake while watching)

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "playback",
                  let state = message.body as? String else { return }
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = (state == "play")
            }
        }
    }
}
