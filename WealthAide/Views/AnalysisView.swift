import SwiftUI

/// 分析 tab：盈亏分析 / 组合分析 / 资产分析 三个顶 tab。
struct AnalysisView: View {
    private enum AnalysisTab: String, CaseIterable, Identifiable {
        case profit = "盈亏分析"
        case portfolio = "组合分析"
        case asset = "资产分析"

        var id: String { rawValue }
    }

    @State private var tab: AnalysisTab = .profit

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    AccountLinkButton()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                Picker("", selection: $tab) {
                    ForEach(AnalysisTab.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
                switch tab {
                case .profit:
                    ProfitAnalysisView()
                case .portfolio:
                    PortfolioAnalysisView()
                case .asset:
                    AssetAnalysisView()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

#Preview {
    AnalysisView()
        .environmentObject(AuthViewModel())
}
