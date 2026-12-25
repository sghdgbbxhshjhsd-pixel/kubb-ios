import SwiftUI

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showMenu = false
    @State private var showDomainAlert = false
    @State private var domainInput = ""
    @State private var buttonOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero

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
            }
        }
        // Status bar text follows the site theme (light text on dark
        // header, dark text if the site switches to a light theme).
        .preferredColorScheme(model.backdropIsDark ? .dark : .light)
        .confirmationDialog("酷播", isPresented: $showMenu, titleVisibility: .visible) {
            Button("回首页") { model.loadHome() }
            Button("刷新") { model.reload() }
            Button("更换域名") {
                domainInput = model.homeURLString
                showDomainAlert = true
            }
            Button("清除缓存（保留登录）") { model.clearCache() }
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
            Text("网站换域名时在这里改，填域名或完整网址都可以。")
        }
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
            .onTapGesture { showMenu = true }
    }
}
