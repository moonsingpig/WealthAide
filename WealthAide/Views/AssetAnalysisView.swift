import SwiftUI

/// 一行一个标的：总盈亏和收益率合并卖出与持仓两部分。
private struct AssetRow: Identifiable {
    let securityId: String
    let name: String
    let code: String
    let currency: CurrencyCode
    let category: AssetCategory
    let result: AssetTotalProfit?  // 持有中但查不到现价时为 nil

    var id: String { securityId }
}

/// 资产分析：列出用户交易过的所有资产（含已清仓），展示每个资产的累计收益和累计收益率。
/// 摊薄成本法口径：累计收益 = 持仓浮动收益 + 卖出兑现收益（含持有期分红和手续费），
/// 累计收益率 = 累计收益 ÷ 累计买入金额（含买入手续费）。
/// 顶部可按地区筛选（与盈亏分析一致）；列表排序：未清仓的排前面、已清仓的排后面，
/// 各自内部按累计收益从高到低。
struct AssetAnalysisView: View {
    @ObservedObject private var store = TradeStore.shared
    @ObservedObject private var analysis = AnalysisStore.shared
    /// 筛选资产的地区。
    @State private var region: HoldingRegion = .all

    private var rows: [AssetRow] {
        Dictionary(grouping: store.trades, by: \.securityId).compactMap { securityId, trades in
            guard let latest = trades.max(by: { $0.tradedAt < $1.tradedAt }) else { return nil }
            let price = latest.manual
                ? store.manualPrices[securityId]
                : store.quotes[securityId]?.price
            let dividends = analysis.allDividends[securityId] ?? store.dividends[securityId] ?? []
            // 有手动分红记录时忽略接口分红数据，避免同一笔分红重复摊薄
            let result = AssetAnalysis.totalProfit(trades: trades,
                                                   dividendEvents: effectiveDividendEvents(
                                                    autoEvents: dividends, trades: trades),
                                                   price: price, fxRates: store.fxRates)
            return AssetRow(securityId: securityId, name: latest.name, code: latest.code,
                            currency: latest.currency, category: latest.category, result: result)
        }
        .filter { row in region.currency.map { $0 == row.currency } ?? true }
        .sorted(by: Self.sortRows)
    }

    /// 排序：未清仓的排前面、已清仓的排后面；各自内部按累计收益从高到低，
    /// 算不出累计收益的（持有中但缺现价）排在同组最后，名称兜底。
    private static func sortRows(_ lhs: AssetRow, _ rhs: AssetRow) -> Bool {
        let lhsHolding = lhs.result.map { $0.quantity > 0 } ?? true
        let rhsHolding = rhs.result.map { $0.quantity > 0 } ?? true
        if lhsHolding != rhsHolding { return lhsHolding }
        switch (lhs.result?.profit, rhs.result?.profit) {
        case let (lhsProfit?, rhsProfit?):
            if lhsProfit != rhsProfit { return lhsProfit > rhsProfit }
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            break
        }
        return lhs.name < rhs.name
    }

    var body: some View {
        VStack(spacing: 0) {
            regionPicker
            if store.trades.isEmpty {
                Spacer()
                ContentUnavailableView {
                    Label("还没有交易记录", systemImage: "chart.pie")
                } description: {
                    Text("在「交易」tab 添加交易后，这里会汇总每个资产的盈亏")
                }
                Spacer()
            } else if rows.isEmpty {
                Spacer()
                ContentUnavailableView {
                    Label("这个地区没有资产", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("换一个地区看看")
                }
                Spacer()
            } else {
                List(rows) { row in
                    AssetRowView(row: row)
                }
                .listStyle(.plain)
            }
        }
        .onAppear {
            store.refreshQuotes()
            store.refreshFx()
            store.refreshDividends()
            analysis.refresh()
        }
    }

    // ------------------------------------------------------------ 地区筛选（与盈亏分析一致）

    private var regionPicker: some View {
        Picker("", selection: $region) {
            ForEach(HoldingRegion.allCases) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}

private struct AssetRowView: View {
    let row: AssetRow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.name)
                    .font(.body.bold())
                Text(row.code)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(row.category.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            HStack(spacing: 8) {
                if let quantity = row.result?.quantity, quantity > 0 {
                    Text("持有中 \(AmountFormat.number(quantity)) 份")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("已清仓")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                if let result = row.result {
                    Text("买入 \(row.currency.symbol)\(AmountFormat.amount(result.buyAmount))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                if let result = row.result {
                    Text("累计收益 \(row.currency.symbol)\(AmountFormat.signed(result.profit)) (\(formatPercent(result.rate)))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(HoldingsView.profitColor(result.profit))
                } else {
                    Text("累计收益 --")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.vertical, 4)
    }

    private func formatPercent(_ rate: Double?) -> String {
        guard let rate else { return "--" }
        return String(format: "%+.2f%%", rate * 100)
    }
}
