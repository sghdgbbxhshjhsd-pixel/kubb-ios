import SwiftUI

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showMenu = false
    @State private var showDomainAlert = false
    @State private var domainInput = ""

    var body: some View {
        // Same framing as CF优选: native title bar on top, content below,
        // everything inside the safe area so nothing slides under the
        // status bar / Dynamic Island. Background fills the safe areas.
        VStack(spacing: 0) {
            topBar
            if model.isLoading && model.progress < 1 {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(.orange)
            }
            WebView(model: model)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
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

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "play.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.48, blue: 0.10),
                                                      Color(red: 0.85, green: 0.25, blue: 0.05)],
                                             startPoint: .topLeading,
                                             endPoint: .bottomTrailing))
                )
            VStack(alignment: .leading, spacing: 0) {
                Text("酷播").font(.title3.bold()).foregroundColor(.white)
                Text(model.homeHost)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.6))
            }
            Spacer()
            barButton("house.fill") { model.loadHome() }
            barButton("arrow.clockwise") { model.reload() }
            barButton("ellipsis.circle.fill") { showMenu = true }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.12)).frame(height: 0.5)
        }
    }

    private func barButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .foregroundColor(.white.opacity(0.9))
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
