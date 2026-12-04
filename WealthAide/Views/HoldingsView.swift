import SwiftUI

/// 持仓列表：由交易记录聚合得出，展示在行情 tab 的「持仓」顶 tab 下。
/// 总价值按当前汇率折算，可切换货币单位；手动标的（私募等）价格由用户手动维护为
/// 价格记录（日期+价格序列，云端同步），最新记录即当前价，点铅笔进入价格管理界面。
/// 「全部」地区下点「排序」可拖动调整持仓顺序，顺序云端同步（TradeStore.holdingOrder）。
/// 每笔持仓展示摊薄成本法下的持仓浮动收益（分红摊入成本、卖出按成本结转、含手续费）和当日收益：
/// 正收益红色、负收益绿色、持平灰色。金额整数部分按千分位分节（每 3 位一个逗号）。
struct HoldingsView: View {
    @ObservedObject private var store = TradeStore.shared
    /// 总价值展示的货币单位。
    @State private var displayCurrency: CurrencyCode = .CNY
    /// 收益统计的地区。
    @State private var region: HoldingRegion = .all
    @State private var renamingHolding: Holding?
    @State private var renameInput = ""
    @State private var pricingHolding: Holding?
    @State private var priceInput = ""
    /// 正在管理价格记录的手动标的（价格管理界面）。
    @State private var managingHolding: Holding?
    /// 是否处于手动排序模式（只在「全部」地区下可排序，与关注列表一致）。
    @State private var isReordering = false

    /// 当前筛选地区下的持仓（按用户手动调整过的顺序）。
    private var filteredHoldings: [Holding] {
        store.orderedHoldings.filter(region.contains)
    }

    /// 持仓总价值（折算成 displayCurrency）。价格或汇率缺失的持仓不计入。
    private var totalValue: Double? {
        var total = 0.0
        var counted = false
        for holding in filteredHoldings {
            guard let price = store.price(for: holding) else { continue }
            let value = holding.quantity * price
            guard let converted = convert(value, from: holding.currency) else { continue }
            total += converted
            counted = true
        }
        return counted ? total : nil
    }

    /// 持仓收益汇总与当日收益汇总（折算成 displayCurrency）。价格或汇率缺失的持仓不计入。
    private var profitSummary: (profit: Double, rate: Double?, daily: Double?, dailyRate: Double?)? {
        var profit = 0.0
        var costBasis = 0.0
        var daily = 0.0
        var prevValue = 0.0
        var counted = false
        var countedDaily = false
        for holding in filteredHoldings {
            guard let holdingProfit = store.profit(for: holding),
                  let converted = convert(holdingProfit.profit, from: holding.currency) else { continue }
            profit += converted
            costBasis += convert(holdingProfit.costBasis, from: holding.currency) ?? 0
            if let holdingDaily = holdingProfit.daily,
               let convertedDaily = convert(holdingDaily, from: holding.currency) {
                daily += convertedDaily
                prevValue += holdingProfit.prevValue.flatMap { convert($0, from: holding.currency) } ?? 0
                countedDaily = true
            }
            counted = true
        }
        guard counted else { return nil }
        let rate = costBasis > 0 ? profit / costBasis : nil
        let dailyRate = prevValue > 0 ? daily / prevValue : nil
        return (profit, rate, countedDaily ? daily : nil, countedDaily ? dailyRate : nil)
    }

    /// 是否有持仓因为缺少汇率而无法计入总价值。
    private var needsFx: Bool {
        store.fxRates == nil && filteredHoldings.contains { $0.currency != displayCurrency }
    }

    private func convert(_ value: Double, from currency: CurrencyCode) -> Double? {
        guard let fxRates = store.fxRates else { return currency == displayCurrency ? value : nil }
        return fxRates.convert(value, from: currency, to: displayCurrency)
    }

    /// 收益颜色：正收益红色、负收益绿色、持平灰色（与行情涨跌配色一致）。
    static func profitColor(_ value: Double?) -> Color {
        guard let value else { return .secondary }
        if value > 0 { return .red }
        if value < 0 { return .green }
        return .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            regionPicker
            totalHeader
            if store.holdings.isEmpty {
                ContentUnavailableView {
                    Label("还没有持仓", systemImage: "briefcase")
                } description: {
                    Text("在「交易」tab 添加买入记录后，这里会自动生成持仓")
                }
            } else if filteredHoldings.isEmpty {
                ContentUnavailableView {
                    Label("这个地区没有持仓", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("换一个地区看看")
                }
            } else {
                List {
                    ForEach(filteredHoldings) { holding in
                        HoldingRow(holding: holding,
                                   quote: store.quotes[holding.securityId],
                                   manualPrice: store.manualPrices[holding.securityId],
                                   profit: store.profit(for: holding),
                                   onRename: {
                                       renamingHolding = holding
                                       renameInput = holding.name
                                   },
                                   onCategoryChange: { store.updateCategory(for: holding.securityId, to: $0) },
                                   onManualPrice: {
                                       // 手动标的进入价格管理界面；线上标的缺报价时保留快速输入
                                       if holding.manual {
                                           managingHolding = holding
                                       } else {
                                           pricingHolding = holding
                                           priceInput = store.manualPrices[holding.securityId]
                                               .map(Self.formatPlain) ?? ""
                                       }
                                   })
                    }
                    .onMove { source, destination in
                        store.moveHoldings(from: source, to: destination)
                    }
                }
                .listStyle(.plain)
                .environment(\.editMode, .constant(isReordering ? .active : .inactive))
            }
        }
        .onAppear {
            store.refreshFx()
            store.refreshDividends()
        }
        .onDisappear {
            isReordering = false
        }
        .sheet(item: $renamingHolding) { holding in
            inputSheet(title: "修改资产名称", placeholder: "资产名称", text: $renameInput) {
                store.rename(securityId: holding.securityId, to: renameInput)
            }
        }
        .sheet(item: $pricingHolding) { holding in
            inputSheet(title: "手动输入当前价格", placeholder: "价格", text: $priceInput, keyboard: .decimalPad) {
                if let price = Double(priceInput), price >= 0 {
                    store.setManualPrice(price, for: holding.securityId)
                }
            }
        }
        .sheet(item: $managingHolding) { holding in
            ManualPricesView(holding: holding)
        }
    }

    // ------------------------------------------------------------ 地区筛选（持仓列表正上方）

    /// 地区分段选择；切换地区时货币单位联动（全部→人民币，其余→该地区计价币种）。
    /// 「全部」地区下右侧出现排序按钮，进入后拖动调整持仓顺序（筛选状态下不支持，与关注列表一致）。
    private var regionPicker: some View {
        HStack(spacing: 8) {
            Picker("", selection: $region) {
                ForEach(HoldingRegion.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: region) { _, newRegion in
                displayCurrency = newRegion.currency ?? .CNY
                // 筛选状态下不支持拖动排序
                if newRegion != .all { isReordering = false }
            }
            if region == .all {
                Button(isReordering ? "完成" : "排序") {
                    isReordering.toggle()
                }
                .font(.subheadline)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    // ------------------------------------------------------------ 总价值与收益汇总（地区筛选下、持仓列表上）

    private var totalHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 标题行：左侧「持仓总市值」，右侧货币单位选择
            HStack(alignment: .firstTextBaseline) {
                Text("持仓总市值")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(CurrencyCode.allCases) { currency in
                        Button(currency.displayName) { displayCurrency = currency }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text(displayCurrency.displayName)
                            .font(.subheadline)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                    }
                    .foregroundStyle(Color.accentColor)
                }
            }
            Text(totalValue.map { AmountFormat.amount($0) } ?? "--")
                .font(.largeTitle.bold().monospacedDigit())
            // 持仓收益和当日收益：优先一行放下（放不下时先用小一号字体），
            // 实在放不下再排成两行，任何情况下都不折行
            if let summary = profitSummary {
                ViewThatFits(in: .horizontal) {
                    profitSummaryRow(summary, amountFont: .subheadline)
                        .fixedSize(horizontal: true, vertical: false)
                    profitSummaryRow(summary, amountFont: .footnote)
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) {
                        profitItem("持仓收益", amount: summary.profit, rate: summary.rate,
                                   amountFont: .subheadline)
                        if let daily = summary.daily {
                            profitItem("当日收益", amount: daily, rate: summary.dailyRate,
                                       amountFont: .subheadline)
                        }
                    }
                }
            }
            if needsFx {
                Text("汇率不可用，部分持仓未计入")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    /// 持仓收益和当日收益排成一行（收益汇总用，配合 ViewThatFits 选择字号）。
    private func profitSummaryRow(_ summary: (profit: Double, rate: Double?, daily: Double?,
                                              dailyRate: Double?), amountFont: Font) -> some View {
        HStack(alignment: .top, spacing: 24) {
            profitItem("持仓收益", amount: summary.profit, rate: summary.rate, amountFont: amountFont)
            if let daily = summary.daily {
                profitItem("当日收益", amount: daily, rate: summary.dailyRate, amountFont: amountFont)
            }
        }
    }

    /// 一项收益统计：灰色小标题在上，带正负号的金额和百分比在下。金额永远不折行。
    private func profitItem(_ title: String, amount: Double, rate: Double?,
                            amountFont: Font) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(AmountFormat.signed(amount)) (\(formatPercent(rate)))")
                .font(amountFont.monospacedDigit())
                .foregroundStyle(Self.profitColor(amount))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private func formatPercent(_ rate: Double?) -> String {
        guard let rate else { return "--" }
        return String(format: "%+.2f%%", rate * 100)
    }

    // ------------------------------------------------------------ 输入弹层（改名 / 手动价格）

    private func inputSheet(title: String, placeholder: String, text: Binding<String>,
                            keyboard: UIKeyboardType = .default, onSave: @escaping () -> Void) -> some View {
        NavigationStack {
            Form {
                TextField(placeholder, text: text)
                    .keyboardType(keyboard)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        renamingHolding = nil
                        pricingHolding = nil
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        onSave()
                        renamingHolding = nil
                        pricingHolding = nil
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    /// 手动价格输入框的预填格式：不带分节逗号，保证能直接解析。
    static func formatPlain(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(format: "%.4f", value)
    }
}

/// 持仓列表里的一行：名称、代码、数量、货币、当前价格、总价值、摊薄成本价、剩余持仓成本、收益和类别。
private struct HoldingRow: View {
    let holding: Holding
    let quote: Quote?
    let manualPrice: Double?
    let profit: HoldingProfit?
    let onRename: () -> Void
    let onCategoryChange: (AssetCategory) -> Void
    let onManualPrice: () -> Void

    /// 展示价格：线上标的用行情报价，手动标的用用户输入的价格。
    private var price: Double? {
        holding.manual ? manualPrice : quote?.price
    }

    /// 查不到价格时提示用户手动输入（手动标的，或行情拉取失败）。
    private var priceMissing: Bool {
        price == nil
    }

    private var totalValue: Double? {
        price.map { holding.quantity * $0 }
    }

    /// 展示用的成本价：摊薄成本法口径（分红摊入、卖出结转、含手续费），与收益/收益率一致；
    /// 价格缺失算不出收益时退回买入均价口径。
    private var displayUnitCost: Double {
        profit.flatMap { $0.unitCost(quantity: holding.quantity) } ?? holding.costPrice
    }

    /// 展示用的持仓成本：摊薄成本法下的剩余持仓总成本；无收益数据时退回买入均价 × 数量。
    private var displayCost: Double {
        profit?.costBasis ?? holding.cost
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                // 资产名称支持手动编辑
                Button(action: onRename) {
                    Text(holding.name)
                        .font(.body.bold())
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                Text(holding.code)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                // 标的类别可修改，修改后同步到交易记录
                Menu {
                    ForEach(AssetCategory.allCases) { category in
                        Button(category.rawValue) { onCategoryChange(category) }
                    }
                } label: {
                    Text(holding.category.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }
            }

            HStack(spacing: 8) {
                Text("\(AmountFormat.number(holding.quantity)) 份")
                    .font(.subheadline.monospacedDigit())
                Text(holding.currency.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("成本价 \(holding.currency.symbol)\(AmountFormat.amount(displayUnitCost))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("成本 \(holding.currency.symbol)\(AmountFormat.amount(displayCost))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text("现价 \(price.map { holding.currency.symbol + AmountFormat.amount($0) } ?? "--")")
                    .font(.subheadline.monospacedDigit())
                // 价格旁边的小提示：查不到价格时点这里手动输入
                if holding.manual || priceMissing {
                    Button(action: onManualPrice) {
                        Image(systemName: "pencil.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                if holding.manual, manualPrice != nil {
                    Text("手动价")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("价值 \(totalValue.map { holding.currency.symbol + AmountFormat.amount($0) } ?? "--")")
                    .font(.subheadline.monospacedDigit())
            }

            // 持仓浮动收益（摊薄成本法）和当日收益：正红、负绿、持平灰。
            // 优先收益金额/收益率/当日收益/当日收益率四项放一行（逐级缩小字号），
            // 实在放不下就收益一行、当日一行，任何情况不折行
            ViewThatFits(in: .horizontal) {
                profitLine(font: .subheadline)
                profitLine(font: .footnote)
                profitLine(font: .caption)
                VStack(alignment: .leading, spacing: 2) {
                    profitPart(font: .subheadline)
                    dailyPart(font: .subheadline)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// 收益和当日收益排一行（ViewThatFits 逐级尝试的字号）。当日在右端。
    private func profitLine(font: Font) -> some View {
        HStack(spacing: 12) {
            profitPart(font: font)
            Spacer()
            dailyPart(font: font)
        }
    }

    /// 持仓浮动收益：「收益 HK$-1,234.56 (-12.34%)」。永远不折行。
    private func profitPart(font: Font) -> some View {
        Group {
            if let profit {
                Text("收益 \(signedAmount(profit.profit)) (\(formatPercent(profit.rate)))")
                    .foregroundStyle(HoldingsView.profitColor(profit.profit))
            } else {
                Text("收益 --")
                    .foregroundStyle(.secondary)
            }
        }
        .font(font.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    /// 当日收益：「当日 HK$-1,234.56 (-0.68%)」，没有当日数据时不展示。永远不折行。
    @ViewBuilder
    private func dailyPart(font: Font) -> some View {
        if let daily = profit?.daily {
            Text("当日 \(signedAmount(daily)) (\(formatPercent(profit?.dailyRate)))")
                .font(font.monospacedDigit())
                .foregroundStyle(HoldingsView.profitColor(daily))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private func signedAmount(_ value: Double) -> String {
        holding.currency.symbol + AmountFormat.signed(value)
    }

    private func formatPercent(_ rate: Double?) -> String {
        guard let rate else { return "--" }
        return String(format: "%+.2f%%", rate * 100)
    }
}
