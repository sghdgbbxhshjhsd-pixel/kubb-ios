import SwiftUI

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showDomainAlert = false
    @State private var domainInput = ""
    @State private var buttonOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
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

                if model.touchLocked {
                    // Blocks page touches while watching. Escape hatches:
                    // big unlock button above the tab bar, or long-press
                    // anywhere for 1 second. Lock state is not persisted,
                    // so relaunching the app also unlocks.
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .ignoresSafeArea()
                        .onLongPressGesture(minimumDuration: 1.0) {
                            model.touchLocked = false
                        }
                    VStack {
                        Spacer()
                        HStack {
                            Button {
                                model.touchLocked = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "lock.open.fill")
                                    Text("解锁")
                                        .font(.system(size: 15, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: 52)
                                .background(Capsule().fill(Color.orange.opacity(0.92)))
                                .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                            }
                            Spacer()
                        }
                        .padding(.leading, 16)
                        .padding(.bottom, 110)
                    }
                    .zIndex(10)
                }
            }
            .animation(.easeOut(duration: 0.25), value: model.showSplash)
        }
        // Status bar text follows the site theme (light text on dark
        // header, dark text if the site switches to a light theme).
        .preferredColorScheme(model.backdropIsDark ? .dark : .light)
        .confirmationDialog("酷播", isPresented: $model.showMenu, titleVisibility: .visible) {
            Button("回首页") { model.loadHome() }
            Button("刷新") { model.reload() }
            Button("更换域名") {
                domainInput = model.homeURLString
                showDomainAlert = true
            }
            Button("清除缓存（保留登录）") { model.clearCache() }
            Button(model.adFilterEnabled ? "广告过滤：开（点按关闭）" : "广告过滤：关（点按开启）") {
                model.toggleAdFilter()
            }
            Button(model.sleepMinutes == 0
                   ? "睡眠定时：关（点按设置）"
                   : "睡眠定时：\(model.sleepMinutes)分钟后暂停（点按切换）") {
                model.cycleSleepTimer()
            }
            Button("防误触锁定") { model.touchLocked = true }
            Button("取消", role: .cancel) {}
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

    /// Small draggable button; tap opens the menu. Kept semi-transparent
    /// so it does not fight with the site's own UI.
    private func menuButton(in size: CGSize) -> some View {
        Image(systemName: "play.circle.fill")
            .font(.system(size: 34))
            .foregroundStyle(.white.opacity(0.85))
            .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .position(x: size.width - 36 + buttonOffset.width,
                      y: size.height - 90 + buttonOffset.height)
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        buttonOffset = CGSize(
                            width: dragStartOffset.width + value.translation.width,
                            height: dragStartOffset.height + value.translation.height
                        )
                    }
                    .onEnded { _ in
                        // Clamp inside the screen so it cannot get lost.
                        let x = min(max(buttonOffset.width, -(size.width - 72)), 0)
                        let y = min(max(buttonOffset.height, -(size.height - 180)), 40)
                        buttonOffset = CGSize(width: x, height: y)
                        dragStartOffset = buttonOffset
                    }
            )
            .onTapGesture { model.showMenu = true }
    }
}
