import SwiftUI

/// 行情 tab 搜索框下的两个顶 tab：关注列表（默认）和持仓。
private enum QuotesTopTab: String, CaseIterable, Identifiable {
    case watchlist = "关注列表"
    case holdings = "持仓"

    var id: String { rawValue }
}

struct QuotesView: View {
    @StateObject private var viewModel = QuotesViewModel()
    @ObservedObject private var watchlistStore = WatchlistStore.shared
    @EnvironmentObject private var authViewModel: AuthViewModel
    @State private var region: WatchlistRegion = .all
    @State private var topTab: QuotesTopTab = .watchlist
    @State private var isReordering = false
    @State private var quoteRefreshTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    private var isQueryEmpty: Bool {
        viewModel.query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var filteredItems: [WatchlistItem] {
        region == .all ? watchlistStore.items : watchlistStore.items.filter { $0.region == region }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                content
            }
            // 隐藏导航栏，让搜索框直接出现在界面顶端
            .toolbar(.hidden, for: .navigationBar)
        }
        .onAppear {
            // 进入行情 tab 刷新一次关注列表和持仓的行情；停留期间每 10 分钟自动刷新一次
            watchlistStore.refreshQuotes()
            TradeStore.shared.refreshQuotes()
            quoteRefreshTask?.cancel()
            quoteRefreshTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(600))
                    guard !Task.isCancelled else { return }
                    watchlistStore.refreshQuotes()
                    TradeStore.shared.refreshQuotes()
                }
            }
        }
        .onDisappear {
            quoteRefreshTask?.cancel()
            quoteRefreshTask = nil
            isReordering = false
        }
    }

    // ------------------------------------------------------------ 顶栏：搜索框 + 账号入口

    private var header: some View {
        HStack(spacing: 10) {
            // 搜索框
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("股票 / 基金代码或名称", text: $viewModel.query)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !isQueryEmpty {
                    Button {
                        viewModel.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .onChange(of: viewModel.query) { _, _ in
                viewModel.clearQuote()
                viewModel.queryChanged()
                isReordering = false
            }

            AccountLinkButton()
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var content: some View {
        if let quote = viewModel.quote {
            quoteDetail(quote)
        } else if viewModel.isSearching {
            ProgressView("搜索中…")
                .frame(maxHeight: .infinity)
        } else if !viewModel.results.isEmpty {
            List(viewModel.results) { item in
                Button {
                    searchFocused = false
                    viewModel.select(item)
                } label: {
                    SearchResultRow(item: item)
                }
            }
            .listStyle(.plain)
        } else if let error = viewModel.errorMessage, !isQueryEmpty {
            ContentUnavailableView {
                Label("提示", systemImage: "exclamationmark.circle")
            } description: {
                Text(error)
            }
        } else {
            browseContent
        }
    }

    // ------------------------------------------------------------ 搜索框下的顶 tab：关注列表（默认）/ 持仓

    private var browseContent: some View {
        VStack(spacing: 0) {
            Picker("", selection: $topTab) {
                ForEach(QuotesTopTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 6)
            if topTab == .watchlist {
                watchlistContent
            } else {
                HoldingsView()
            }
        }
    }

    // ------------------------------------------------------------ 选中标的详情

    @ViewBuilder
    private func quoteDetail(_ quote: Quote) -> some View {
        let isFollowed = watchlistStore.contains(quote.id)
        VStack(spacing: 0) {
            QuoteCardView(quote: quote)
                .padding()
                .overlay(alignment: .topTrailing) {
                    if viewModel.isLoadingQuote {
                        ProgressView().padding(28)
                    }
                }
            HStack(spacing: 24) {
                Button {
                    toggleFollow(quote)
                } label: {
                    Label(isFollowed ? "已关注" : "关注",
                          systemImage: isFollowed ? "star.fill" : "star")
                }
                Button {
                    viewModel.refresh()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(viewModel.isLoadingQuote)
            }
            Spacer()
        }
    }

    private func toggleFollow(_ quote: Quote) {
        if watchlistStore.contains(quote.id) {
            watchlistStore.remove(quote.id)
        } else {
            let typeName = viewModel.selectedTypeName ?? WatchlistItem.typeName(forMarket: quote.market)
            watchlistStore.add(WatchlistItem(id: quote.id, name: quote.name, typeName: typeName))
        }
    }

    // ------------------------------------------------------------ 关注列表

    @ViewBuilder
    private var watchlistContent: some View {
        if watchlistStore.items.isEmpty {
            ContentUnavailableView {
                Label("还没有关注标的", systemImage: "star")
            } description: {
                Text("搜索股票或基金，在详情里点「关注」即可加入关注列表")
            }
        } else {
            VStack(spacing: 0) {
                if let syncError = watchlistStore.syncError {
                    Text(syncError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                // 地区筛选行：左侧筛选 chips，右侧排序按钮
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(WatchlistRegion.allCases) { option in
                                FilterChip(title: option.rawValue, isSelected: region == option) {
                                    region = option
                                    // 筛选状态下不支持拖动排序
                                    if option != .all { isReordering = false }
                                }
                            }
                        }
                    }
                    // 排序按钮放在这一行最右侧，只在未筛选时出现
                    if region == .all {
                        Button(isReordering ? "完成" : "排序") {
                            isReordering.toggle()
                        }
                        .font(.subheadline)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                List {
                    ForEach(filteredItems) { item in
                        Button {
                            searchFocused = false
                            viewModel.select(watchlist: item)
                        } label: {
                            WatchlistRow(item: item, quote: watchlistStore.quotes[item.id])
                        }
                    }
                    .onDelete { indexSet in
                        for index in indexSet {
                            watchlistStore.remove(filteredItems[index].id)
                        }
                    }
                    .onMove { source, destination in
                        watchlistStore.move(from: source, to: destination)
                    }
                }
                .listStyle(.plain)
                .environment(\.editMode, .constant(isReordering ? .active : .inactive))
            }
        }
    }
}

/// 关注列表里的一行：与搜索选中后展示的简要信息一致（价格、涨跌、开高低收/净值）。
private struct WatchlistRow: View {
    let item: WatchlistItem
    let quote: Quote?

    private var isFund: Bool { item.market == "OF" }

    private var changeColor: Color {
        guard let change = quote?.change else { return .secondary }
        if change > 0 { return .red }
        if change < 0 { return .green }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.name)
                    .font(.body.bold())
                    .foregroundStyle(.primary)
                Text(item.id)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(item.typeName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(formatPrice(quote?.price))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(changeColor)
                Text(formatSigned(quote?.change))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(changeColor)
                Text(formatPercent(quote?.changePercent))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(changeColor)
                Spacer()
                Text(quote?.currency ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(timestampText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let quote {
                Text(summaryLine(quote))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    /// 与详情卡片一致的关键字段：股票是开高低收，基金是昨结净值和累计净值。
    private func summaryLine(_ quote: Quote) -> String {
        if isFund {
            return "昨结净值 \(formatPrice(quote.prevClose)) · 累计净值 \(formatPrice(quote.accNav))"
        }
        return "今开 \(formatPrice(quote.open)) · 昨收 \(formatPrice(quote.prevClose)) · 最高 \(formatPrice(quote.high)) · 最低 \(formatPrice(quote.low))"
    }

    private var timestampText: String {
        if let date = quote?.date {
            return "净值日期 \(date)"
        }
        guard let time = quote?.time else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(time))
        return "更新于 " + date.formatted(date: .omitted, time: .shortened)
    }

    private func formatPrice(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%.\(isFund ? 4 : 2)f", value)
    }

    private func formatSigned(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%+.2f", value)
    }

    private func formatPercent(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%+.2f%%", value)
    }
}

private struct SearchResultRow: View {
    let item: SearchItem

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(item.id)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(item.typeName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
        }
    }
}

#Preview {
    QuotesView()
        .environmentObject(AuthViewModel())
}
