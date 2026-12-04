import Foundation

/// 分析 tab 的数据装配：为盈亏分析拉取全部交易过的标的的历史价格和分红事件。
/// TradeStore 只管持仓的数据（行情、持仓分红），这里补全已卖出标的的历史数据。
/// 历史价格分日线（约 19 个月，期间收益表用）和月线（最长约 30 年，折线图用）两种粒度。
@MainActor
final class AnalysisStore: ObservableObject {
    static let shared = AnalysisStore()

    /// 日线历史价格，key 是标的 id。
    @Published private(set) var dayHistories: [String: [PricePoint]] = [:]
    /// 月线历史价格，key 是标的 id。
    @Published private(set) var monthHistories: [String: [PricePoint]] = [:]
    /// 全部交易过的线上标的的分红事件（含已卖出标的），key 是标的 id。
    @Published private(set) var allDividends: [String: [DividendEvent]] = [:]
    /// 正在拉取历史价格。
    @Published private(set) var loadingHistory = false

    private let historyService = HistoryService.shared
    private let dividendService = DividendService.shared
    private var historiesFetchedAt: [String: Date] = [:]  // key 是 标的id+粒度
    private var dividendsFetchedIds: Set<String> = []
    private var dividendsFetchedAt: Date?
    private var refreshTask: Task<Void, Never>?

    /// 历史价格数据客户端缓存一小时（服务端另有 6 小时缓存）。
    private static let historyRefreshInterval: TimeInterval = 3600
    /// 分红数据客户端缓存六小时。
    private static let dividendsRefreshInterval: TimeInterval = 6 * 3600

    /// 进入分析 tab 时刷新：拉取交易过的全部线上标的的历史价格和分红（带节流，标的集合变化立即重拉）。
    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { await fetchAll() }
    }

    private func fetchAll() async {
        let ids = Set(TradeStore.shared.trades.filter { !$0.manual }.map(\.securityId))
        guard !ids.isEmpty else {
            dayHistories = [:]
            monthHistories = [:]
            allDividends = [:]
            return
        }
        // 分红：标的集合变化或超过 6 小时才重新拉
        let staleDividends = dividendsFetchedAt.map {
            Date().timeIntervalSince($0) > Self.dividendsRefreshInterval } ?? true
        if ids != dividendsFetchedIds || staleDividends {
            dividendsFetchedIds = ids
            dividendsFetchedAt = Date()
            do {
                let fetched = try await dividendService.fetchDividends(ids: Array(ids))
                guard !Task.isCancelled else { return }
                allDividends = fetched
            } catch {
                dividendsFetchedAt = nil  // 下次进入重试
            }
        }
        // 历史价格：每个标的+粒度一小时内的重复拉取直接跳过
        let now = Date()
        let staleIds = ids.filter { id in
            ["day", "month"].contains { granularity in
                historiesFetchedAt[id + granularity].map {
                    now.timeIntervalSince($0) > Self.historyRefreshInterval } ?? true
            }
        }
        guard !staleIds.isEmpty, !Task.isCancelled else { return }
        loadingHistory = true
        defer { loadingHistory = false }
        await withTaskGroup(of: (String, String, [PricePoint]?).self) { group in
            for id in staleIds {
                for granularity in ["day", "month"] where
                        historiesFetchedAt[id + granularity].map({
                            now.timeIntervalSince($0) > Self.historyRefreshInterval }) ?? true {
                    historiesFetchedAt[id + granularity] = now
                    group.addTask { [historyService] in
                        let points = try? await historyService.fetchHistory(id: id, granularity: granularity)
                        return (id, granularity, points)
                    }
                }
            }
            for await (id, granularity, points) in group {
                guard !Task.isCancelled else { return }
                guard let points else {
                    historiesFetchedAt[id + granularity] = nil  // 失败下次重试
                    continue
                }
                if granularity == "day" {
                    dayHistories[id] = points
                } else {
                    monthHistories[id] = points
                }
            }
        }
    }

    /// 给盈亏分析构造输入：交易过的所有标的（含已卖出），按币种筛选地区。
    /// 手动标的用用户维护的价格记录序列；没有价格记录的标的（手动标的、货币基金）
    /// 用现价（或最后成交价）合成常数序列。
    func inputs(currency: CurrencyCode?, granularity: String) -> [SecurityAnalysisInput] {
        let store = TradeStore.shared
        let histories = granularity == "month" ? monthHistories : dayHistories
        return Dictionary(grouping: store.trades, by: \.securityId).compactMap { securityId, trades in
            guard let latest = trades.max(by: { $0.tradedAt < $1.tradedAt }) else { return nil }
            guard currency == nil || latest.currency == currency else { return nil }
            let market = market(of: securityId, manual: latest.manual)
            let currentPrice = latest.manual
                ? store.manualPrices[securityId]
                : store.quotes[securityId]?.price
            var prices = latest.manual
                // 手动标的：用户维护的价格记录（升序），每条价格生效至下一条更近的记录
                ? (store.manualPriceHistory[securityId] ?? []).map {
                    PricePoint(date: $0.date, close: $0.price) }
                : (histories[securityId] ?? [])
            if prices.isEmpty, let fallback = fallbackPrice(currentPrice: currentPrice, trades: trades) {
                // 常数序列从首次交易日期开始，保证持有期间任何日期都有价格
                let firstDay = trades.min(by: { $0.tradedAt < $1.tradedAt })
                    .map { WealthAnalysis.dayString(of: $0.tradedAt, market: market) }
                    ?? WealthAnalysis.todayString()
                prices = [PricePoint(date: firstDay, close: fallback)]
            }
            return SecurityAnalysisInput(securityId: securityId, currency: latest.currency,
                                         market: market, trades: trades, prices: prices,
                                         dividends: latest.manual ? [] : effectiveDividendEvents(
                                            autoEvents: allDividends[securityId] ?? [], trades: trades),
                                         currentPrice: currentPrice)
        }
    }

    /// 市场前缀（SH/SZ/BJ/HK/US/OF）；手动标的没有市场前缀，返回 nil。
    private func market(of securityId: String, manual: Bool) -> String? {
        manual ? nil : securityId.split(separator: ".").first.map(String.init)
    }

    /// 合成常数序列用的价格：现价优先，其次最后一笔成交价。
    private func fallbackPrice(currentPrice: Double?, trades: [TradeRecord]) -> Double? {
        currentPrice ?? trades.max(by: { $0.tradedAt < $1.tradedAt })?.price
    }
}
