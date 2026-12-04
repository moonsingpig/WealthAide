import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case quotes = "行情"
    case analysis = "分析"
    case trading = "交易"
    case news = "资讯"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .quotes: "chart.line.uptrend.xyaxis"
        case .analysis: "chart.pie"
        case .trading: "arrow.left.arrow.right"
        case .news: "newspaper"
        }
    }
}

struct MainTabView: View {
    @State private var selection: AppTab = .quotes

    var body: some View {
        TabView(selection: $selection) {
            ForEach(AppTab.allCases) { tab in
                content(for: tab)
                    .tabItem { Label(tab.rawValue, systemImage: tab.iconName) }
                    .tag(tab)
            }
        }
    }

    @ViewBuilder
    private func content(for tab: AppTab) -> some View {
        switch tab {
        case .quotes: QuotesView()
        case .analysis: AnalysisView()
        case .trading: TradingView()
        case .news: NewsView()
        }
    }
}

#Preview {
    MainTabView()
}
