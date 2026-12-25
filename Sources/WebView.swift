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
    /// Color sampled from the site's header, used to fill the status
    /// bar area so it blends seamlessly with the page.
    @Published var backdropColor: Color = .black
    @Published var backdropIsDark: Bool = true
    private var backdropRGB: (Int, Int, Int) = (0, 0, 0)

    func updateBackdrop(r: Int, g: Int, b: Int) {
        guard (r, g, b) != backdropRGB else { return }
        backdropRGB = (r, g, b)
        backdropColor = Color(red: Double(r) / 255,
                              green: Double(g) / 255,
                              blue: Double(b) / 255)
        let luminance = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
        backdropIsDark = luminance < 140
        let uiColor = UIColor(red: CGFloat(r) / 255,
                              green: CGFloat(g) / 255,
                              blue: CGFloat(b) / 255,
                              alpha: 1)
        webView?.backgroundColor = uiColor
        webView?.scrollView.backgroundColor = uiColor
    }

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

        // Sample the site header's background color and report it, so the
        // native backdrop behind the status bar matches the page exactly
        // (and follows along if the site switches theme). Main frame only.
        let colorScript = WKUserScript(
            source: """
            (function() {
              function bgOf(el) {
                while (el) {
                  var c = getComputedStyle(el).backgroundColor;
                  var m = c && c.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);
                  if (m && (m[4] === undefined || parseFloat(m[4]) > 0)) {
                    return m[1] + ',' + m[2] + ',' + m[3];
                  }
                  el = el.parentElement;
                }
                return null;
              }
              function report() {
                var c = null;
                var el = document.elementFromPoint(Math.floor(innerWidth / 2), 4);
                if (el) c = bgOf(el);
                if (!c && document.body) c = bgOf(document.body);
                if (c && window.webkit && window.webkit.messageHandlers.bgcolor) {
                  window.webkit.messageHandlers.bgcolor.postMessage(c);
                }
              }
              report();
              document.addEventListener('DOMContentLoaded', report);
              window.addEventListener('load', report);
              setInterval(report, 1000);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(colorScript)
        config.userContentController.add(context.coordinator, name: "bgcolor")

        // Remove the site's 午夜版 / 午夜TV entries and sections from the
        // page: nav items, menu entries, category chips, and whole
        // content sections headed by those labels. Runs on load and on
        // every DOM change (the site is a SPA). Main frame only.
        let filterScript = WKUserScript(
            source: """
            (function() {
              var KEY = /午夜版|午夜\\s*TV/i;
              var HREF_KEY = /wuye|midnight/i;
              function text(el) {
                return (el.textContent || '').replace(/\\s+/g, '').trim();
              }
              function hide(el) {
                if (!el || el.dataset.kubbHidden) return;
                el.dataset.kubbHidden = '1';
                el.style.setProperty('display', 'none', 'important');
              }
              function containerOf(el) {
                var target = el, p = el.parentElement;
                while (p && p !== document.body) {
                  if (text(p).length > 24) break;
                  target = p;
                  p = p.parentElement;
                }
                return target;
              }
              function hideSectionBody(target) {
                var parent = target.parentElement;
                if (!parent) return;
                // <section><header>午夜版</header><div>grid</div></section>
                if (parent.children.length === 2 &&
                    parent.firstElementChild &&
                    (parent.firstElementChild === target ||
                     parent.firstElementChild.contains(target))) {
                  hide(parent);
                  return;
                }
                // Header and grid as siblings: hide following content
                // blocks (image grid / "more" row), stop at next heading.
                var next = target.nextElementSibling, hops = 0;
                while (next && hops < 2) {
                  var t = text(next);
                  var isContent = next.querySelector('img') && t.length > 30;
                  var isMore = t.length <= 10 && /更多|查看全部|全部/.test(t);
                  if (!isContent && !isMore) break;
                  var after = next.nextElementSibling;
                  hide(next);
                  next = after;
                  hops++;
                }
              }
              function scan() {
                if (!document.body) return;
                var nodes = document.querySelectorAll(
                  'a, li, button, div, span, p, h1, h2, h3, h4, section, article');
                for (var i = 0; i < nodes.length; i++) {
                  var el = nodes[i];
                  if (el.dataset.kubbHidden) continue;
                  var t = text(el);
                  var hit = t && t.length <= 16 && KEY.test(t);
                  if (!hit && el.tagName === 'A' && el.href && HREF_KEY.test(el.href)) {
                    hit = true;
                  }
                  if (!hit) continue;
                  var target = containerOf(el);
                  hide(target);
                  hideSectionBody(target);
                }
              }
              var timer = null;
              function schedule() {
                if (timer) return;
                timer = setTimeout(function() { timer = null; scan(); }, 300);
              }
              scan();
              document.addEventListener('DOMContentLoaded', scan);
              window.addEventListener('load', scan);
              new MutationObserver(schedule).observe(document.documentElement, {
                childList: true, subtree: true
              });
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(filterScript)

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
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "bgcolor")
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
        // MARK: - Header color (backdrop behind the status bar)

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? String else { return }
            switch message.name {
            case "playback":
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = (body == "play")
                }
            case "bgcolor":
                let parts = body.split(separator: ",").compactMap { Int($0) }
                guard parts.count == 3 else { return }
                DispatchQueue.main.async { [weak model] in
                    model?.updateBackdrop(r: parts[0], g: parts[1], b: parts[2])
                }
            default:
                break
            }
        }
    }
}
