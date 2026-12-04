import SwiftUI

@main
struct WealthAideApp: App {
    @StateObject private var authViewModel = AuthViewModel()

    var body: some Scene {
        WindowGroup {
            Group {
                switch authViewModel.state {
                case .signedOut:
                    // 每次启动都先显示登录选择页
                    LoginView()
                case .signedIn:
                    MainTabView()
                }
            }
            .environmentObject(authViewModel)
            // 登录成功后按账号加载关注列表和交易记录（云端同步），退出登录时清空内存数据
            .onChange(of: authViewModel.signedInCredential?.account.id) { _, _ in
                if let credential = authViewModel.signedInCredential {
                    WatchlistStore.shared.load(for: credential.account)
                    TradeStore.shared.load(for: credential.account)
                    PortfolioStore.shared.load(for: credential.account)
                } else {
                    WatchlistStore.shared.clear()
                    TradeStore.shared.clear()
                    PortfolioStore.shared.clear()
                }
            }
        }
    }
}