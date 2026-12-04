import SwiftUI

/// 年月（筛选交易时间范围用），如 2026年12月。
private struct MonthYear: Comparable, Hashable {
    let year: Int
    let month: Int

    static func < (lhs: MonthYear, rhs: MonthYear) -> Bool {
        (lhs.year, lhs.month) < (rhs.year, rhs.month)
    }

    var label: String { "\(year)年\(String(format: "%02d", month))月" }

    static func of(_ date: Date) -> MonthYear {
        let components = Calendar.current.dateComponents([.year, .month], from: date)
        return MonthYear(year: components.year ?? 0, month: components.month ?? 0)
    }
}

struct TradingView: View {
    @ObservedObject private var store = TradeStore.shared
    @State private var sideFilter: TradeSide?
    @State private var categoryFilter: AssetCategory?
    @State private var currencyFilter: CurrencyCode?
    @State private var startMonth: MonthYear?
    @State private var endMonth: MonthYear?
    @State private var isPickingRange = false
    /// 放大镜按标的筛选：选中后只显示该标的的全部记录。
    @State private var assetFilter: Holding?
    @State private var isPickingAsset = false
    /// 分页：每页条数，点击「加载更多」翻页。
    @State private var pageLimit = TradingView.pageSize
    @State private var addingTrade = false
    @State private var editingTrade: TradeRecord?

    private static let pageSize = 50

    private var filteredTrades: [TradeRecord] {
        store.trades.filter { trade in
            if let sideFilter, trade.side != sideFilter { return false }
            if let categoryFilter, trade.category != categoryFilter { return false }
            if let currencyFilter, trade.currency != currencyFilter { return false }
            if let assetFilter, trade.securityId != assetFilter.securityId { return false }
            let month = MonthYear.of(Date(timeIntervalSince1970: trade.tradedAt))
            if let startMonth, month < startMonth { return false }
            if let endMonth, month > endMonth { return false }
            return true
        }
        .sorted { $0.tradedAt > $1.tradedAt }  // 一律按时间从近到远排序
    }

    /// 分页后当前可见的记录。
    private var visibleTrades: [TradeRecord] {
        Array(filteredTrades.prefix(pageLimit))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                if let syncError = store.syncError {
                    Text(syncError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                filterSection
                tradeList
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .onAppear {
            // 进入交易 tab 从云端刷新一次交易记录
            store.refreshFromCloud()
        }
        .sheet(isPresented: $addingTrade) {
            AddTradeView()
        }
        .sheet(item: $editingTrade) { trade in
            EditTradeView(trade: trade)
        }
        .sheet(isPresented: $isPickingRange) {
            MonthRangeSheet(start: startMonth, end: endMonth) { start, end in
                startMonth = start
                endMonth = end
                resetPaging()
            }
        }
        .sheet(isPresented: $isPickingAsset) {
            AssetSearchSheet(holdings: store.holdings) { holding in
                assetFilter = holding
                resetPaging()
            }
        }
    }

    // ------------------------------------------------------------ 顶栏：添加按钮 + 账号入口

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                addingTrade = true
            } label: {
                Label("添加交易", systemImage: "plus.circle.fill")
                    .font(.subheadline.bold())
            }
            .foregroundStyle(Color.accentColor)
            Spacer()
            AccountLinkButton()
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    // ------------------------------------------------------------ 筛选区

    /// 筛选项分两行：第一行是交易类型、类别、币种三个折叠下拉（选择后自动收起），
    /// 最右侧是放大镜（按标的筛选）；第二行是时间范围，右侧显示选中的资产名称。
    private var filterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // 买入/卖出/分红筛选
                Menu {
                    Button("全部类型") { sideFilter = nil; resetPaging() }
                    ForEach(TradeSide.allCases) { side in
                        Button(side.displayName) { sideFilter = side; resetPaging() }
                    }
                } label: {
                    dropdownLabel(sideFilter?.displayName ?? "全部类型", isActive: sideFilter != nil)
                }

                // 资产类别筛选
                Menu {
                    Button("全部类别") { categoryFilter = nil; resetPaging() }
                    ForEach(AssetCategory.allCases) { category in
                        Button(category.rawValue) { categoryFilter = category; resetPaging() }
                    }
                } label: {
                    dropdownLabel(categoryFilter?.rawValue ?? "全部类别", isActive: categoryFilter != nil)
                }

                // 资产币种筛选
                Menu {
                    Button("全部币种") { currencyFilter = nil; resetPaging() }
                    ForEach(CurrencyCode.allCases) { currency in
                        Button(currency.displayName) { currencyFilter = currency; resetPaging() }
                    }
                } label: {
                    dropdownLabel(currencyFilter?.displayName ?? "全部币种", isActive: currencyFilter != nil)
                }
                Spacer()
                // 按标的筛选：输入持仓资产编号，显示该标的的全部记录
                Button {
                    isPickingAsset = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.bold())
                        .foregroundStyle(assetFilter != nil ? .white : .primary)
                        .padding(8)
                        .background(assetFilter != nil ? Color.accentColor : Color.secondary.opacity(0.15), in: Circle())
                }
            }

            // 时间范围筛选 + 选中标的的名称展示
            HStack {
                Button {
                    isPickingRange = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "calendar")
                        Text(rangeLabel)
                    }
                    .font(.subheadline)
                    .foregroundStyle(startMonth != nil ? Color.accentColor : .secondary)
                }
                Spacer()
                if let assetFilter {
                    HStack(spacing: 4) {
                        Text("\(assetFilter.name) \(assetFilter.code)")
                            .font(.subheadline)
                            .lineLimit(1)
                        Button {
                            self.assetFilter = nil
                            resetPaging()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    /// 下拉筛选的胶囊标签：显示当前选择，点击展开下拉列表，选择后自动折叠。
    private func dropdownLabel(_ title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.subheadline)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.caption2)
        }
        .foregroundStyle(isActive ? .white : .primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isActive ? Color.accentColor : Color.secondary.opacity(0.15), in: Capsule())
    }

    private var rangeLabel: String {
        if let startMonth, let endMonth {
            return "\(startMonth.label) - \(endMonth.label)"
        }
        return "时间范围"
    }

    private func resetPaging() {
        pageLimit = TradingView.pageSize
    }

    // ------------------------------------------------------------ 交易记录列表（分页显示）

    @ViewBuilder
    private var tradeList: some View {
        if store.trades.isEmpty {
            ContentUnavailableView {
                Label("还没有交易记录", systemImage: "arrow.left.arrow.right")
            } description: {
                Text("点左上角「添加交易」记录买入、卖出或分红")
            }
        } else if filteredTrades.isEmpty {
            ContentUnavailableView {
                Label("没有符合条件的记录", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("调整筛选条件后再看看")
            }
        } else {
            List {
                ForEach(visibleTrades) { trade in
                    TradeRow(trade: trade) {
                        editingTrade = trade
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        store.delete(id: visibleTrades[index].id)
                    }
                }
                if filteredTrades.count > pageLimit {
                    Button {
                        pageLimit += TradingView.pageSize
                    } label: {
                        Text("加载更多（还有 \(filteredTrades.count - pageLimit) 条）")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
        }
    }
}

/// 交易列表里的一行。全部记录都可以点「修改」进入详情（时间、数量、金额、类别可改）。
private struct TradeRow: View {
    let trade: TradeRecord
    let onEdit: () -> Void

    private var sideColor: Color {
        switch trade.side {
        case .buy: return .red
        case .sell: return .green
        case .dividend: return .orange
        }
    }

    /// 成交行：买卖是「数量 份 @ 价格」，分红是金额。
    private var dealLine: String {
        if trade.side == .dividend {
            return "分红金额 \(trade.currency.symbol)\(AmountFormat.number(trade.price))"
        }
        return "\(AmountFormat.number(trade.quantity)) 份 @ \(trade.currency.symbol)\(AmountFormat.number(trade.price))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(trade.name)
                    .font(.body.bold())
                Text(trade.code)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(trade.side.displayName)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(sideColor, in: Capsule())
                Spacer()
                Text(trade.category.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            HStack(spacing: 8) {
                Text(dealLine)
                    .font(.subheadline.monospacedDigit())
                Text("手续费 \(trade.currency.symbol)\(AmountFormat.number(trade.fee))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(trade.currency.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text(tradeTime)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("修改", action: onEdit)
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }

    private var tradeTime: String {
        Date(timeIntervalSince1970: trade.tradedAt)
            .formatted(.dateTime.year().month().day().hour().minute())
    }
}

/// 时间范围选择：开始月份和结束月份（年月滚轮）。
private struct MonthRangeSheet: View {
    let initialStart: MonthYear?
    let initialEnd: MonthYear?
    let onDone: (MonthYear?, MonthYear?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var startYear: Int
    @State private var startMonth: Int
    @State private var endYear: Int
    @State private var endMonth: Int

    private static let currentYear = Calendar.current.component(.year, from: Date())
    private static let years = Array(2000...(currentYear + 1))

    init(start: MonthYear?, end: MonthYear?, onDone: @escaping (MonthYear?, MonthYear?) -> Void) {
        self.initialStart = start
        self.initialEnd = end
        self.onDone = onDone
        let now = MonthYear.of(Date())
        let s = start ?? now
        let e = end ?? now
        _startYear = State(initialValue: s.year)
        _startMonth = State(initialValue: s.month)
        _endYear = State(initialValue: e.year)
        _endMonth = State(initialValue: e.month)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                monthPicker(title: "开始月份", year: $startYear, month: $startMonth)
                monthPicker(title: "结束月份", year: $endYear, month: $endMonth)
                Button("清除时间范围") {
                    onDone(nil, nil)
                    dismiss()
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                Spacer()
            }
            .padding()
            .navigationTitle("时间范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        var start = MonthYear(year: startYear, month: startMonth)
                        var end = MonthYear(year: endYear, month: endMonth)
                        if start > end { swap(&start, &end) }  // 选反了自动纠正
                        onDone(start, end)
                        dismiss()
                    }
                }
            }
        }
    }

    private func monthPicker(title: String, year: Binding<Int>, month: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                Picker("年", selection: year) {
                    ForEach(MonthRangeSheet.years, id: \.self) { Text("\($0)年").tag($0) }
                }
                .pickerStyle(.wheel)
                Picker("月", selection: month) {
                    ForEach(1...12, id: \.self) { Text("\($0)月").tag($0) }
                }
                .pickerStyle(.wheel)
            }
            .frame(height: 120)
            .clipped()
        }
    }
}

/// 按标的筛选：输入持仓资产编号或名称，选择后只显示该标的的交易记录。
private struct AssetSearchSheet: View {
    let holdings: [Holding]
    let onSelect: (Holding) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    /// 按编号或名称模糊匹配当前持仓。
    private var matches: [Holding] {
        let keyword = query.trimmingCharacters(in: .whitespaces).uppercased()
        guard !keyword.isEmpty else { return holdings }
        return holdings.filter {
            $0.code.uppercased().contains(keyword)
                || $0.securityId.uppercased().contains(keyword)
                || $0.name.contains(keyword)
        }
    }

    var body: some View {
        NavigationStack {
            List(matches) { holding in
                Button {
                    onSelect(holding)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(holding.name).font(.body)
                            Text("\(holding.securityId) · 持仓 \(AmountFormat.number(holding.quantity)) 份")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "输入持仓资产编号或名称")
            .navigationTitle("选择标的")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    TradingView()
        .environmentObject(AuthViewModel())
}
