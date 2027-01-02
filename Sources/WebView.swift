import SwiftUI
import WebKit
import UIKit
import MediaPlayer
import AVFoundation

/// Identifiable wrapper so SwiftUI can present a share sheet for a file.
struct ShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// Holds the web view and the home URL so the SwiftUI layer can drive it
/// (go home / reload / change domain / clear cache).
final class WebViewModel: ObservableObject {
    static let defaultHome = "https://www.kubb.tv"
    private static let homeKey = "homeURL"

    @Published var progress: Double = 0
    @Published var isLoading: Bool = false
    /// Loading overlay shown while the page is blank (launch / home /
    /// refresh), faded out once page content is present.
    @Published var showSplash: Bool = true
    /// Menu sheet, opened by the floating button or by tapping the
    /// star that replaces the site's center VIP tab.
    @Published var showMenu: Bool = false
    /// Transient native toast (diagnostic export feedback etc.).
    @Published var toastText: String?
    /// File pending system share sheet (diagnostic export).
    @Published var shareFile: ShareFile?
    private var toastWork: DispatchWorkItem?
    private var splashTimeout: DispatchWorkItem?

    func showToast(_ text: String, seconds: Double = 4) {
        DispatchQueue.main.async {
            self.toastText = text
            self.toastWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.toastText = nil
            }
            self.toastWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + seconds, execute: work)
        }
    }

    func beginLoading() {
        showSplash = true
        splashTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideSplash() }
        splashTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    func hideSplash() {
        splashTimeout?.cancel()
        if showSplash { showSplash = false }
    }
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

    /// Home setting may hold several domains separated by commas;
    /// the first is primary, the rest are failover mirrors tried in
    /// order when the primary cannot be reached.
    var domainList: [URL] {
        let parts = homeURLString.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let urls = parts.compactMap { URL(string: $0) }
        return urls.isEmpty ? [URL(string: Self.defaultHome)!] : urls
    }

    var homeURL: URL { domainList[0] }

    var homeHost: String {
        homeURL.host ?? "www.kubb.tv"
    }

    private var domainAttempt = 0
    private var loadingHome = false

    func loadHome() {
        beginLoading()
        domainAttempt = 0
        loadingHome = true
        webView?.load(URLRequest(url: domainList[0]))
    }

    /// Called when a home load fails; tries the next mirror domain.
    /// Returns true if a failover load was started.
    func tryNextDomain() -> Bool {
        guard loadingHome, domainAttempt + 1 < domainList.count else { return false }
        domainAttempt += 1
        webView?.load(URLRequest(url: domainList[domainAttempt]))
        return true
    }

    func noteLoadFinished() {
        loadingHome = false
        applyPendingSeek()
    }

    // MARK: - Ad filter toggle (safety valve if a rule misfires)

    @Published var adFilterEnabled: Bool =
        UserDefaults.standard.object(forKey: "adFilterEnabled") as? Bool ?? true

    func toggleAdFilter() {
        adFilterEnabled.toggle()
        UserDefaults.standard.set(adFilterEnabled, forKey: "adFilterEnabled")
        let value = adFilterEnabled ? "on" : "off"
        webView?.evaluateJavaScript(
            "try{localStorage.setItem('kubbAdFilter','\(value)');}catch(e){}"
        ) { [weak self] _, _ in
            DispatchQueue.main.async { self?.reload() }
        }
    }

    // MARK: - Mobile / desktop page switch
    //
    // Default stays the mobile page (layout built for the phone).
    // Desktop mode swaps in a Mac Safari UA for users who find the
    // mobile list incomplete; the viewport script below scales the
    // wide desktop layout down to the phone width.

    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // Three page modes (v1.0.39, after the user returned real
    // desktop DOM structure files): desktop data reflowed to a
    // phone layout (default), the site's own mobile page, and
    // the raw desktop page with free pinch zoom. The reflow
    // mode carries a UA marker the injected scripts key off;
    // the site only sees a Macintosh UA either way.
    enum PageMode: Int {
        case desktopReflow = 0
        case mobile = 1
        case desktopRaw = 2
    }

    // v1.0.40: upgrading installs may carry a stale/raw mode
    // choice and land on the un-reflowed desktop page (user
    // screenshot: 6-column list, reflow never applied). Force
    // the reflow mode once on upgrade; later user switches
    // persist normally.
    private static func initialPageMode() -> PageMode {
        let d = UserDefaults.standard
        if d.integer(forKey: "kubbModeMig") < 40 {
            d.set(40, forKey: "kubbModeMig")
            d.set(PageMode.desktopReflow.rawValue,
                  forKey: "kubbPageMode")
            return .desktopReflow
        }
        return PageMode(rawValue:
            d.object(forKey: "kubbPageMode") as? Int ?? 0)
            ?? .desktopReflow
    }

    @Published var pageMode: PageMode = initialPageMode()

    /// Menu diagnostic: current mode + whether the reflow
    /// stylesheet/viewport are actually live on the page.
    @Published var reflowDiag: String = "重排诊断：待检测"

    /// Single source for the reflow stylesheet: the
    /// document-start user script and the native enforcement
    /// below both inject exactly this text.
    static let reflowCSS = """
html,body{min-width:0!important;overflow-x:hidden!important;}
body{font-size:14px!important;}
div,section,aside,main,header,footer,nav,ul,ol,table,iframe{max-width:100%!important;box-sizing:border-box;}
img,video{max-width:100%!important;}
.root-container{width:100%!important;}
.container{width:100%!important;max-width:100%!important;padding-left:10px!important;padding-right:10px!important;box-sizing:border-box;}
.container.list{width:100%!important;}
.container.row-2,.container.slug-short{height:auto!important;min-height:0!important;}
.top-nav.fixed{position:fixed!important;top:0!important;left:0!important;width:100%!important;min-width:0!important;height:52px!important;}
.top-nav-shadow.fixed{width:100%!important;height:52px!important;}
.top-nav .inner{overflow-x:auto!important;-webkit-overflow-scrolling:touch;scrollbar-width:none;}
.top-nav .inner>*{flex:0 0 auto;}
.top-nav .logo-link img,.top-nav img[width="200px"]{width:104px!important;height:auto!important;}
app-dn-search-input{flex:1 1 auto!important;min-width:110px!important;}
#search-input{width:100%!important;}
.dn-slider-main-container,.sliders.subindex-slider .dn-slider-main-container{height:210px!important;min-height:0!important;}
.dn-slider,.sliders.subindex-slider .dn-slider{min-height:0!important;height:100%!important;width:100%!important;}
.dn-slider-image-placeholder{width:100%!important;height:100%!important;}
.dn-slider-image-placeholder img{width:100%!important;height:100%!important;object-fit:cover;}
.dn-slider-preview-hitbox{left:0!important;width:100%!important;}
app-vertical-navbar.ver-nav-width{position:sticky!important;top:52px!important;z-index:9990;width:100%!important;height:auto!important;}
.vertical-ctn{position:static!important;width:100%!important;height:auto!important;padding:4px 6px!important;background:#090b21!important;flex-direction:row!important;overflow-x:auto!important;-webkit-overflow-scrolling:touch;scrollbar-width:none;}
.vertical-nav-fixed,.vertical-nav-scroll,.vertical-nav-scroll-inner,.vertical-nav-bottom{display:flex!important;flex-direction:row!important;flex:0 0 auto!important;overflow:visible!important;padding:0!important;direction:ltr!important;background:transparent!important;}
.vertical-nav-bottom:before{display:none!important;}
.vertical-ctn .nav-item{flex:0 0 auto;padding:8px 10px!important;font-size:15px!important;line-height:20px!important;}
.vertical-ctn .nav-icon{width:18px!important;height:18px!important;font-size:18px!important;margin-right:4px!important;}
.vertical-ctn .nav-badge{margin-left:4px!important;}
app-nav-panel.hor-nav-width{position:static!important;width:100%!important;height:auto!important;padding-left:0!important;}
.hor-nav-width{padding-left:0!important;}
.sec1,.sec2,.sec3,.sec4{margin-left:0!important;width:auto!important;max-width:100%!important;height:auto!important;}
.v-place{display:grid!important;grid-template-columns:repeat(3,minmax(0,1fr))!important;column-gap:8px!important;row-gap:12px!important;width:100%!important;margin-left:0!important;min-height:0!important;justify-content:start!important;}
.v-c{width:100%!important;height:auto!important;}
.video-teaser .v-content.list{width:100%!important;height:auto!important;aspect-ratio:216/309;}
.video-teaser .v-content{min-height:0!important;}
.video-teaser .poster{width:100%!important;height:100%!important;object-fit:cover;}
.video-teaser .title-box{padding:6px 2px!important;}
.video-teaser .title-box .title{width:auto!important;}
.video-teaser .title-box a{font-size:14px!important;}
.v-c:hover .teaser-detail.new{width:100%!important;height:auto!important;left:0!important;top:auto!important;}
#filterDiv{width:100%!important;height:auto!important;}
.medias-selector-container,.medias-selector-expandable-tabs{margin-bottom:10px!important;}
.medias-selector-container .panel,.medias-selector-expandable-tabs .panel{display:flex!important;flex-wrap:nowrap!important;overflow-x:auto!important;-webkit-overflow-scrolling:touch;padding-bottom:4px!important;scrollbar-width:none;}
.medias-selector-container button,.medias-selector-expandable-tabs button{min-width:0!important;width:auto!important;flex:0 0 auto;height:34px!important;padding:4px 10px!important;font-size:14px!important;white-space:nowrap;}
.medias-selector-container .panel.float-panel,.medias-selector-expandable-tabs .panel.float-panel{width:calc(100vw - 24px)!important;right:0!important;}
.tabs{display:flex!important;overflow-x:auto!important;-webkit-overflow-scrolling:touch;scrollbar-width:none;}
.tabs .tab{flex:0 0 auto;white-space:nowrap;}
.aa-videoplayer-wrap{width:100%!important;height:auto!important;aspect-ratio:16/9;margin-left:0!important;}
aa-videoplayer{width:100%!important;height:100%!important;}
.video-container{width:100%!important;}
.video-container .video-box{width:100%!important;height:100%!important;}
.video-container.small{width:72vw!important;height:auto!important;aspect-ratio:16/9;right:8px!important;bottom:76px!important;}
.player-media-list{width:85vw!important;right:-85vw!important;}
.player-media-list.show{right:0!important;}
.n-media{width:100%!important;margin-bottom:14px!important;}
.n-media .n-media-list{display:flex!important;flex-wrap:wrap!important;}
.n-media .n-media-list app-media-button{width:calc(25% - 6px)!important;margin:0 3px 6px!important;}
.n-media .n-media-list .media-button{width:100%!important;height:44px!important;padding:6px 2px!important;}
.n-media .n-media-list .media-button.wide{width:100%!important;}
app-sidebar-related-videos,.video-detail{width:100%!important;}
.dn-dialog,.dialog,.modal-dialog{max-width:94vw!important;}
.you-chat{max-width:100vw!important;}
table{display:block;overflow-x:auto;-webkit-overflow-scrolling:touch;}
/* v1.0.41: device diagnostic (home, desktop-reflow) proved the
   sheet IS applied (viewport device-width, top-nav 52px,
   slider 210px, channel strip horizontal) but the site's
   fixed-width containers survive: .container 1270px,
   app-nav-panel 1340px, .sec2/.header/.content/.rec-slider
   1250px, cards 411px in a 3-col grid of a 1270px box,
   scrollW 1270 on a 402px screen. Site rules win via
   !important and/or Angular encapsulation specificity, and
   min-width beats our max-width. Counter with min-width:0
   everywhere plus repeated-class boosted selectors. */
html,body{width:100%!important;max-width:100%!important;}
html body *{min-width:0!important;}
html body div,html body section,html body aside,html body main,html body header,html body footer,html body nav,html body ul,html body ol,html body table,html body iframe{max-width:100%!important;}
html body .container.container.container{width:100%!important;max-width:100%!important;min-width:0!important;margin-left:0!important;margin-right:0!important;}
html body app-nav-panel.hor-nav-width.hor-nav-width{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .sec1.sec1,html body .sec2.sec2,html body .sec3.sec3,html body .sec4.sec4{width:100%!important;max-width:100%!important;min-width:0!important;margin-left:0!important;}
html body .header.header,html body .content.content{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .v-place.v-place{width:100%!important;max-width:100%!important;min-width:0!important;margin-left:0!important;}
html body .v-c.v-c{width:auto!important;max-width:100%!important;min-width:0!important;}
html body .video-teaser .v-content.v-content{width:100%!important;max-width:100%!important;height:auto!important;min-height:0!important;aspect-ratio:216/309;}
html body .top-nav .inner.inner{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .sidenav-outer-container.sidenav-outer-container{width:100%!important;max-width:100%!important;min-width:0!important;left:0!important;}
html body .new-banner-header.new-banner-header{left:10px!important;max-width:60vw!important;}
html body .new-banner-block.new-banner-block{left:auto!important;right:8px!important;width:72vw!important;max-width:72vw!important;min-width:0!important;}
html body .banner-slider-container.banner-slider-container{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .rec-slider.rec-slider{width:100%!important;max-width:100%!important;min-width:0!important;overflow-x:auto!important;-webkit-overflow-scrolling:touch;scrollbar-width:none;}
html body .rec-track.rec-track{width:max-content!important;max-width:none!important;min-width:0!important;}
html body .new-svideo-container.new-svideo-container{width:78vw!important;max-width:78vw!important;min-width:0!important;flex:0 0 auto!important;}
html body .new-svideo-block.new-svideo-block,html body .new-svideo-block .box.box{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .new-svideo-block .image-content.image-content{width:100%!important;max-width:100%!important;height:auto!important;aspect-ratio:16/9;}
html body .nav-btn.next{right:0!important;left:auto!important;}
/* v1.0.42: v1.0.41 device diagnostic + screenshot: scrollW
   fixed to 402, but every home section container still sits
   at x=200 with width 137px (402-200-65): the site sizes
   .container as calc(100% - 265px) with a 200px left margin
   for the old fixed rail, and percentage widths resolve
   against the inline Angular host elements, so width:100%
   never became full width. The 3-col grid then lived in a
   117px box: 34px cards, vertical titles, content pushed
   right. Fix with viewport units (immune to parent %) and
   explicit left/margin reset on hosts and containers. */
html body app-index,html body app-recommended-news,html body app-classified-top-videos,html body app-nav-panel{display:block!important;width:100vw!important;max-width:100vw!important;margin-left:0!important;margin-right:0!important;}
html body .container.container.container{width:100vw!important;max-width:100vw!important;margin-left:0!important;margin-right:0!important;left:0!important;transform:none!important;}
html body .outer.outer{width:100vw!important;max-width:100vw!important;margin-left:0!important;}
html body .header.header,html body .content.content,html body .v-place.v-place{width:100%!important;max-width:100%!important;margin-left:0!important;}
html body .v-place.v-place{grid-template-columns:repeat(3,minmax(0,1fr))!important;column-gap:8px!important;}
html body .v-c.v-c{width:100%!important;max-width:100%!important;min-width:0!important;}
html body .video-teaser .title-box .title{white-space:nowrap!important;overflow:hidden!important;text-overflow:ellipsis!important;}
html body .video-teaser .title-box a{white-space:nowrap!important;overflow:hidden!important;text-overflow:ellipsis!important;display:block!important;}
/* Horizontal poster sliders: cards were shrink-to-fit at
   poster intrinsic width (1448px) inside a max-content
   track. Pin them to ~1/3 viewport so three show. */
html body .rec-track .v-c.v-c{width:31vw!important;max-width:31vw!important;flex:0 0 auto!important;}
html body .rec-track .title-box{width:100%!important;max-width:100%!important;}
/* Banner slider boxes were flex-shrunk to 23px strips. */
html body .banner-box.banner-box{flex:0 0 70vw!important;width:70vw!important;max-width:70vw!important;}
html body .new-banner-block.new-banner-block{width:calc(100vw - 16px)!important;max-width:calc(100vw - 16px)!important;right:8px!important;}
/* Top nav: three fixed 127px boxes squeezed icons to 10px.
   Let boxes size to content, search takes the slack. */
html body .top-nav .box.box{width:auto!important;flex:0 0 auto!important;}
html body .top-nav .box.moveable{flex:1 1 auto!important;min-width:0!important;}
"""

    static var reflowCSSLiteral: String {
        let data = try? JSONSerialization.data(
            withJSONObject: [reflowCSS])
        guard let data,
              var text = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        text.removeFirst()
        text.removeLast()
        return text
    }

    /// Native enforcement (v1.0.40): the UA-keyed user script
    /// alone left the device on the raw 1280 layout, so after
    /// every load re-assert viewport + stylesheet from native
    /// code (mode-checked here, not by UA marker) and report
    /// the live state into the menu diagnostic row.
    func applyReflowNative() {
        guard pageMode == .desktopReflow else {
            reflowDiag = "重排诊断：当前档位不用重排"
            return
        }
        let js = """
        (function() {
          if (!document.head) return 'no-head';
          var all = document.querySelectorAll(
            'meta[name="viewport"]');
          var m = all.length ? all[0] : null;
          for (var i = 1; i < all.length; i++) {
            all[i].parentNode.removeChild(all[i]);
          }
          if (!m) {
            m = document.createElement('meta');
            m.name = 'viewport';
          }
          if (m.parentNode !== document.head) {
            document.head.appendChild(m);
          }
          var want = 'width=device-width, initial-scale=1, ' +
            'user-scalable=yes';
          if (m.getAttribute('content') !== want) {
            m.setAttribute('content', want);
          }
          var st = document.getElementById('kubb-desktop-reflow');
          if (!st) {
            st = document.createElement('style');
            st.id = 'kubb-desktop-reflow';
            document.head.appendChild(st);
          }
          st.textContent = \(Self.reflowCSSLiteral);
          var c = document.querySelector('.container');
          return 'w=' + window.innerWidth +
            ' scrollW=' +
            document.documentElement.scrollWidth +
            ' containerW=' +
            (c ? Math.round(c.getBoundingClientRect().width)
               : -1);
        })();
        """
        webView?.evaluateJavaScript(js) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.reflowDiag =
                        "重排诊断：注入失败 \(error.localizedDescription)"
                } else {
                    self.reflowDiag =
                        "重排诊断：已生效 · \(result as? String ?? "?")"
                }
            }
        }
    }

    var desktopMode: Bool { pageMode != .mobile }
    var rawDesktop: Bool { pageMode == .desktopRaw }

    var userAgent: String {
        switch pageMode {
        case .mobile: return Self.mobileUA
        case .desktopRaw: return Self.desktopUA
        case .desktopReflow: return Self.desktopUA + " KubbReflow/1"
        }
    }

    func toggleDesktopMode() {
        pageMode = PageMode(rawValue: (pageMode.rawValue + 1) % 3)
            ?? .desktopReflow
        UserDefaults.standard.set(pageMode.rawValue,
                                  forKey: "kubbPageMode")
        webView?.customUserAgent = userAgent
        applyZoomLimits()
        // Sync login state across the m/www hosts first, then
        // reload so the site re-serves the page in the other
        // layout already logged in.
        captureCredential { [weak self] in
            self?.writeDesktopCredential { [weak self] in
            self?.syncLoginCookies { [weak self] in
                guard let self else { return }
                if self.webView?.url != nil {
                    self.reload()
                } else {
                    self.loadHome()
                }
            }
            }
        }
    }

    // MARK: - Login sync between mobile (m) and desktop (www)
    //
    // Both modes share one WKWebsiteDataStore, but the mobile
    // page lives on the m host and the desktop page on www.
    // Host-only cookies and localStorage are isolated per host,
    // so logging in on one side used to leave the other logged
    // out. Fix: copy cookies between sibling hosts via
    // WKHTTPCookieStore (reads HttpOnly too), and mirror
    // localStorage through a canonical snapshot captured on
    // each page load and seeded into the other host (with one
    // reload) when it is newer. Logout propagates the same way:
    // cookie names / storage keys that vanish on one side are
    // removed on the other.

    private func baseDomain(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix(".") { h.removeFirst() }
        for prefix in ["www.", "m."] where h.hasPrefix(prefix) {
            h.removeFirst(prefix.count)
            break
        }
        return h
    }

    /// Sibling hosts that must share login state: for every
    /// configured domain, its bare, www and m variants.
    private var loginSyncHosts: [String] {
        var hosts: [String] = []
        for url in domainList {
            guard let host = url.host else { continue }
            let base = baseDomain(host)
            for variant in [base, "www." + base, "m." + base]
            where !hosts.contains(variant) {
                hosts.append(variant)
            }
        }
        return hosts
    }

    private func isLoginSyncHost(_ host: String) -> Bool {
        loginSyncHosts.contains(host.lowercased())
    }

    func syncLoginCookies(completion: @escaping () -> Void = {}) {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let hosts = loginSyncHosts
        store.getAllCookies { [weak self] cookies in
            guard let self else { completion(); return }
            func norm(_ domain: String) -> String {
                var d = domain.lowercased()
                if d.hasPrefix(".") { d.removeFirst() }
                return d
            }
            let relevant = cookies.filter { cookie in
                let d = norm(cookie.domain)
                return hosts.contains(d)
                    || hosts.contains { d == self.baseDomain($0) }
            }
            // Deletion tracking: names seen on a host last time
            // but gone now (logout) get deleted on siblings.
            let seenKey = "kubbCookieSeen"
            let seen = UserDefaults.standard
                .dictionary(forKey: seenKey) as? [String: [String]] ?? [:]
            var current: [String: [String]] = [:]
            for host in hosts {
                current[host] = relevant
                    .filter { norm($0.domain) == host }
                    .map { $0.name }
            }
            let group = DispatchGroup()
            if !seen.isEmpty {
                for host in hosts {
                    let removed = Set(seen[host] ?? [])
                        .subtracting(current[host] ?? [])
                    for name in removed {
                        for cookie in relevant
                        where cookie.name == name
                            && norm(cookie.domain) != host
                            && hosts.contains(norm(cookie.domain)) {
                            group.enter()
                            store.delete(cookie) { group.leave() }
                        }
                    }
                }
            }
            // Copy each host-only cookie to the sibling hosts.
            for cookie in relevant {
                let domain = norm(cookie.domain)
                // Parent-domain cookies already reach both sides.
                guard hosts.contains(domain) else { continue }
                for target in hosts where target != domain
                    && self.baseDomain(target) == self.baseDomain(domain) {
                    let exists = relevant.contains {
                        norm($0.domain) == target
                            && $0.name == cookie.name
                            && $0.path == cookie.path
                            && $0.value == cookie.value
                    }
                    if exists { continue }
                    var props: [HTTPCookiePropertyKey: Any] = [
                        .name: cookie.name,
                        .value: cookie.value,
                        .domain: target,
                        .path: cookie.path.isEmpty ? "/" : cookie.path,
                    ]
                    if let expires = cookie.expiresDate {
                        props[.expires] = expires
                    }
                    if cookie.isSecure { props[.secure] = "TRUE" }
                    if let copy = HTTPCookie(properties: props) {
                        group.enter()
                        store.setCookie(copy) { group.leave() }
                    }
                }
            }
            UserDefaults.standard.set(current, forKey: seenKey)
            group.notify(queue: .main) { completion() }
        }
    }


    // MARK: - Credential bridge (v1.0.36 root-cause fix)
    //
    // The two sides do NOT share a credential format, so the
    // v1.0.35 verbatim cookie/localStorage copy could never log
    // the other side in (verified in the site JS bundles):
    // - Mobile (m, Vue): user object in localStorage "user"
    //   (and host-only cookie iyfUserInfo); token string is
    //   user.token.token, uid is user.token.uid.
    // - Desktop (www, Angular): reads cookie "dna_temp"
    //   (query-string: token=...&__t=...) on the parent domain
    //   and cookie "autologin" (autoKey); it never reads
    //   localStorage "user" or iyfUserInfo.
    // Bridge: capture the token from whichever side has it,
    // write dna_temp/autologin parent-domain cookies for the
    // desktop side, and seed localStorage "user" for the
    // mobile side. Arrival on a side whose credential is
    // missing/stale writes it and reloads once.

    @Published var loginDiag: String = "登录诊断：待检测"
    private var bridgeReloadStamp: String = ""

    private var bridgeToken: String {
        get { UserDefaults.standard.string(forKey: "kubbBridgeToken") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "kubbBridgeToken") }
    }
    private var bridgeUID: String {
        get { UserDefaults.standard.string(forKey: "kubbBridgeUID") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "kubbBridgeUID") }
    }
    private var bridgeAutoKey: String {
        get { UserDefaults.standard.string(forKey: "kubbBridgeAutoKey") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "kubbBridgeAutoKey") }
    }

    private func parseQueryCookie(_ value: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in value.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            out[String(kv[0])] = String(kv[1])
                .removingPercentEncoding ?? String(kv[1])
        }
        return out
    }

    /// Capture token from current page (mobile LS user) and
    /// from cookies (desktop dna_temp/autologin, mobile
    /// iyfUserInfo). Updates diagnostics; never logs values.
    func captureCredential(completion: @escaping () -> Void = {}) {
        let host = webView?.url?.host ?? "-"
        let js = "(function(){try{var u=localStorage.getItem('user');var o={ls:localStorage.length,hasUser:!!u};if(u){var j=JSON.parse(u);if(j&&j.token){o.token=j.token.token||'';o.uid=String(j.token.uid||j.id||'');o.auto=j.autoLoginKey||j.autoKey||'';}}return JSON.stringify(o);}catch(e){return JSON.stringify({ls:-1,hasUser:false});}})()"
        let finish: ([String: Any]) -> Void = { [weak self] info in
            guard let self else { completion(); return }
            let store = WKWebsiteDataStore.default().httpCookieStore
            store.getAllCookies { [weak self] cookies in
                guard let self else { completion(); return }
                let hosts = self.loginSyncHosts
                let relevant = cookies.filter {
                    let d = $0.domain.lowercased()
                        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    return hosts.contains(d)
                        || hosts.contains { d == self.baseDomain($0) }
                }
                var source = ""
                if let t = info["token"] as? String, !t.isEmpty {
                    self.bridgeToken = t
                    if let uid = info["uid"] as? String, !uid.isEmpty {
                        self.bridgeUID = uid
                    }
                    if let auto = info["auto"] as? String, !auto.isEmpty {
                        self.bridgeAutoKey = auto
                    }
                    source = "手机凭证已捕获"
                }
                var hasDna = false, hasAuto = false
                for cookie in relevant {
                    if cookie.name == "dna_temp" {
                        let q = self.parseQueryCookie(cookie.value)
                        if let t = q["token"], !t.isEmpty {
                            hasDna = true
                            if source.isEmpty {
                                self.bridgeToken = t
                                source = "电脑凭证已捕获"
                            }
                        }
                    }
                    if cookie.name == "autologin", !cookie.value.isEmpty {
                        hasAuto = true
                        if self.bridgeAutoKey.isEmpty {
                            self.bridgeAutoKey = cookie.value
                        }
                    }
                    if cookie.name == "iyfUserInfo", source.isEmpty,
                       let data = (cookie.value.removingPercentEncoding
                           ?? cookie.value).data(using: .utf8),
                       let obj = try? JSONSerialization
                           .jsonObject(with: data) as? [String: Any],
                       let tok = obj["token"] as? [String: Any],
                       let t = tok["token"] as? String, !t.isEmpty {
                        self.bridgeToken = t
                        if let uid = tok["uid"] { self.bridgeUID = "\(uid)" }
                        source = "手机凭证已捕获"
                    }
                }
                let lsCount = info["ls"] as? Int ?? -1
                let hasUser = info["hasUser"] as? Bool ?? false
                let state = source.isEmpty
                    ? (self.bridgeToken.isEmpty ? "无凭证" : "凭证已保存")
                    : source
                DispatchQueue.main.async {
                    self.loginDiag = "登录诊断：\(host) · cookie \(relevant.count) · 本地键 \(lsCount) · user键\(hasUser ? "有" : "无") · dna_temp\(hasDna ? "有" : "无") · autologin\(hasAuto ? "有" : "无") · \(state)"
                }
                completion()
            }
        }
        if let webView, webView.url != nil {
            webView.evaluateJavaScript(js) { result, _ in
                var info: [String: Any] = [:]
                if let text = result as? String,
                   let data = text.data(using: .utf8),
                   let dict = try? JSONSerialization
                       .jsonObject(with: data) as? [String: Any] {
                    info = dict
                }
                finish(info)
            }
        } else {
            finish([:])
        }
    }


    // MARK: - Page structure diagnostic export
    //
    // Captures the rendered DOM structure (tag/id/class tree,
    // rects, key computed styles, fixed/absolute overlays) so a
    // desktop-to-mobile reflow can be written against the real
    // layout instead of guessed selectors. Structure only: no
    // cookies, tokens, storage values or page text.

    func exportStructure() {
        guard let webView else {
            showToast("导出失败：页面还没准备好")
            return
        }
        showToast("正在抓取页面结构…", seconds: 15)
        let mode = pageMode == .mobile ? "mobile"
            : (pageMode == .desktopRaw ? "desktop" : "desktop-reflow")
        let js = #"""
(function () {
  var out = [];
  try {
  var MAX = 3000, count = 0;
  function r(n) { return Math.round(n); }
  out.push('KUBB PAGE STRUCTURE DIAGNOSTIC');
  out.push('host: ' + location.host);
  out.push('path: ' + location.pathname);
  out.push('title: ' + document.title.slice(0, 60));
  out.push('inner: ' + innerWidth + 'x' + innerHeight +
           ' dpr:' + devicePixelRatio +
           ' scrollW:' + document.documentElement.scrollWidth +
           ' scrollH:' + document.documentElement.scrollHeight);
  var meta = document.querySelector('meta[name=viewport]');
  out.push('viewport-meta: ' + (meta ? meta.getAttribute('content') : '(none)'));
  out.push('ua-mobile: ' + /iPhone|Mobile/.test(navigator.userAgent));
  var sheets = [];
  for (var i = 0; i < document.styleSheets.length; i++) {
    try { sheets.push(document.styleSheets[i].href || '(inline)'); } catch (e) {}
  }
  out.push('stylesheets: ' + sheets.join(' | '));
  out.push('');
  out.push('== FIXED/ABSOLUTE/STICKY ELEMENTS ==');
  var all = document.querySelectorAll('body *');
  var fixedCount = 0;
  for (var j = 0; j < all.length && j < 4000 && fixedCount < 120; j++) {
    var el = all[j], cs = getComputedStyle(el);
    if (cs.position === 'fixed' || cs.position === 'sticky' ||
        (cs.position === 'absolute' && el.offsetWidth > innerWidth * 0.5)) {
      var b = el.getBoundingClientRect();
      if (b.width === 0 && b.height === 0) continue;
      fixedCount++;
      out.push(cs.position + ' z:' + cs.zIndex + ' ' +
        el.tagName.toLowerCase() +
        (el.id ? '#' + el.id : '') +
        (el.className && typeof el.className === 'string'
          ? '.' + el.className.trim().split(/\s+/).join('.') : '') +
        ' rect:' + r(b.x) + ',' + r(b.y) + ' ' + r(b.width) + 'x' + r(b.height) +
        ' display:' + cs.display);
    }
  }
  out.push('');
  out.push('== DOM TREE (tag#id.class rect display/position) ==');
  var classCount = {};
  function sig(el) {
    return el.tagName + '|' + (typeof el.className === 'string' ? el.className : '');
  }
  function walk(el, depth) {
    if (count >= MAX || depth > 16) return;
    var tag = el.tagName.toLowerCase();
    if (tag === 'script' || tag === 'style' || tag === 'noscript' ||
        tag === 'link' || tag === 'meta') return;
    count++;
    var cls = (typeof el.className === 'string' && el.className.trim())
      ? '.' + el.className.trim().split(/\s+/).join('.') : '';
    cls.split('.').forEach(function (c) {
      if (c) classCount[c] = (classCount[c] || 0) + 1;
    });
    var b = el.getBoundingClientRect();
    var cs = getComputedStyle(el);
    var extra = '';
    if (cs.display !== 'block') extra += ' d:' + cs.display;
    if (cs.position !== 'static') extra += ' p:' + cs.position + ' z:' + cs.zIndex;
    if (cs.overflowX !== 'visible' || cs.overflowY !== 'visible')
      extra += ' ov:' + cs.overflowX + '/' + cs.overflowY;
    if (cs.display.indexOf('flex') >= 0)
      extra += ' flex:' + cs.flexDirection + '/' + cs.flexWrap;
    if (cs.display.indexOf('grid') >= 0)
      extra += ' grid:' + cs.gridTemplateColumns;
    if (parseFloat(cs.fontSize) >= 20) extra += ' fs:' + cs.fontSize;
    var indent = '';
    for (var k = 0; k < depth; k++) indent += '  ';
    out.push(indent + tag + (el.id ? '#' + el.id : '') + cls +
      ' [' + r(b.x) + ',' + r(b.y) + ' ' + r(b.width) + 'x' + r(b.height) + ']' + extra);
    if (tag === 'svg' || tag === 'canvas' || tag === 'video' || tag === 'img') return;
    var kids = el.children, seen = {}, shown = {};
    for (var m = 0; m < kids.length; m++) {
      var s = sig(kids[m]);
      seen[s] = (seen[s] || 0) + 1;
      if (seen[s] <= 3) { walk(kids[m], depth + 1); shown[s] = seen[s]; }
    }
    for (var s2 in seen) {
      if (seen[s2] > 3) {
        var parts = s2.split('|');
        out.push(indent + '  ... +' + (seen[s2] - 3) + ' more ' +
          parts[0].toLowerCase() +
          (parts[1] ? '.' + parts[1].trim().split(/\s+/).join('.') : ''));
      }
    }
  }
  walk(document.body, 0);
  out.push('');
  out.push('== CLASS COUNTS ==');
  Object.keys(classCount).sort(function (a, b2) {
    return classCount[b2] - classCount[a];
  }).slice(0, 300).forEach(function (c) {
    out.push(c + ' x' + classCount[c]);
  });
  out.push('nodes-shown: ' + count);
  return out.join('\n');
  } catch (e) {
    return 'EXPORT-JS-ERROR: ' + (e && e.message ? e.message : e) + '\n' + out.join('\n');
  }
})()
"""#
        webView.evaluateJavaScript(js) { [weak self] result, error in
            guard let self else { return }
            if let error {
                self.showToast("抓取失败：\(error.localizedDescription)")
                return
            }
            guard let text = result as? String, !text.isEmpty else {
                self.showToast("抓取失败：页面没返回结构，刷新后再试")
                return
            }
            let path = webView.url?.path ?? "/"
            let slug = path.split(separator: "/").joined(separator: "-")
            let stamp = DateFormatter()
            stamp.dateFormat = "HHmmss"
            let name = "kubb-structure-\(mode)-\(slug.isEmpty ? "home" : slug)-\(stamp.string(from: Date())).txt"
            let content = "mode: \(mode)\n" + text
            // Always keep two fallbacks before sharing: clipboard
            // copy (user can paste it back) and a Documents copy.
            UIPasteboard.general.string = content
            let docs = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask).first
            var fileURL: URL?
            for dir in [docs, FileManager.default.temporaryDirectory] {
                guard let dir else { continue }
                let url = dir.appendingPathComponent(name)
                do {
                    try content.write(to: url, atomically: true,
                                      encoding: .utf8)
                    fileURL = url
                    break
                } catch {
                    continue
                }
            }
            guard let fileURL,
                  FileManager.default.fileExists(atPath: fileURL.path)
            else {
                self.showToast("文件写入失败，已复制到剪贴板，粘贴发回即可",
                               seconds: 6)
                return
            }
            let kb = max(1, content.utf8.count / 1024)
            self.showToast("已生成（\(kb)KB），正在打开分享；同时已复制到剪贴板",
                           seconds: 6)
            // Present via SwiftUI sheet(item:) — the old UIKit
            // top-view-controller presentation silently failed while
            // the menu sheet was dismissing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.shareFile = ShareFile(url: fileURL)
            }
        }
    }

    /// Write desktop-format credential cookies (parent domain)
    /// from the captured token. No-op without a token.
    func writeDesktopCredential(completion: @escaping () -> Void = {}) {
        let token = bridgeToken
        guard !token.isEmpty else { completion(); return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        var bases: [String] = []
        for host in loginSyncHosts {
            let base = baseDomain(host)
            if !bases.contains(base) { bases.append(base) }
        }
        let enc = token.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? token
        let group = DispatchGroup()
        for base in bases {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: "dna_temp",
                .value: "token=\(enc)",
                .domain: "." + base,
                .path: "/",
                .expires: Date().addingTimeInterval(30 * 24 * 3600),
            ]
            if let cookie = HTTPCookie(properties: props) {
                group.enter()
                store.setCookie(cookie) { group.leave() }
            }
            if !bridgeAutoKey.isEmpty {
                props = [
                    .name: "autologin",
                    .value: bridgeAutoKey,
                    .domain: "." + base,
                    .path: "/",
                    .secure: "TRUE",
                    .expires: Date().addingTimeInterval(365 * 24 * 3600),
                ]
                if let cookie = HTTPCookie(properties: props) {
                    group.enter()
                    store.setCookie(cookie) { group.leave() }
                }
            }
        }
        group.notify(queue: .main) { completion() }
    }

    /// On arrival: if this side's credential is missing while
    /// a token is captured, write it and reload once.
    func bridgeOnArrival() {
        captureCredential { [weak self] in
            guard let self, let host = self.webView?.url?.host,
                  self.isLoginSyncHost(host),
                  !self.bridgeToken.isEmpty else { return }
            let stamp = "\(host)|\(self.bridgeToken.hashValue)"
            if host.hasPrefix("m.") {
                // Mobile side: seed LS user if absent.
                let js = "(function(){try{var u=localStorage.getItem('user');if(u){var j=JSON.parse(u);if(j&&j.token&&j.token.token)return 'ok';}return 'missing';}catch(e){return 'missing';}})()"
                self.webView?.evaluateJavaScript(js) { [weak self] result, _ in
                    guard let self, (result as? String) == "missing",
                          self.bridgeReloadStamp != stamp else { return }
                    self.bridgeReloadStamp = stamp
                    let uidValue: Any = Int(self.bridgeUID)
                        ?? self.bridgeUID
                    let user: [String: Any] = ["token": [
                        "token": self.bridgeToken,
                        "uid": uidValue,
                    ]]
                    guard let data = try? JSONSerialization
                        .data(withJSONObject: user) else { return }
                    let b64 = data.base64EncodedString()
                    let seed = "(function(){try{var v=decodeURIComponent(escape(atob('"
                        + b64 + "')));localStorage.setItem('user',v);"
                        + "document.cookie='iyfUserInfo='+encodeURIComponent(v)+'; path=/';}catch(e){}})()"
                    self.webView?.evaluateJavaScript(seed) { [weak self] _, _ in
                        self?.reload()
                    }
                }
            } else {
                // Desktop side: ensure dna_temp carries the token,
                // reload once if it had to be written.
                let store = WKWebsiteDataStore.default().httpCookieStore
                store.getAllCookies { [weak self] cookies in
                    guard let self else { return }
                    let ok = cookies.contains {
                        $0.name == "dna_temp"
                            && self.parseQueryCookie($0.value)["token"]
                                == self.bridgeToken
                    }
                    if ok || self.bridgeReloadStamp == stamp { return }
                    self.bridgeReloadStamp = stamp
                    self.writeDesktopCredential { [weak self] in
                        self?.reload()
                    }
                }
            }
        }
    }

    private var seededStamp: String = ""

    /// Capture this host's localStorage as the canonical login
    /// snapshot, or seed a newer snapshot from the sibling host
    /// into this host (then reload once so the page picks it up).
    func captureLocalStorage(seedIfNeeded: Bool,
                             completion: @escaping () -> Void = {}) {
        guard let webView, let host = webView.url?.host,
              isLoginSyncHost(host) else { completion(); return }
        let dumpJS = "(function(){try{var o={};for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);if(k&&k.indexOf('kubb')!==0)o[k]=localStorage.getItem(k);}return JSON.stringify(o);}catch(e){return '{}';}})()"
        webView.evaluateJavaScript(dumpJS) { [weak self] result, _ in
            guard let self else { completion(); return }
            let defaults = UserDefaults.standard
            var current: [String: String] = [:]
            if let text = result as? String,
               let data = text.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data)
                   as? [String: String] {
                current = dict
            }
            let canonical = defaults.dictionary(forKey: "kubbLSCanonical")
                as? [String: String] ?? [:]
            let canonicalHost = defaults.string(forKey: "kubbLSHost") ?? ""
            let canonicalTS = defaults.double(forKey: "kubbLSTS")
            var lastCapture = defaults.dictionary(forKey: "kubbLSLastCapture")
                as? [String: Double] ?? [:]
            let stamp = "\(canonicalTS)|\(host)"
            if seedIfNeeded, canonicalHost != host, !canonicalHost.isEmpty,
               canonicalTS > (lastCapture[host] ?? 0),
               canonical != current, self.seededStamp != stamp,
               let data = try? JSONSerialization.data(withJSONObject: canonical) {
                // Sibling snapshot is newer: seed it here, dropping
                // keys the sibling no longer has (logout), reload.
                self.seededStamp = stamp
                let prevKeys = defaults.stringArray(forKey: "kubbLSPrevKeys") ?? []
                let remove = prevKeys.filter { canonical[$0] == nil }
                let removeJSON = (try? JSONSerialization.data(
                    withJSONObject: remove)).map {
                    String(decoding: $0, as: UTF8.self)
                } ?? "[]"
                let b64 = data.base64EncodedString()
                let seedJS = "(function(){try{var o=JSON.parse(decodeURIComponent(escape(atob('"
                    + b64 + "'))));var rm=" + removeJSON
                    + ";for(var i=0;i<rm.length;i++)localStorage.removeItem(rm[i]);"
                    + "for(var k in o)localStorage.setItem(k,o[k]);}catch(e){}})()"
                lastCapture[host] = Date().timeIntervalSince1970
                defaults.set(lastCapture, forKey: "kubbLSLastCapture")
                webView.evaluateJavaScript(seedJS) { [weak self] _, _ in
                    self?.reload()
                    completion()
                }
                return
            }
            if canonical != current || canonicalHost != host {
                defaults.set(Array(canonical.keys),
                             forKey: "kubbLSPrevKeys")
                defaults.set(current, forKey: "kubbLSCanonical")
                defaults.set(host, forKey: "kubbLSHost")
                defaults.set(Date().timeIntervalSince1970,
                             forKey: "kubbLSTS")
            }
            lastCapture[host] = Date().timeIntervalSince1970
            defaults.set(lastCapture, forKey: "kubbLSLastCapture")
            completion()
        }
    }

    // MARK: - Desktop pinch zoom (native, page-proof)
    //
    // v1.0.33 relied on the viewport meta alone and the page would
    // not zoom on device: WebKit derives the scroll view's zoom
    // range from the page viewport and the desktop page keeps
    // resetting it. So desktop zoom is driven natively instead:
    // force the scroll view range wide open and let our own pinch
    // recognizer (Coordinator.handlePinch) plus menu buttons set
    // the zoom scale directly. Mobile mode restores the native
    // pinch and a sane range so playback gestures are untouched.

    @Published var zoomPercent: Int = 100

    /// Zoom scale at which the 1280-wide desktop page exactly
    /// fits the phone width; percentages are relative to this.
    var desktopFitZoom: CGFloat {
        let width = webView?.bounds.width ?? 390
        return max(width, 1) / 1280
    }

    func applyZoomLimits(to target: WKWebView? = nil) {
        guard let scroll = (target ?? webView)?.scrollView else { return }
        if rawDesktop {
            scroll.minimumZoomScale = 0.05
            scroll.maximumZoomScale = 10
            scroll.bouncesZoom = true
            // Our pinch recognizer drives zoom; the scroll view's
            // own pinch would fight it (and obey the page range).
            scroll.pinchGestureRecognizer?.isEnabled = false
        } else {
            scroll.minimumZoomScale = 1
            scroll.maximumZoomScale = 5
            scroll.bouncesZoom = true
            scroll.pinchGestureRecognizer?.isEnabled = true
        }
        updateZoomLabel()
    }

    func updateZoomLabel() {
        guard let scroll = webView?.scrollView else { return }
        let fit = desktopFitZoom
        zoomPercent = fit > 0
            ? Int((scroll.zoomScale / fit * 100).rounded()) : 100
    }

    /// Menu fallback so zoom works by taps even if a pinch is
    /// somehow swallowed: halve/double each tap, reaching the
    /// 0.05 minimum and 10 maximum in a few taps.
    func zoomStep(_ factor: CGFloat) {
        guard rawDesktop, let scroll = webView?.scrollView else { return }
        applyZoomLimits()
        let target = min(max(scroll.zoomScale * factor,
                             scroll.minimumZoomScale),
                         scroll.maximumZoomScale)
        scroll.setZoomScale(target, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.updateZoomLabel()
        }
    }

    func zoomFit() {
        guard rawDesktop, let scroll = webView?.scrollView else { return }
        applyZoomLimits()
        scroll.setZoomScale(desktopFitZoom, animated: true)
        scroll.setContentOffset(.zero, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.updateZoomLabel()
        }
    }

    // MARK: - Sleep timer / lock-screen controls

    @Published var sleepMinutes: Int = 0
    private var sleepWork: DispatchWorkItem?

    func cycleSleepTimer() {
        let options = [0, 15, 30, 60]
        let idx = options.firstIndex(of: sleepMinutes) ?? 0
        sleepMinutes = options[(idx + 1) % options.count]
        sleepWork?.cancel()
        guard sleepMinutes > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.evaluateOnMainVideo("v.pause();")
            self?.sleepMinutes = 0
        }
        sleepWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(sleepMinutes) * 60, execute: work)
    }

    func evaluateOnMainVideo(_ action: String) {
        let js = "(function(){var vs=document.querySelectorAll('video');" +
            "var best=null;for(var i=0;i<vs.length;i++){var v=vs[i];" +
            "if(v.duration>60&&(!best||v.clientWidth>best.clientWidth))best=v;}" +
            "if(best){var v=best;\(action)}})();"
        webView?.evaluateJavaScript(js)
    }

    private var remoteCommandsReady = false

    func setupRemoteCommands() {
        guard !remoteCommandsReady else { return }
        remoteCommandsReady = true
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey]
                    as? UInt,
                  reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            else { return }
            self?.evaluateOnMainVideo("v.pause();")
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.evaluateOnMainVideo("v.play();")
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.evaluateOnMainVideo("v.pause();")
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.evaluateOnMainVideo("if(v.paused){v.play();}else{v.pause();}")
            return .success
        }
    }

    func updateNowPlaying(isPlaying: Bool, elapsed: Double? = nil,
                          duration: Double? = nil) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = webView?.title ?? "酷播"
        info[MPMediaItemPropertyArtist] = "酷播"
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        if let elapsed { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    var statsSummary: String {
        let d = UserDefaults.standard
        func fmt(_ s: Double) -> String {
            let m = Int(s) / 60
            return m >= 60 ? "\(m / 60)小时\(m % 60)分钟" : "\(m)分钟"
        }
        return "今天看了 \(fmt(d.double(forKey: "statsTodaySeconds")))" +
            "\n累计 \(fmt(d.double(forKey: "statsTotalSeconds")))" +
            "，共 \(d.integer(forKey: "statsEpisodes")) 集"
    }

    // MARK: - Resume memory (last episode + progress, stored locally)

    private var pendingSeekTime: Double?
    private var lastSavedProgress: Double = -1

    struct ResumeEntry: Codable, Identifiable {
        var key: String
        var title: String
        var url: String
        var time: Double
        var duration: Double
        var at: Double
        var id: String { key }
        var label: String {
            let pct = duration > 0 ? Int(time / duration * 100) : 0
            return "\(title) · \(pct)%"
        }
    }

    /// Same normalization the intro-skip script uses, so one show
    /// keeps one record across episodes.
    static func showKey(forTitle title: String) -> String {
        var t = title
        t = t.replacingOccurrences(
            of: "第\\s*\\d+\\s*[集话期]", with: "",
            options: .regularExpression)
        t = t.replacingOccurrences(
            of: "\\d+", with: "", options: .regularExpression)
        t = t.replacingOccurrences(
            of: "[\\s\\-_\\|·:：]+", with: "",
            options: .regularExpression)
        return String(t.prefix(40))
    }

    var recentList: [ResumeEntry] {
        guard let data = UserDefaults.standard.data(forKey: "resumeList"),
              let list = try? JSONDecoder().decode(
                [ResumeEntry].self, from: data) else { return [] }
        let cutoff = Date().timeIntervalSince1970 - 30 * 24 * 3600
        return list.filter { $0.at > cutoff && $0.time > 30 }
    }

    private func storeRecentList(_ list: [ResumeEntry]) {
        if let data = try? JSONEncoder().encode(Array(list.prefix(20))) {
            UserDefaults.standard.set(data, forKey: "resumeList")
        }
    }

    func openRecent(_ entry: ResumeEntry) {
        guard let url = URL(string: entry.url) else { return }
        pendingSeekTime = entry.time
        webView?.load(URLRequest(url: url))
    }

    func clearRecent() {
        UserDefaults.standard.removeObject(forKey: "resumeList")
    }

    /// Cold start always lands on the home page (user preference);
    /// resume is offered from the menu instead of auto-opening.
    func initialURL() -> URL { homeURL }

    private var resumeRecord: (url: URL, time: Double)? {
        let d = UserDefaults.standard
        guard let urlString = d.string(forKey: "resumeURL"),
              let url = URL(string: urlString),
              url.host != nil else { return nil }
        let t = d.double(forKey: "resumeTime")
        let dur = d.double(forKey: "resumeDuration")
        let at = d.double(forKey: "resumeAt")
        let age = Date().timeIntervalSince1970 - at
        guard t > 30, dur > 60, t < dur - 60, age < 3 * 24 * 3600 else {
            return nil
        }
        return (url, t)
    }

    var hasResume: Bool { resumeRecord != nil }

    var resumeLabel: String {
        let title = UserDefaults.standard.string(forKey: "resumeTitle") ?? ""
        return title.isEmpty ? "继续观看" : "继续观看：\(title)"
    }

    func continueWatching() {
        guard let record = resumeRecord else { return }
        pendingSeekTime = record.time
        webView?.load(URLRequest(url: record.url))
    }

    func saveProgress(time: Double, duration: Double) {
        guard let url = webView?.url, url.host != nil else { return }
        if duration > 60, time > duration - 30 {
            // Finished: clear the record so next launch goes home.
            let d = UserDefaults.standard
            d.removeObject(forKey: "resumeURL")
            let key = Self.showKey(forTitle: webView?.title ?? "")
            storeRecentList(recentList.filter { $0.key != key })
            lastSavedProgress = -1
            return
        }
        guard abs(time - lastSavedProgress) > 4 else { return }
        // Watch-time stats: each progress report is ~5s of playback.
        let stats = UserDefaults.standard
        let dayKey = "statsDay"
        let today = Calendar.current.startOfDay(for: Date())
            .timeIntervalSince1970
        if stats.double(forKey: dayKey) != today {
            stats.set(today, forKey: dayKey)
            stats.set(0, forKey: "statsTodaySeconds")
        }
        stats.set(stats.double(forKey: "statsTodaySeconds") + 5,
                  forKey: "statsTodaySeconds")
        stats.set(stats.double(forKey: "statsTotalSeconds") + 5,
                  forKey: "statsTotalSeconds")
        if stats.string(forKey: "resumeURL") != url.absoluteString {
            stats.set(stats.integer(forKey: "statsEpisodes") + 1,
                      forKey: "statsEpisodes")
        }
        lastSavedProgress = time
        let d = UserDefaults.standard
        d.set(url.absoluteString, forKey: "resumeURL")
        d.set(time, forKey: "resumeTime")
        d.set(duration, forKey: "resumeDuration")
        d.set(Date().timeIntervalSince1970, forKey: "resumeAt")
        if let title = webView?.title, !title.isEmpty {
            d.set(title, forKey: "resumeTitle")
            let cleanTitle = title
                .replacingOccurrences(of: "-酷播", with: "")
                .replacingOccurrences(of: "_酷播", with: "")
                .trimmingCharacters(in: .whitespaces)
            let entry = ResumeEntry(
                key: Self.showKey(forTitle: title),
                title: cleanTitle,
                url: url.absoluteString,
                time: time, duration: duration,
                at: Date().timeIntervalSince1970)
            var list = recentList.filter { $0.key != entry.key }
            list.insert(entry, at: 0)
            storeRecentList(list)
        }
    }

    // MARK: - Manual intro-skip setting (per show, stored in page)

    /// Returns (current saved seconds or nil, current playback seconds).
    func fetchIntroSetting(
        completion: @escaping (Int?, Int) -> Void
    ) {
        let js = """
        (function(){
          var t = document.title || '';
          t = t.replace(/第\\s*\\d+\\s*[集话期]/g,'')
               .replace(/\\d+/g,'')
               .replace(/[\\s\\-_\\|·:：]+/g,'').slice(0,40);
          var map = {};
          try { map = JSON.parse(localStorage.getItem('kubbIntro') || '{}'); }
          catch (e) {}
          var vs = document.querySelectorAll('video'), cur = 0;
          for (var i = 0; i < vs.length; i++) {
            if (vs[i].duration > 60) cur = Math.floor(vs[i].currentTime);
          }
          return JSON.stringify({saved: map[t] || 0, cur: cur});
        })()
        """
        webView?.evaluateJavaScript(js) { result, _ in
            var saved: Int? = nil
            var cur = 0
            if let s = result as? String,
               let data = s.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data)
                   as? [String: Any] {
                let v = (obj["saved"] as? NSNumber)?.intValue ?? 0
                saved = v > 0 ? v : nil
                cur = (obj["cur"] as? NSNumber)?.intValue ?? 0
            }
            completion(saved, cur)
        }
    }

    /// seconds == nil clears the setting for the current show.
    func setIntroSetting(seconds: Int?) {
        let value = seconds.map(String.init) ?? "null"
        let js = """
        (function(){
          var t = document.title || '';
          t = t.replace(/第\\s*\\d+\\s*[集话期]/g,'')
               .replace(/\\d+/g,'')
               .replace(/[\\s\\-_\\|·:：]+/g,'').slice(0,40);
          var map = {};
          try { map = JSON.parse(localStorage.getItem('kubbIntro') || '{}'); }
          catch (e) {}
          var v = \(value);
          if (v === null) { delete map[t]; } else { map[t] = v; }
          try { localStorage.setItem('kubbIntro', JSON.stringify(map)); }
          catch (e) {}
        })()
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func applyPendingSeek() {
        guard let target = pendingSeekTime else { return }
        pendingSeekTime = nil
        // Wait for the long main video (past any pre-roll), then seek
        // unless the site already resumed near the saved position.
        let js = """
        (function(){var target=\(target);var tries=0;
        var iv=setInterval(function(){tries++;
        var vs=document.querySelectorAll('video');var best=null;
        for(var i=0;i<vs.length;i++){var v=vs[i];
        if(v.duration>60&&(!best||v.clientWidth>best.clientWidth))best=v;}
        if(best){if(best.currentTime<target-10){try{best.currentTime=target;}catch(e){}}
        clearInterval(iv);}
        if(tries>30)clearInterval(iv);},1000);})();
        """
        webView?.evaluateJavaScript(js)
    }

    func reload() {
        beginLoading()
        webView?.reload()
    }

    /// Edge-swipe back: history if there is any, otherwise home
    /// (resume launch opens straight on the play page, no history).
    func goBackOrHome() {
        if let webView, webView.canGoBack {
            webView.goBack()
        } else {
            loadHome()
        }
    }

    func goForward() {
        if let webView, webView.canGoForward {
            webView.goForward()
        }
    }

    /// Accept "kubb.tv", a full URL, or several domains separated by
    /// commas (first is primary, rest are failover mirrors).
    func changeHome(to raw: String) {
        let parts = raw
            .replacingOccurrences(of: "，", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var normalized: [String] = []
        for part in parts {
            var s = part
            if !s.contains("://") { s = "https://" + s }
            guard let url = URL(string: s), url.host != nil else { continue }
            normalized.append(s)
        }
        guard !normalized.isEmpty else { return }
        homeURLString = normalized.joined(separator: ", ")
        loadHome()
    }

    private var fullscreenActive = false

    /// Rotate the scene: landscape for fullscreen playback, portrait after.
    /// Exit is delayed and retried: requesting portrait while the native
    /// fullscreen player is still dismissing gets dropped, leaving the
    /// page stuck at landscape scale (huge text, black void).
    func setOrientation(landscape: Bool) {
        guard landscape != fullscreenActive else { return }
        fullscreenActive = landscape
        if landscape {
            requestOrientation(.landscape)
        } else {
            for delay in [0.35, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.fullscreenActive else { return }
                    self.requestOrientation(.portrait)
                    self.forceRelayout()
                }
            }
        }
    }

    private func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    /// WKWebView sometimes keeps the landscape viewport scale after
    /// rotation; reset zoom and nudge the page to re-layout.
    private func forceRelayout() {
        guard let webView else { return }
        webView.scrollView.setZoomScale(1.0, animated: false)
        webView.setNeedsLayout()
        webView.layoutIfNeeded()
        webView.evaluateJavaScript(
            "(function(){var m=document.querySelector('meta[name=\"viewport\"]');" +
            "if(m){var c=m.getAttribute('content');if(c){" +
            "m.setAttribute('content',c+', maximum-scale=1');" +
            "setTimeout(function(){m.setAttribute('content',c);},60);}}" +
            "window.dispatchEvent(new Event('resize'));" +
            "window.dispatchEvent(new Event('orientationchange'));})();"
        )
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
        // Picture-in-picture via the player's native controls.
        config.allowsPictureInPictureMediaPlayback = true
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

        // Kill the site's splash ad （开屏广告）: a full-screen fixed
        // overlay carrying ad markers （跳过/广告/countdown/ad class names,
        // or a big image with a close button). Injected at document
        // start and re-checked on DOM changes. Main frame only.
        let splashScript = WKUserScript(
            source: """
            (function() {
              try { if (localStorage.getItem('kubbAdFilter') === 'off') return; } catch (e) {}
              // Pre-hide known splash-ad containers via CSS so they
              // never flash on screen in the first place.
              function injectCSS() {
                if (document.getElementById('kubb-ad-css')) return;
                var st = document.createElement('style');
                st.id = 'kubb-ad-css';
                st.textContent =
                  '[class*="splash" i],[id*="splash" i],' +
                  '[class*="kaiping" i],[id*="kaiping" i],' +
                  '[class*="open-ad" i],[class*="open_ad" i],' +
                  '[class*="ad-screen" i],[class*="ad_screen" i],' +
                  '[class*="screen-ad" i],[class*="screen_ad" i],' +
                  '[class*="popup-ad" i],[class*="popup_ad" i],' +
                  '[class*="openscreen" i],[class*="open-screen" i],' +
                  '[class*="interstitial" i],[class*="admask" i],' +
                  '[class*="ad-mask" i],[class*="pop-ad" i],' +
                  '[class*="adpop" i],[class*="launch-ad" i],' +
                  '[class*="welcome-ad" i],[class*="fullscreen-ad" i],' +
                  '[class*="ad-popup" i],[class*="ad_popup" i]' +
                  '{display:none !important;}';
                (document.head || document.documentElement).appendChild(st);
              }
              injectCSS();
              document.addEventListener('DOMContentLoaded', injectCSS);
              var AD_TEXT = /跳过|广告|skip/i;
              var AD_CLASS = /splash|kaiping|open[-_]?ad|ad[-_]?screen|screen[-_]?ad|popup[-_]?ad|ad[-_]?popup/i;
              var COUNTDOWN = /\\d+\\s*秒/;
              function classOf(el) {
                var c = el.className;
                if (c && c.baseVal !== undefined) c = c.baseVal;
                return (el.id || '') + ' ' + (c || '');
              }
              function isSplash(el) {
                var s = getComputedStyle(el);
                if (s.position !== 'fixed' && s.position !== 'absolute') return false;
                if (s.display === 'none' || s.visibility === 'hidden') return false;
                var r = el.getBoundingClientRect();
                if (r.width < innerWidth * 0.85 || r.height < innerHeight * 0.7) return false;
                if (el.querySelector('video')) return false;
                var t = el.textContent || '';
                if (AD_TEXT.test(t) || COUNTDOWN.test(t) || AD_CLASS.test(classOf(el))) {
                  return true;
                }
                // Big image + close button + little text = splash ad.
                if (el.querySelector('img') && t.replace(/\\s+/g, '').length < 60) {
                  var kids = el.querySelectorAll('*');
                  for (var i = 0; i < kids.length; i++) {
                    var kt = (kids[i].textContent || '').trim();
                    if (kt === '×' || kt === '✕' || kt === '关闭' ||
                        /close/i.test(classOf(kids[i]))) {
                      return true;
                    }
                  }
                }
                return false;
              }
              function kill() {
                if (!document.body) return;
                var els = document.body.querySelectorAll('div, section, aside, a');
                var killed = false;
                for (var i = 0; i < els.length; i++) {
                  var el = els[i];
                  if (el.dataset.kubbAdKilled) continue;
                  if (isSplash(el)) {
                    el.dataset.kubbAdKilled = '1';
                    el.style.setProperty('display', 'none', 'important');
                    killed = true;
                  }
                }
                if (killed) {
                  document.documentElement.style.overflow = '';
                  if (document.body) document.body.style.overflow = '';
                }
              }
              var timer = null;
              function schedule() {
                if (timer) return;
                timer = setTimeout(function() { timer = null; injectCSS(); kill(); }, 16);
              }
              kill();
              document.addEventListener('DOMContentLoaded', kill);
              window.addEventListener('load', kill);
              var born = Date.now();
              var fast = setInterval(function() {
                kill();
                if (Date.now() - born > 12000) clearInterval(fast);
              }, 250);
              new MutationObserver(schedule).observe(document.documentElement, {
                childList: true, subtree: true
              });
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(splashScript)

        // Hide only menu entries whose label contains 午夜 (e.g. 午夜版 /
        // 午夜TV in nav bars, drawers, category menus). Content sections
        // and video cards are left untouched. Main frame only.
        let menuFilterScript = WKUserScript(
            source: """
            (function() {
              var KEY = /午夜/;
              var MENU_CTX = /nav|menu|tab|drawer|sidebar|cate|header|footer/i;
              function text(el) {
                return (el.textContent || '').replace(/\\s+/g, '').trim();
              }
              function classOf(el) {
                var c = el.className;
                if (c && c.baseVal !== undefined) c = c.baseVal;
                return (el.id || '') + ' ' + (c || '');
              }
              function inMenu(el) {
                var p = el;
                while (p && p !== document.body) {
                  var tag = p.tagName;
                  if (tag === 'NAV' || tag === 'HEADER' || tag === 'FOOTER' ||
                      tag === 'UL' || tag === 'OL') return true;
                  if (MENU_CTX.test(classOf(p))) return true;
                  p = p.parentElement;
                }
                return false;
              }
              function hide(el) {
                if (!el || el.dataset.kubbMenuHidden) return;
                el.dataset.kubbMenuHidden = '1';
                el.style.setProperty('display', 'none', 'important');
              }
              function containerOf(el) {
                var target = el, p = el.parentElement;
                while (p && p !== document.body) {
                  if (text(p).length > 16) break;
                  target = p;
                  p = p.parentElement;
                }
                return target;
              }
              function scan() {
                if (!document.body) return;
                var nodes = document.querySelectorAll('a, li, button, div, span');
                for (var i = 0; i < nodes.length; i++) {
                  var el = nodes[i];
                  if (el.dataset.kubbMenuHidden) continue;
                  var t = text(el);
                  if (!t || t.length > 10 || !KEY.test(t)) continue;
                  var tag = el.tagName;
                  var isControl = (tag === 'A' || tag === 'LI' || tag === 'BUTTON');
                  var exact = (t === '午夜版' || /^午夜TV$/i.test(t));
                  if (!inMenu(el) && !(isControl && exact)) continue;
                  hide(containerOf(el));
                }
              }
              var timer = null;
              function schedule() {
                if (timer) return;
                timer = setTimeout(function() { timer = null; scan(); }, 100);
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
        config.userContentController.addUserScript(menuFilterScript)

        // Report when real page content is present so the native loading
        // overlay can fade out at the right moment. Main frame only.
        let readyScript = WKUserScript(
            source: """
            (function() {
              var tries = 0;
              function check() {
                tries++;
                var t = document.body ? (document.body.innerText || '').trim() : '';
                if (t.length > 40 || tries > 100) {
                  clearInterval(iv);
                  if (window.webkit && window.webkit.messageHandlers.ready) {
                    window.webkit.messageHandlers.ready.postMessage('ready');
                  }
                }
              }
              var iv = setInterval(check, 100);
              check();
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(readyScript)
        config.userContentController.add(context.coordinator, name: "ready")

        // Replace the site's center VIP tab button with a star that
        // opens our menu (same functions as the floating button).
        let starScript = WKUserScript(
            source: """
            (function() {
              function findVip() {
                var els = document.querySelectorAll('a, div, button, span, li');
                for (var i = 0; i < els.length; i++) {
                  var el = els[i];
                  var t = (el.textContent || '').trim();
                  if (t.length > 12) continue;
                  var c = '';
                  try { c = el.className.baseVal !== undefined ? el.className.baseVal : (el.className || ''); } catch (e) {}
                  if (!/^vip$/i.test(t) && !/vip/i.test(c)) continue;
                  var r = el.getBoundingClientRect();
                  if (r.width === 0 || r.width > 140 || r.height > 90) continue;
                  if (r.top < innerHeight * 0.75) continue;
                  return el;
                }
                return null;
              }
              function apply() {
                if (document.querySelector('[data-kubb-star]')) return;
                var el = findVip();
                if (!el) return;
                var item = el;
                for (var i = 0; i < 3; i++) {
                  var p = item.parentElement;
                  if (!p) break;
                  var r = p.getBoundingClientRect();
                  if (r.width > 160 || r.height > 110) break;
                  item = p;
                }
                item.dataset.kubbStar = '1';
                item.innerHTML =
                  '<div style="font-size:26px;line-height:1.1;color:#ff9500;text-align:center;">★</div>' +
                  '<div style="font-size:10px;line-height:1.4;color:#ff9500;text-align:center;">菜单</div>';
                item.style.cursor = 'pointer';
              }
              document.addEventListener('click', function(e) {
                var hit = (e.target && e.target.closest)
                  ? e.target.closest('[data-kubb-star]') : null;
                if (hit) {
                  e.preventDefault();
                  e.stopPropagation();
                  e.stopImmediatePropagation();
                  if (window.webkit && window.webkit.messageHandlers.menu) {
                    window.webkit.messageHandlers.menu.postMessage('menu');
                  }
                }
              }, true);
              var timer = null;
              function schedule() {
                if (timer) return;
                timer = setTimeout(function() { timer = null; apply(); }, 150);
              }
              new MutationObserver(schedule).observe(document.documentElement,
                { childList: true, subtree: true });
              apply();
              setInterval(apply, 1000);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(starScript)
        config.userContentController.add(context.coordinator, name: "menu")

        // Report main-video progress for resume memory. All frames:
        // the player may live in an iframe.
        let progressScript = WKUserScript(
            source: """
            (function() {
              setInterval(function() {
                var vs = document.querySelectorAll('video');
                var best = null;
                for (var i = 0; i < vs.length; i++) {
                  var v = vs[i];
                  if (v.duration > 60 && !v.paused &&
                      (!best || v.clientWidth > best.clientWidth)) best = v;
                }
                if (best && best.currentTime > 10 &&
                    window.webkit && window.webkit.messageHandlers.progress) {
                  window.webkit.messageHandlers.progress.postMessage(
                    best.currentTime + ',' + best.duration);
                }
              }, 5000);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(progressScript)
        config.userContentController.add(context.coordinator, name: "progress")

        // Intro-skip memory + playback-rate memory, stored per site in
        // localStorage. Learning: user drags past the intro once ->
        // remembered per show; next episode auto-seeks. Rate changes
        // by the user are saved; site resets are corrected back.
        let memoryScript = WKUserScript(
            source: """
            (function() {
              function showKey() {
                var t = '';
                try { t = window.top.document.title || ''; } catch (e) {}
                if (!t) t = document.title || '';
                t = t.replace(/第\\s*\\d+\\s*[集话期]/g, '')
                     .replace(/\\d+/g, '')
                     .replace(/[\\s\\-_\\|·:：]+/g, '')
                     .slice(0, 40);
                if (t.length >= 2) return t;
                return location.pathname.replace(/\\d+/g, '');
              }
              function loadIntro() {
                try { return JSON.parse(localStorage.getItem('kubbIntro') || '{}'); }
                catch (e) { return {}; }
              }
              function mainVideo() {
                var vs = document.querySelectorAll('video');
                var best = null;
                for (var i = 0; i < vs.length; i++) {
                  var v = vs[i];
                  if (v.duration > 60 &&
                      (!best || v.clientWidth > best.clientWidth)) best = v;
                }
                return best;
              }
              var appliedSrc = '';
              var ourSeekAt = 0;
              var played = 0;
              var lastT = 0;
              var lastSrc = '';
              setInterval(function() {
                var v = mainVideo();
                if (!v) return;
                var srcKey = v.currentSrc || '';
                if (srcKey !== lastSrc) { lastSrc = srcKey; played = 0; lastT = 0; }
                if (!v.paused && v.currentTime > lastT &&
                    v.currentTime - lastT < 2) {
                  played += v.currentTime - lastT;
                }
                // Learn intro length from a manual forward drag early on.
                if (lastT > 0 && lastT < 20 && v.currentTime >= 20 &&
                    v.currentTime <= 240 && v.currentTime - lastT > 15 &&
                    played > 8 && Date.now() - ourSeekAt > 3000) {
                  var map = loadIntro();
                  map[showKey()] = Math.floor(v.currentTime);
                  try { localStorage.setItem('kubbIntro', JSON.stringify(map)); } catch (e) {}
                }
                lastT = v.currentTime;
                // Apply remembered intro skip once per episode.
                if (appliedSrc !== srcKey && v.currentTime < 5 && !v.paused) {
                  var intro = loadIntro()[showKey()];
                  if (intro && intro > 10 && intro < v.duration - 60) {
                    appliedSrc = srcKey;
                    ourSeekAt = Date.now();
                    try { v.currentTime = intro; } catch (e) {}
                  } else if (v.currentTime > 2) {
                    appliedSrc = srcKey;
                  }
                }
                // Rate memory: enforce saved rate on the main video.
                var saved = parseFloat(localStorage.getItem('kubbRate') || '0');
                if (saved >= 0.25 && saved <= 4 && !v.paused &&
                    Math.abs(v.playbackRate - saved) > 0.01) {
                  try { v.playbackRate = saved; } catch (e) {}
                }
              }, 1000);
              document.addEventListener('ratechange', function(e) {
                var v = e.target;
                if (!v || v.tagName !== 'VIDEO' || !(v.duration > 60)) return;
                var r = v.playbackRate;
                if (r >= 0.25 && r <= 4) {
                  try { localStorage.setItem('kubbRate', String(r)); } catch (err) {}
                }
              }, true);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(memoryScript)

        // Gestures on the player: double-tap left/right third to seek
        // -/+10s, long-press for temporary 2x (restores saved rate).
        let gestureScript = WKUserScript(
            source: """
            (function() {
              function mainVideo() {
                var vs = document.querySelectorAll('video');
                var best = null;
                for (var i = 0; i < vs.length; i++) {
                  var v = vs[i];
                  if (v.duration > 60 &&
                      (!best || v.clientWidth > best.clientWidth)) best = v;
                }
                return best;
              }
              function toast(text) {
                var el = document.getElementById('kubb-toast');
                if (!el) {
                  el = document.createElement('div');
                  el.id = 'kubb-toast';
                  el.style.cssText = 'position:fixed;top:38%;left:50%;' +
                    'transform:translate(-50%,-50%);z-index:2147483647;' +
                    'background:rgba(0,0,0,0.65);color:#fff;padding:10px 22px;' +
                    'border-radius:20px;font-size:17px;pointer-events:none;' +
                    'transition:opacity 0.25s;';
                  document.body.appendChild(el);
                }
                el.textContent = text;
                el.style.opacity = '1';
                clearTimeout(el._t);
                el._t = setTimeout(function() { el.style.opacity = '0'; }, 700);
              }
              var lastTap = 0, lastX = 0, pressTimer = null, holding = false;
              var startX = 0, startY = 0;
              document.addEventListener('touchstart', function(e) {
                var v = mainVideo();
                if (!v || e.touches.length !== 1) return;
                var r = v.getBoundingClientRect();
                var t = e.touches[0];
                if (t.clientX < r.left || t.clientX > r.right ||
                    t.clientY < r.top || t.clientY > r.bottom) return;
                startX = t.clientX; startY = t.clientY;
                pressTimer = setTimeout(function() {
                  holding = true;
                  try { v.playbackRate = 2; } catch (err) {}
                  toast('2x');
                }, 500);
              }, true);
              document.addEventListener('touchmove', function(e) {
                if (!pressTimer) return;
                var t = e.touches[0];
                if (Math.abs(t.clientX - startX) > 12 ||
                    Math.abs(t.clientY - startY) > 12) {
                  clearTimeout(pressTimer); pressTimer = null;
                }
              }, true);
              document.addEventListener('touchend', function(e) {
                if (pressTimer) { clearTimeout(pressTimer); pressTimer = null; }
                var v = mainVideo();
                if (!v) return;
                if (holding) {
                  holding = false;
                  var saved = parseFloat(localStorage.getItem('kubbRate') || '1');
                  try { v.playbackRate = (saved >= 0.25 && saved <= 4) ? saved : 1; } catch (err) {}
                  return;
                }
                var t = e.changedTouches[0];
                var r = v.getBoundingClientRect();
                if (t.clientY < r.top || t.clientY > r.bottom) return;
                var now = Date.now();
                if (now - lastTap < 320 && Math.abs(t.clientX - lastX) < 80) {
                  var third = r.width / 3;
                  if (t.clientX < r.left + third) {
                    v.currentTime = Math.max(0, v.currentTime - 10);
                    toast('-10s');
                    e.preventDefault(); e.stopPropagation();
                  } else if (t.clientX > r.right - third) {
                    v.currentTime = Math.min(v.duration - 1, v.currentTime + 10);
                    toast('+10s');
                    e.preventDefault(); e.stopPropagation();
                  }
                  lastTap = 0;
                } else {
                  lastTap = now; lastX = t.clientX;
                }
              }, true);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(gestureScript)

        // Kill pre-roll ads before playback:
        // - auto-click 跳过/跳过广告 controls, hide ad overlays/countdowns
        // - ad *videos* (short clip in the main player before the real
        //   content) get muted, sped up (64x) and seeked to the end
        // Never hides anything containing the <video> itself, and restores
        // rate/mute when the real (long) content starts.
        // All frames: the player may live in an iframe.
        let prerollScript = WKUserScript(
            source: """
            (function() {
              try { if (localStorage.getItem('kubbAdFilter') === 'off') return; } catch (e) {}
              var AD_TEXT = /跳过广告|关闭广告|广告剩余|广告.*\\d+\\s*秒|\\d+\\s*秒.*(广告|跳过)|skip\\s*ad/i;
              var SKIP_TEXT = /^(跳过|跳过广告|关闭广告|我知道了|skip|skip\\s*ad)$/i;
              var AD_CLASS = /pre[-_]?roll|video[-_]?ad|ad[-_]?(overlay|layer|mask|skip|count|container|wrap)|ads[-_]?(overlay|layer)/i;
              function text(el) {
                return (el.textContent || '').replace(/\\s+/g, '').trim();
              }
              function classOf(el) {
                var c = el.className;
                if (c && c.baseVal !== undefined) c = c.baseVal;
                return (el.id || '') + ' ' + (c || '');
              }
              function hide(el) {
                if (el) el.style.setProperty('display', 'none', 'important');
              }
              function overlayOf(el) {
                var p = el, best = el;
                while (p && p !== document.body) {
                  if (p.querySelector && p.querySelector('video')) break;
                  var s = getComputedStyle(p);
                  if (s.position === 'absolute' || s.position === 'fixed') {
                    var r = p.getBoundingClientRect();
                    if (r.width > innerWidth * 0.5 && r.height > innerHeight * 0.25) {
                      best = p;
                    }
                  }
                  p = p.parentElement;
                }
                return best;
              }
              // In-page card/banner ads carry a small 广告 label; hide
              // the whole card around the label (image banner, short
              // text, not the player).
              var AD_CARD_CLASS = /(^|[-_])ad([-_]|$)|advert|banner[-_]?ad|ad[-_]?banner/i;
              function cardOf(label) {
                var p = label.parentElement, best = null, hops = 0;
                while (p && p !== document.body && hops < 3) {
                  if (p.querySelector('video')) break;
                  var r = p.getBoundingClientRect();
                  var t = text(p);
                  if (r.width >= innerWidth * 0.6 &&
                      r.height <= 260 &&
                      p.querySelectorAll('img').length === 1 &&
                      t.length < 60) {
                    best = p;
                  }
                  if (t.length >= 80) break;
                  p = p.parentElement;
                  hops++;
                }
                return best;
              }
              function scan() {
                if (!document.body) return;
                var nodes = document.querySelectorAll('div, span, a, button, p');
                for (var i = 0; i < nodes.length; i++) {
                  var el = nodes[i];
                  var t = text(el);
                  if (t.length <= 80 && t.indexOf('添加到主屏幕') !== -1 &&
                      !el.querySelector('video')) {
                    hide(overlayOf(el));
                    continue;
                  }
                  if (t === '广告' && !el.dataset.kubbAdCard) {
                    el.dataset.kubbAdCard = '1';
                    if (!el.closest('[class*="swiper" i],[class*="carousel" i],[class*="slider" i]')) {
                      var card = cardOf(el);
                      if (card) hide(card);
                    }
                    continue;
                  }
                  if (t.length <= 30 && AD_TEXT.test(t)) {
                    hide(overlayOf(el));
                    continue;
                  }
                  if (AD_CARD_CLASS.test(classOf(el)) &&
                      el.querySelector('img') && !el.querySelector('video') &&
                      t.length < 60) {
                    var r = el.getBoundingClientRect();
                    if (r.width >= innerWidth * 0.5 && r.height <= 260) {
                      hide(el);
                      continue;
                    }
                  }
                  if (t.length <= 20 && SKIP_TEXT.test(t)) {
                    try { el.click(); } catch (e) {}
                    continue;
                  }
                  if (AD_CLASS.test(classOf(el)) && !el.querySelector('video')) {
                    var s = getComputedStyle(el);
                    if (s.position === 'absolute' || s.position === 'fixed') hide(el);
                  }
                }
              }
              // --- ad video skipper ---
              // A short clip (<=60s) in the biggest player is a pre-roll
              // ad; real episodes/movies are far longer. Mute it, run it
              // at 64x and seek to the end so the player moves on to the
              // content. Restore rate/mute when long content starts.
              var adMuted = false, adSped = false;
              function mainVideo() {
                var vids = document.querySelectorAll('video');
                var best = null, bestArea = 0;
                for (var i = 0; i < vids.length; i++) {
                  var r = vids[i].getBoundingClientRect();
                  var area = r.width * r.height;
                  if (area > bestArea) { bestArea = area; best = vids[i]; }
                }
                return best;
              }
              function checkVideo() {
                var v = mainVideo();
                if (!v || !isFinite(v.duration) || v.duration <= 0) return;
                if (v.duration <= 60) {
                  if (!v.muted) { v.muted = true; adMuted = true; }
                  if (v.playbackRate !== 64) {
                    try { v.playbackRate = 64; adSped = true; } catch (e) {}
                  }
                  if (!v.seeking && v.currentTime < v.duration - 1) {
                    try { v.currentTime = v.duration - 0.1; } catch (e) {}
                  }
                } else {
                  if (adSped) {
                    try { v.playbackRate = 1; } catch (e) {}
                    adSped = false;
                  }
                  if (adMuted) { v.muted = false; adMuted = false; }
                }
              }
              document.addEventListener('loadedmetadata', checkVideo, true);
              document.addEventListener('durationchange', checkVideo, true);
              document.addEventListener('play', checkVideo, true);
              document.addEventListener('timeupdate', checkVideo, true);
              var timer = null;
              function schedule() {
                if (timer) return;
                timer = setTimeout(function() { timer = null; scan(); }, 300);
              }
              scan();
              document.addEventListener('DOMContentLoaded', scan);
              new MutationObserver(schedule).observe(document.documentElement, {
                childList: true, subtree: true
              });
              setInterval(scan, 1000);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(prerollScript)

        // Desktop data, phone layout (v1.0.39): written against
        // the real rendered DOM the user exported from the
        // device (home/list/play structure files), not bundle
        // guesses. Keyed off the KubbReflow UA marker so mobile
        // and raw-desktop modes are untouched. One removable
        // stylesheet, layout properties only, nothing hidden:
        // a missed selector degrades to a scrollable page.
        let reflowScript = WKUserScript(
            source: """
            (function() {
              if (navigator.userAgent.indexOf('KubbReflow') === -1) return;
              var CSS = \(WebViewModel.reflowCSSLiteral);
              function apply() {
                if (!document.head) return;
                var all = document.querySelectorAll(
                  'meta[name="viewport"]');
                var m = all.length ? all[0] : null;
                for (var i = 1; i < all.length; i++) {
                  all[i].parentNode.removeChild(all[i]);
                }
                if (!m) {
                  m = document.createElement('meta');
                  m.name = 'viewport';
                }
                if (m.parentNode !== document.head) {
                  document.head.appendChild(m);
                }
                var want = 'width=device-width, initial-scale=1, ' +
                  'user-scalable=yes';
                if (m.getAttribute('content') !== want) {
                  m.setAttribute('content', want);
                }
                if (!document.getElementById('kubb-desktop-reflow')) {
                  var st = document.createElement('style');
                  st.id = 'kubb-desktop-reflow';
                  st.textContent = CSS;
                  document.head.appendChild(st);
                }
              }
              apply();
              document.addEventListener('DOMContentLoaded', apply);
              var n = 0;
              var iv = setInterval(function() {
                apply();
                if (++n > 60) clearInterval(iv);
              }, 500);
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(reflowScript)

        // Desktop mode: the site serves its wide layout untouched
        // (no reflow, user order 2027-01-01); pin the viewport to a
        // desktop width so WKWebView initially scales the whole page
        // to fit the phone, and force the widest pinch range
        // (0.1x-10x, user-scalable) over whatever meta the page ships,
        // so two fingers can shrink it to minimum or blow it up to
        // maximum. Mobile mode leaves the site's own viewport alone.
        // Keyed off the UA so SPA navigations keep it without native
        // state; the guard makes re-applying a no-op while zoomed.
        let viewportScript = WKUserScript(
            source: """
            (function() {
              if (navigator.userAgent.indexOf('Macintosh') === -1 ||
                  navigator.userAgent.indexOf('iPhone') !== -1 ||
                  navigator.userAgent.indexOf('KubbReflow') !== -1) return;
              function apply() {
                if (!document.head) return;
                var all = document.querySelectorAll(
                  'meta[name="viewport"]');
                var m = all.length ? all[0] : null;
                // Extra viewport metas (the page's own) can win
                // over ours; keep exactly one, inside <head> --
                // a meta appended to <html> at document-start
                // before <head> exists may be ignored entirely.
                for (var i = 1; i < all.length; i++) {
                  all[i].parentNode.removeChild(all[i]);
                }
                if (!m) {
                  m = document.createElement('meta');
                  m.name = 'viewport';
                }
                if (m.parentNode !== document.head) {
                  document.head.appendChild(m);
                }
                var want = 'width=1280, minimum-scale=0.05, ' +
                  'maximum-scale=10, user-scalable=yes';
                if (m.getAttribute('content') !== want) {
                  m.setAttribute('content', want);
                }
              }
              apply();
              document.addEventListener('DOMContentLoaded', apply);
              var n = 0;
              var iv = setInterval(function() {
                apply();
                if (++n > 60) clearInterval(iv);
              }, 500);
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(viewportScript)

        // Report video fullscreen enter/exit so the app can rotate to
        // landscape for fullscreen playback and back to portrait after.
        // All frames: the player may live in an iframe.
        let fullscreenScript = WKUserScript(
            source: """
            (function() {
              function send(s) {
                if (window.webkit && window.webkit.messageHandlers.fullscreen) {
                  window.webkit.messageHandlers.fullscreen.postMessage(s);
                }
              }
              document.addEventListener('webkitbeginfullscreen', function() { send('enter'); }, true);
              document.addEventListener('webkitendfullscreen', function() { send('exit'); }, true);
              document.addEventListener('fullscreenchange', function() {
                send(document.fullscreenElement ? 'enter' : 'exit');
              }, true);
              document.addEventListener('webkitfullscreenchange', function() {
                send(document.webkitFullscreenElement ? 'enter' : 'exit');
              }, true);
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(fullscreenScript)
        config.userContentController.add(context.coordinator, name: "fullscreen")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        let backEdge = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleBackEdge(_:)))
        backEdge.edges = .left
        webView.addGestureRecognizer(backEdge)
        let forwardEdge = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleForwardEdge(_:)))
        forwardEdge.edges = .right
        webView.addGestureRecognizer(forwardEdge)
        webView.scrollView.alwaysBounceVertical = true
        // Desktop zoom is driven by our own pinch recognizer
        // (viewport meta alone did not zoom on device, v1.0.33);
        // applyZoomLimits forces the scroll view range open and
        // disables the scroll view's own pinch in desktop mode.
        let pinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = context.coordinator
        webView.addGestureRecognizer(pinch)
        model.applyZoomLimits(to: webView)
        // SwiftUI already insets the web view below the status bar;
        // stop UIKit from adding a second inset inside the scroll view.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        // Mobile Safari UA by default so the site serves its phone
        // layout; desktop mode (menu switch) uses a Mac Safari UA.
        webView.customUserAgent = model.userAgent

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
        model.beginLoading()
        // Copy any sibling-host login cookies before first load.
        model.writeDesktopCredential { [weak model] in
            model?.syncLoginCookies { [weak model] in
                guard let model else { return }
                webView.load(URLRequest(url: model.initialURL()))
            }
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "playback")
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "bgcolor")
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "fullscreen")
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "ready")
        coordinator.progressObservation?.invalidate()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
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

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            // WebKit resets the scroll view zoom range from the
            // page viewport on each load; force it back open.
            model.applyZoomLimits(to: webView)
            model.applyReflowNative()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            refreshControl?.endRefreshing()
            model.applyZoomLimits(to: webView)
            model.applyReflowNative()
            // Keep m/www login state in sync after every load
            // (covers login, logout and first arrival per host).
            model.syncLoginCookies()
            model.bridgeOnArrival()
            // Fallback: fade the loading overlay shortly after load
            // finishes even if the content-ready signal was missed.
            model.noteLoadFinished()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak model] in
                model?.hideSplash()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            refreshControl?.endRefreshing()
            DispatchQueue.main.async { [weak model] in model?.hideSplash() }
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            refreshControl?.endRefreshing()
            // Domain failover: try the next mirror before giving up.
            if model.tryNextDomain() { return }
            DispatchQueue.main.async { [weak model] in model?.hideSplash() }
        }

        // MARK: - Playback state (keep screen awake while watching)
        // MARK: - Header color (backdrop behind the status bar)

        // MARK: - Desktop pinch zoom
        //
        // Drives scrollView.zoomScale directly so page JS
        // (gesturestart/touch-action) and the page viewport
        // cannot veto it. Desktop mode only; mobile keeps the
        // scroll view's native pinch and playback gestures.

        private var pinchStartZoom: CGFloat = 1
        private var pinchContentPoint: CGPoint = .zero

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer is UIPinchGestureRecognizer
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard model.rawDesktop,
                  let webView = model.webView else { return }
            let scroll = webView.scrollView
            switch gesture.state {
            case .began:
                model.applyZoomLimits(to: webView)
                pinchStartZoom = scroll.zoomScale
                let loc = gesture.location(in: webView)
                pinchContentPoint = CGPoint(
                    x: (scroll.contentOffset.x + loc.x) / scroll.zoomScale,
                    y: (scroll.contentOffset.y + loc.y) / scroll.zoomScale)
                scroll.isScrollEnabled = false
            case .changed:
                let target = min(max(pinchStartZoom * gesture.scale,
                                     scroll.minimumZoomScale),
                                 scroll.maximumZoomScale)
                scroll.setZoomScale(target, animated: false)
                // Keep the pinched point under the fingers.
                let loc = gesture.location(in: webView)
                scroll.setContentOffset(
                    CGPoint(x: pinchContentPoint.x * target - loc.x,
                            y: pinchContentPoint.y * target - loc.y),
                    animated: false)
                model.updateZoomLabel()
            case .ended, .cancelled, .failed:
                scroll.isScrollEnabled = true
                model.updateZoomLabel()
            default:
                break
            }
        }

        @objc func handleBackEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let dx = gesture.translation(in: gesture.view).x
            if dx > 60 { model.goBackOrHome() }
        }

        @objc func handleForwardEdge(_ gesture: UIScreenEdgePanGestureRecognizer) {
            // User preference: swiping from either edge goes back.
            guard gesture.state == .ended else { return }
            let dx = gesture.translation(in: gesture.view).x
            if dx < -60 { model.goBackOrHome() }
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? String else { return }
            switch message.name {
            case "playback":
                DispatchQueue.main.async { [weak model] in
                    UIApplication.shared.isIdleTimerDisabled = (body == "play")
                    model?.setupRemoteCommands()
                    model?.updateNowPlaying(isPlaying: body == "play")
                }
            case "bgcolor":
                let parts = body.split(separator: ",").compactMap { Int($0) }
                guard parts.count == 3 else { return }
                DispatchQueue.main.async { [weak model] in
                    model?.updateBackdrop(r: parts[0], g: parts[1], b: parts[2])
                }
            case "ready":
                DispatchQueue.main.async { [weak model] in
                    model?.hideSplash()
                }
            case "menu":
                DispatchQueue.main.async { [weak model] in
                    model?.showMenu = true
                }
            case "progress":
                let parts = body.split(separator: ",").compactMap { Double($0) }
                guard parts.count == 2 else { return }
                DispatchQueue.main.async { [weak model] in
                    model?.saveProgress(time: parts[0], duration: parts[1])
                    model?.updateNowPlaying(isPlaying: true,
                                            elapsed: parts[0],
                                            duration: parts[1])
                }
            case "fullscreen":
                DispatchQueue.main.async { [weak model] in
                    model?.setOrientation(landscape: body == "enter")
                }
            default:
                break
            }
        }
    }
}
