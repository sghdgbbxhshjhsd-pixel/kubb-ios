import SwiftUI

/// System share sheet for the diagnostic structure file.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url],
                                 applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController,
                                context: Context) {}
}

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showDomainAlert = false
    @State private var showStats = false
    @State private var showIntro = false
    @State private var introInput = ""
    @State private var introCurrent = 0
    @State private var domainInput = ""
    @State private var buttonPos: CGPoint? = nil
    @State private var dragStartPos: CGPoint? = nil
    @State private var buttonDocked = true
    @State private var pulse = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                // Full-screen backdrop in the site header's own color
                // (sampled live from the page), so the status bar area
                // looks like the site header extending to the top edge.
                model.backdropColor
                    .ignoresSafeArea()
                    .animation(.easeInOut(duration: 0.3), value: model.backdropColor)

                // Web content fills bottom/leading/trailing to the edge;
                // only the top respects the safe area, keeping the site's
                // nav bar clear of the status bar / Dynamic Island.
                WebView(model: model)
                    .ignoresSafeArea(.container, edges: [.bottom, .leading, .trailing])

                if model.isLoading && model.progress < 1 {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .tint(.orange)
                }

                menuButton(in: geo.size)

                if model.showSplash {
                    splashOverlay
                        .transition(.opacity)
                }

                if let toast = model.toastText {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.black.opacity(0.82)))
                            .padding(.horizontal, 24)
                            .padding(.bottom, 90)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

            }
            .animation(.easeOut(duration: 0.25), value: model.showSplash)
        }
        // Status bar text follows the site theme (light text on dark
        // header, dark text if the site switches to a light theme).
        .preferredColorScheme(model.backdropIsDark ? .dark : .light)
        .sheet(isPresented: $model.showMenu) {
            menuSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $model.shareFile) { file in
            ShareSheet(url: file.url)
        }
        .alert("片头跳过设置", isPresented: $showIntro) {
            TextField("跳过秒数，如 90", text: $introInput)
                .keyboardType(.numberPad)
            Button("保存") {
                if let s = Int(introInput), s > 0 {
                    model.setIntroSetting(seconds: s)
                }
            }
            if introCurrent > 0 {
                Button("用当前进度（\(introCurrent)秒）") {
                    model.setIntroSetting(seconds: introCurrent)
                }
            }
            Button("清除本剧设置", role: .destructive) {
                model.setIntroSetting(seconds: nil)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只对当前这部剧生效，每集打开自动跳到这个秒数。手动拖过片头也会自动记住，这里可以改。")
        }
        .alert("观影统计", isPresented: $showStats) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.statsSummary)
        }
        .alert("更换域名", isPresented: $showDomainAlert) {
            TextField("https://www.kubb.tv", text: $domainInput)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.URL)
            Button("确定") { model.changeHome(to: domainInput) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("网站换域名时在这里改。可填多个域名，用逗号分隔，第一个打不开时自动切换到下一个。")
        }
    }

    /// Grouped menu panel: watching / app / stats.
    private var menuSheet: some View {
        NavigationStack {
            List {
                Section("观看") {
                    if model.hasResume {
                        Button {
                            model.showMenu = false
                            model.continueWatching()
                        } label: {
                            Label(model.resumeLabel, systemImage: "play.fill")
                        }
                    }
                    ForEach(model.recentList.prefix(10)) { entry in
                        Button {
                            model.showMenu = false
                            model.openRecent(entry)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text("看到 \(Int(entry.time / max(entry.duration, 1) * 100))%")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    if !model.recentList.isEmpty {
                        Button(role: .destructive) {
                            model.clearRecent()
                            model.showMenu = false
                        } label: {
                            Label("清空最近观看", systemImage: "trash")
                        }
                    }
                    Button {
                        model.showMenu = false
                        model.fetchIntroSetting { saved, cur in
                            introInput = saved.map(String.init) ?? ""
                            introCurrent = cur
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 0.35) { showIntro = true }
                        }
                    } label: {
                        Label("片头跳过设置", systemImage: "forward.fill")
                    }
                }
                Section("应用") {
                    Button {
                        model.showMenu = false
                        model.loadHome()
                    } label: { Label("回首页", systemImage: "house") }
                    Button {
                        model.showMenu = false
                        model.reload()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    Button {
                        model.showMenu = false
                        domainInput = model.homeURLString
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.35) { showDomainAlert = true }
                    } label: { Label("更换域名", systemImage: "globe") }
                    Button {
                        model.showMenu = false
                        model.clearCache()
                    } label: {
                        Label("清除缓存（保留登录）",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        model.toggleAdFilter()
                    } label: {
                        Label(model.adFilterEnabled
                              ? "广告过滤：开（点按关闭）"
                              : "广告过滤：关（点按开启）",
                              systemImage: "shield")
                    }
                    Button {
                        model.toggleDesktopMode()
                    } label: {
                        Label(model.pageMode == .desktopReflow
                              ? "网页版本：电脑版·手机布局（点按切换）"
                              : (model.pageMode == .mobile
                                 ? "网页版本：手机版原样（点按切换）"
                                 : "网页版本：电脑版原样·可缩放（点按切换）"),
                              systemImage: model.pageMode == .mobile
                              ? "iphone" : "desktopcomputer")
                    }
                    Button {
                        model.applyReflowNative()
                    } label: {
                        Label(model.reflowDiag,
                              systemImage: "rectangle.3.group")
                    }
                    Button {
                        model.captureCredential()
                    } label: {
                        Label(model.loginDiag,
                              systemImage: "person.crop.circle.badge.checkmark")
                    }
                    if model.rawDesktop {
                        // Tap fallback for desktop zoom (pinch is
                        // primary); menu stays open so taps can
                        // repeat down to minimum / up to maximum.
                        Button {
                            model.zoomStep(0.5)
                        } label: {
                            Label("缩小画面（当前 \(model.zoomPercent)%）",
                                  systemImage: "minus.magnifyingglass")
                        }
                        Button {
                            model.showMenu = false
                            model.zoomFit()
                        } label: {
                            Label("整页显示（100%）",
                                  systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                        Button {
                            model.zoomStep(2)
                        } label: {
                            Label("放大画面（当前 \(model.zoomPercent)%）",
                                  systemImage: "plus.magnifyingglass")
                        }
                    }
                    Button {
                        model.cycleSleepTimer()
                    } label: {
                        Label(model.sleepMinutes == 0
                              ? "睡眠定时：关（点按设置）"
                              : "睡眠定时：\(model.sleepMinutes)分钟后暂停（点按切换）",
                              systemImage: "moon.zzz")
                    }
                }
                Section("诊断") {
                    Button {
                        model.showMenu = false
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.6) {
                            model.exportStructure()
                        }
                    } label: {
                        Label("导出页面结构", systemImage: "doc.text.magnifyingglass")
                    }
                    Text("切电脑版后，分别在首页、动漫列表页、播放页各导出一次，把生成的文件发回来。导出时同时复制到剪贴板，分享不成功就粘贴发回。只含页面结构，不含账号信息。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Section("统计") {
                    Button {
                        model.showMenu = false
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.35) { showStats = true }
                    } label: {
                        Label("观影统计", systemImage: "chart.bar")
                    }
                }
            }
            .navigationTitle("酷播")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// Loading screen covering the blank period while the page loads:
    /// logo + name + progress bar on the site's own background color,
    /// fading out once content is present.
    private var splashOverlay: some View {
        ZStack {
            model.backdropColor.ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "play.fill")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 76, height: 76)
                    .background(
                        RoundedRectangle(cornerRadius: 18)
                            .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.48, blue: 0.10),
                                                          Color(red: 0.85, green: 0.25, blue: 0.05)],
                                                 startPoint: .topLeading,
                                                 endPoint: .bottomTrailing))
                    )
                    .shadow(color: .orange.opacity(0.35), radius: 18, x: 0, y: 6)
                    .scaleEffect(pulse ? 1.06 : 1.0)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                               value: pulse)
                VStack(spacing: 4) {
                    Text("酷播")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(model.backdropIsDark ? .white : .black)
                    Text(model.homeHost)
                        .font(.footnote)
                        .foregroundColor((model.backdropIsDark ? Color.white : Color.black).opacity(0.55))
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.15))
                    Capsule().fill(Color.orange)
                        .frame(width: 160 * max(0.08, min(1, model.progress)))
                        .animation(.easeOut(duration: 0.3), value: model.progress)
                }
                .frame(width: 160, height: 4)
            }
        }
        .onAppear { pulse = true }
    }

    /// Draggable menu button. On release it snaps to the nearest
    /// screen edge and docks half-hidden so it stops covering posters
    /// and text; tap still opens the menu, dragging undocks it.
    private func menuButton(in size: CGSize) -> some View {
        let defaultPos = CGPoint(x: size.width - 2, y: size.height - 90)
        let pos = buttonPos ?? defaultPos
        return Image(systemName: "play.circle.fill")
            .font(.system(size: 34))
            .foregroundStyle(.white.opacity(buttonDocked ? 0.55 : 0.9))
            .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .position(pos)
            .animation(.easeOut(duration: 0.25), value: buttonPos)
            .animation(.easeOut(duration: 0.25), value: buttonDocked)
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        if dragStartPos == nil {
                            dragStartPos = pos
                            buttonDocked = false
                        }
                        let start = dragStartPos ?? pos
                        buttonPos = CGPoint(
                            x: start.x + value.translation.width,
                            y: start.y + value.translation.height)
                    }
                    .onEnded { _ in
                        let current = buttonPos ?? defaultPos
                        let snappedX = current.x < size.width / 2
                            ? 2 : size.width - 2
                        let clampedY = min(max(current.y, 90),
                                           size.height - 70)
                        buttonPos = CGPoint(x: snappedX, y: clampedY)
                        dragStartPos = nil
                        buttonDocked = true
                    }
            )
            .onTapGesture { model.showMenu = true }
    }

}
