import SwiftUI

/// 组合分析：用户把若干持仓资产组成投资组合，并给每类资产设置占比上下限。
/// 列表页显示全部组合（超阈值的组合带提醒图标）；点进组合查看各类资产占比，
/// 超阈值（低于下限或高于上限）的类别用红色标识。
struct PortfolioAnalysisView: View {
    @ObservedObject private var portfolioStore = PortfolioStore.shared
    @ObservedObject private var tradeStore = TradeStore.shared
    /// 新建组合弹层。
    @State private var creating = false

    var body: some View {
        Group {
            if portfolioStore.portfolios.isEmpty {
                VStack {
                    Spacer()
                    ContentUnavailableView {
                        Label("还没有投资组合", systemImage: "folder")
                    } description: {
                        Text("把若干持仓资产组成一个组合，按类别观察占比是否超出设置的阈值")
                    }
                    Button("新建投资组合") { creating = true }
                        .buttonStyle(.borderedProminent)
                    Spacer()
                }
            } else {
                List {
                    ForEach(portfolioStore.portfolios) { portfolio in
                        NavigationLink {
                            PortfolioDetailView(portfolio: portfolio)
                        } label: {
                            PortfolioRow(portfolio: portfolio)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                portfolioStore.delete(id: portfolio.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    Button { creating = true } label: {
                        Label("新建投资组合", systemImage: "plus.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .listStyle(.plain)
            }
        }
        .sheet(isPresented: $creating) {
            PortfolioEditSheet(portfolio: nil) { name, securityIds in
                portfolioStore.add(name: name, securityIds: securityIds)
            }
        }
        .onAppear {
            portfolioStore.refreshFromCloud()
            tradeStore.refreshQuotes()
            tradeStore.refreshFx()
            tradeStore.refreshDividends()
        }
        .overlay(alignment: .top) {
            if let syncError = portfolioStore.syncError {
                Text(syncError)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }
    }
}

/// 组合列表里的一行：名称、资产数、总市值和超阈值提醒图标。
private struct PortfolioRow: View {
    let portfolio: Portfolio
    @ObservedObject private var tradeStore = TradeStore.shared

    private var result: (shares: [CategoryShare], totalValue: Double, missingCount: Int) {
        PortfolioAnalysis.categoryShares(portfolio: portfolio,
                                         holdings: Self.holdingsById(tradeStore),
                                         prices: Self.prices(tradeStore),
                                         target: .CNY, fx: tradeStore.fxRates)
    }

    /// 持仓字典：securityId -> 当前持仓。
    static func holdingsById(_ store: TradeStore) -> [String: Holding] {
        Dictionary(uniqueKeysWithValues: store.holdings.map { ($0.securityId, $0) })
    }

    /// 现价字典：securityId -> 展示价格（线上=行情价，手动=手动价）。
    static func prices(_ store: TradeStore) -> [String: Double] {
        store.holdings.reduce(into: [:]) { result, holding in
            if let price = store.price(for: holding) {
                result[holding.securityId] = price
            }
        }
    }

    var body: some View {
        let result = result
        let breach = result.shares.contains { $0.breach }
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(portfolio.name)
                    .font(.body.bold())
                Text("\(portfolio.securityIds.count) 个资产 · 总市值 ¥\(AmountFormat.amount(result.totalValue))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if breach {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// 组合详情：各类资产在组合总市值中的占比，支持设置每类资产的占比上下限。
/// 类别按固定顺序展示（债券基金/稳健股票/高成长股票/黄金/私募/现金），
/// 组合里没有的类别价值为 0 也展示，方便设置阈值。
struct PortfolioDetailView: View {
    @State private var portfolio: Portfolio
    @ObservedObject private var portfolioStore = PortfolioStore.shared
    @ObservedObject private var tradeStore = TradeStore.shared
    /// 正在编辑阈值的类别。
    @State private var editingCategory: AssetCategory?
    /// 正在编辑组合（名称/成员）。
    @State private var editingPortfolio = false

    init(portfolio: Portfolio) {
        _portfolio = State(initialValue: portfolio)
    }

    private var result: (shares: [CategoryShare], totalValue: Double, missingCount: Int) {
        PortfolioAnalysis.categoryShares(portfolio: portfolio,
                                         holdings: PortfolioRow.holdingsById(tradeStore),
                                         prices: PortfolioRow.prices(tradeStore),
                                         target: .CNY, fx: tradeStore.fxRates)
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("组合总市值")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("¥\(AmountFormat.amount(result.totalValue))")
                        .font(.title3.bold().monospacedDigit())
                }
                if result.missingCount > 0 {
                    Text("\(result.missingCount) 个资产缺少价格，未计入占比")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("各类资产占比") {
                ForEach(result.shares) { share in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(share.category.rawValue)
                                .font(.subheadline.bold())
                                .foregroundStyle(share.breach ? Color.red : Color.primary)
                            Spacer()
                            Text("¥\(AmountFormat.amount(share.value))")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(share.breach ? Color.red : Color.primary)
                            Text(String(format: "%.1f%%", share.share * 100))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(share.breach ? Color.red : Color.secondary)
                                .frame(width: 60, alignment: .trailing)
                        }
                        HStack {
                            Text(thresholdText(share.category))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                editingCategory = share.category
                            } label: {
                                Text("设置阈值")
                                    .font(.caption)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(portfolio.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("编辑") { editingPortfolio = true }
            }
        }
        .onChange(of: portfolioStore.portfolios) { _, updated in
            // 云端同步或本地修改后刷新当前详情
            if let fresh = updated.first(where: { $0.id == portfolio.id }) {
                portfolio = fresh
            }
        }
        .sheet(item: $editingCategory) { category in
            ThresholdEditSheet(category: category,
                               threshold: portfolio.threshold(for: category)) { threshold in
                var updated = portfolio
                updated.thresholds[category.rawValue] = threshold
                portfolioStore.update(updated)
                portfolio = updated
            }
        }
        .sheet(isPresented: $editingPortfolio) {
            PortfolioEditSheet(portfolio: portfolio) { name, securityIds in
                var updated = portfolio
                updated.name = name
                updated.securityIds = securityIds
                portfolioStore.update(updated)
                portfolio = updated
            }
        }
    }

    private func thresholdText(_ category: AssetCategory) -> String {
        guard let threshold = portfolio.threshold(for: category) else {
            return "未设置阈值"
        }
        let minText = threshold.min.map { "下限 \(AmountFormat.number($0))%" } ?? "不限下限"
        let maxText = threshold.max.map { "上限 \(AmountFormat.number($0))%" } ?? "不限上限"
        return "\(minText) · \(maxText)"
    }
}

/// 新建/编辑组合的弹层：组合名称 + 从当前持仓里勾选成员。
struct PortfolioEditSheet: View {
    /// nil 表示新建。
    let portfolio: Portfolio?
    let onSave: (String, [String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tradeStore = TradeStore.shared
    @State private var name = ""
    @State private var selected: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("组合名称", text: $name)
                }
                Section("选择组合里的资产（当前持仓）") {
                    if tradeStore.holdings.isEmpty {
                        Text("还没有持仓，先去「交易」tab 添加交易记录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(tradeStore.holdings) { holding in
                            Button {
                                if selected.contains(holding.securityId) {
                                    selected.remove(holding.securityId)
                                } else {
                                    selected.insert(holding.securityId)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: selected.contains(holding.securityId)
                                          ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(Color.accentColor)
                                    Text(holding.name)
                                    Text(holding.code)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(holding.category.rawValue)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(portfolio == nil ? "新建投资组合" : "编辑投资组合")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onSave(name.trimmingCharacters(in: .whitespaces), Array(selected))
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || selected.isEmpty)
                }
            }
            .onAppear {
                name = portfolio?.name ?? ""
                // 编辑时只预选仍是持仓的成员（已卖出的成员不再计入）
                let heldIds = Set(tradeStore.holdings.map(\.securityId))
                selected = Set(portfolio?.securityIds.filter(heldIds.contains) ?? [])
            }
        }
    }
}

/// 设置某类资产占比阈值的弹层：下限和上限都是百分比，留空表示不限制。
struct ThresholdEditSheet: View {
    let category: AssetCategory
    let threshold: PortfolioThreshold?
    let onSave: (PortfolioThreshold) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var minInput = ""
    @State private var maxInput = ""

    /// 保存按钮可用：输入合法（空或 0-100 的数字）且下限 ≤ 上限。
    private var canSave: Bool {
        Self.parse(minInput) != nil && Self.parse(maxInput) != nil
    }

    /// 解析输入：空字符串合法（nil），数字必须在 0-100。
    private static func parse(_ text: String) -> Double?? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .some(nil) }
        guard let value = Double(trimmed), value >= 0, value <= 100 else { return nil }
        return .some(value)
    }

    var body: some View {
        let minValue = Self.parse(minInput) ?? nil
        let maxValue = Self.parse(maxInput) ?? nil
        let orderValid = minValue == nil || maxValue == nil || minValue! <= maxValue!
        return NavigationStack {
            Form {
                Section {
                    TextField("下限占比（%）", text: $minInput)
                        .keyboardType(.decimalPad)
                    TextField("上限占比（%）", text: $maxInput)
                        .keyboardType(.decimalPad)
                } footer: {
                    Text("占比为该类资产市值占组合总市值的比例。留空表示不限制该方向。")
                }
            }
            .navigationTitle(category.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onSave(PortfolioThreshold(min: minValue, max: maxValue))
                        dismiss()
                    }
                    .disabled(!canSave || !orderValid)
                }
            }
            .onAppear {
                minInput = threshold?.min.map(HoldingsView.formatPlain) ?? ""
                maxInput = threshold?.max.map(HoldingsView.formatPlain) ?? ""
            }
        }
        .presentationDetents([.medium])
    }
}
