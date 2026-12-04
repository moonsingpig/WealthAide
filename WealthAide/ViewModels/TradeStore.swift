import Foundation

/// 交易记录与持仓的状态与同步（机制与 WatchlistStore 一致）：
/// - 交易记录云端存储在登录账号下，多终端同步，登录后自动拉取；
/// - 本地缓存一份（有效期一年），云端拉不到时用本地缓存；
/// - 所有改动（新增、删除、修改）先落本地再推云端，推送失败标记待同步，下次启动或改动时重试；
/// - 持仓由交易记录实时聚合得出，不单独存储；
/// - 持仓的手动排序（holdingOrder）云端同步，同步机制与交易记录一致；
/// - 手动标的（私募等查不到行情的）价格由用户手动维护为价格记录（日期+价格序列），
///   云端同步，机制与交易记录一致；每条价格自其日期起生效直到下一条更近的记录，最新记录即当前价。
@MainActor
final class TradeStore: ObservableObject {
    static let shared = TradeStore()

    /// 全部交易记录，按交易时间从近到远排序。
    @Published private(set) var trades: [TradeRecord] = []
    /// 线上持仓标的的最新报价，key 是标的 id。进入行情 tab 刷新一次，之后每 10 分钟刷新一次。
    @Published private(set) var quotes: [String: Quote] = [:]
    /// 最新汇率，持仓总价值折算用。进入持仓页时取一次，10 分钟内的重复请求直接跳过。
    @Published private(set) var fxRates: FxRates?
    /// 手动标的价格记录（securityId -> 按日期升序的记录序列），云端同步。
    /// 每条价格自其日期起生效，直到下一条更近的记录；时间段收益统计按此序列取值。
    @Published private(set) var manualPriceHistory: [String: [ManualPricePoint]] = [:]
    /// 手动标的的当前价格（securityId -> 价格）：取每个标的最新一条记录的价格。
    var manualPrices: [String: Double] {
        manualPriceHistory.compactMapValues { $0.last?.price }
    }
    /// 线上持仓标的的现金分红事件，key 是标的 id。分红数据很少变化，每 6 小时或标的集合变化时才重新拉取。
    @Published private(set) var dividends: [String: [DividendEvent]] = [:]
    /// 云端同步失败时展示一句提示（本地数据仍在）。
    @Published private(set) var syncError: String?
    /// 持仓的手动排序（有序的标的 id），云端同步，机制与交易记录一致。
    /// 可能含有已清仓的标的（展示时跳过），新出现的标的排在最后。
    @Published private(set) var holdingOrder: [String] = []

    private let service = TradeService.shared
    private let quoteService = QuoteService.shared
    private let fxService = FxService.shared
    private let dividendService = DividendService.shared
    private static let maxItems = 5000
    /// 本地缓存有效期一年。
    private static let cacheValidity: TimeInterval = 365 * 24 * 3600
    /// 汇率请求的最小间隔。
    private static let fxRefreshInterval: TimeInterval = 600

    private var accountId: String?
    /// 本地有改动还没推上云端时置 true，下次启动会先推送再拉取。
    private var pendingSync = false
    /// 持仓排序有改动还没推上云端时置 true。
    private var orderPendingSync = false
    /// 手动标的价格记录有改动还没推上云端时置 true。
    private var manualPricesPendingSync = false
    private var pushTask: Task<Void, Never>?
    private var pushOrderTask: Task<Void, Never>?
    private var pushManualPricesTask: Task<Void, Never>?
    private var refreshQuotesTask: Task<Void, Never>?
    private var fxFetchedAt: Date?
    private var dividendsFetchedIds: Set<String> = []
    private var dividendsFetchedAt: Date?

    // ------------------------------------------------------------ 账号生命周期

    /// 登录成功后调用：先展示本地缓存（有的话），然后推送本地待同步改动、拉取云端最新记录。
    func load(for account: Account) {
        guard accountId != account.id else { return }
        clearInMemory()
        accountId = account.id
        if let cached = readCache(account.id) {
            trades = cached.trades
            pendingSync = cached.pendingSync
        }
        if let cachedOrder = readHoldingOrderCache(account.id) {
            holdingOrder = cachedOrder.items
            orderPendingSync = cachedOrder.pendingSync
        }
        if let cached = readManualPrices(account.id) {
            manualPriceHistory = cached.history
            manualPricesPendingSync = cached.pendingSync
        }
        syncError = nil
        Task { await syncFromCloud() }
    }

    /// 退出登录或切换账号前调用：清空内存中的数据（本地缓存文件保留，下次登录还能用）。
    func clear() {
        clearInMemory()
        accountId = nil
    }

    private func clearInMemory() {
        pushTask?.cancel()
        pushOrderTask?.cancel()
        pushManualPricesTask?.cancel()
        refreshQuotesTask?.cancel()
        trades = []
        quotes = [:]
        fxRates = nil
        fxFetchedAt = nil
        manualPriceHistory = [:]
        manualPricesPendingSync = false
        dividends = [:]
        dividendsFetchedIds = []
        dividendsFetchedAt = nil
        pendingSync = false
        orderPendingSync = false
        holdingOrder = []
        syncError = nil
    }

    // ------------------------------------------------------------ 增删改

    /// 新增一条交易记录。返回 false 表示超过上限。
    @discardableResult
    func add(_ record: TradeRecord) -> Bool {
        guard trades.count < Self.maxItems else { return false }
        trades.append(record)
        sortTrades()
        mutate()
        refreshQuotes()
        refreshDividends()
        return true
    }

    /// 删除一条交易记录，持仓随聚合结果自动更新。
    func delete(id: String) {
        guard trades.contains(where: { $0.id == id }) else { return }
        trades.removeAll { $0.id == id }
        mutate()
        refreshQuotes()
        refreshDividends()
    }

    /// 修改一条交易记录（时间、数量、价格、类别）。
    /// 类别有改动时同步到该标的的全部记录：同一标的类别以最后一次修改为准。
    func update(_ record: TradeRecord) {
        guard let index = trades.firstIndex(where: { $0.id == record.id }) else { return }
        let categoryChanged = trades[index].category != record.category
        trades[index] = record
        if categoryChanged {
            for i in trades.indices where trades[i].securityId == record.securityId {
                trades[i].category = record.category
            }
        }
        sortTrades()
        mutate()
    }

    /// 在持仓页修改标的类别：该标的的全部交易记录同步改类别。
    func updateCategory(for securityId: String, to category: AssetCategory) {
        var changed = false
        for index in trades.indices where trades[index].securityId == securityId {
            trades[index].category = category
            changed = true
        }
        if changed { mutate() }
    }

    /// 在持仓页修改资产名称：该标的的全部交易记录同步改名称。
    func rename(securityId: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var changed = false
        for index in trades.indices where trades[index].securityId == securityId {
            trades[index].name = trimmed
            changed = true
        }
        if changed { mutate() }
    }

    private func sortTrades() {
        trades.sort { $0.tradedAt > $1.tradedAt }
    }

    /// 改动列表：立即落本地缓存，稍等一下再把最新快照推上云端（合并快速连续改动）。
    private func mutate() {
        pendingSync = true
        persistCache()
        syncError = nil
        pushTask?.cancel()
        pushTask = Task { [service] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                _ = try await service.saveTrades(self.trades)
                self.pendingSync = false
                self.persistCache()
            } catch {
                guard !Task.isCancelled else { return }
                self.syncError = "云端同步失败，改动已保存在本机，联网后会自动同步"
            }
        }
    }

    /// 启动时：先推送本地待同步改动，再拉云端。云端失败则保留本地缓存。
    private func syncFromCloud() async {
        if pendingSync {
            do {
                _ = try await service.saveTrades(trades)
                pendingSync = false
                persistCache()
            } catch {
                self.syncError = "云端同步失败，使用本机缓存的交易记录"
                return
            }
        }
        do {
            let remote = try await service.fetchTrades()
            trades = remote
            pendingSync = false
            persistCache()
            refreshQuotes()
            refreshDividends()
        } catch {
            // 云端拉取失败：保留本地缓存展示
            syncError = "云端暂时不可用，使用本机缓存的交易记录"
        }
        await syncOrderFromCloud()
        await syncManualPricesFromCloud()
    }

    /// 手动标的价格记录的云端同步：先推送本地待同步改动，再拉云端。失败保留本地，不影响交易记录。
    private func syncManualPricesFromCloud() async {
        if manualPricesPendingSync {
            do {
                manualPriceHistory = try await service.saveManualPrices(manualPriceHistory)
                manualPricesPendingSync = false
                persistManualPrices()
            } catch {
                return  // 本地改动还在，下次启动重试
            }
        }
        do {
            manualPriceHistory = try await service.fetchManualPrices()
            manualPricesPendingSync = false
            persistManualPrices()
        } catch {
            // 拉取失败：保留本地缓存的价格记录
        }
    }

    /// 持仓排序的云端同步：先推送本地待同步改动，再拉云端。失败保留本地，不影响交易记录。
    private func syncOrderFromCloud() async {
        if orderPendingSync {
            do {
                _ = try await service.saveHoldingOrder(holdingOrder)
                orderPendingSync = false
                persistHoldingOrder()
            } catch {
                return  // 本地改动还在，下次启动重试
            }
        }
        do {
            holdingOrder = try await service.fetchHoldingOrder()
            orderPendingSync = false
            persistHoldingOrder()
        } catch {
            // 拉取失败：保留本地缓存的排序
        }
    }

    /// 进入交易 tab 时刷新一次云端数据（本地有待同步改动时先推送）。
    func refreshFromCloud() {
        Task { await syncFromCloud() }
    }

    // ------------------------------------------------------------ 持仓聚合

    /// 当前持仓：由交易记录聚合得出，数量为 0 的标的不算持仓。
    var holdings: [Holding] {
        Dictionary(grouping: trades, by: \.securityId)
            .compactMap { Holding.from(trades: $0.value) }
            .sorted { $0.name < $1.name }
    }

    /// 展示用的持仓顺序：用户手动调整过的排前面（按 holdingOrder），
    /// 还没有排序记录的持仓（新买入的）按名称排在最后。
    var orderedHoldings: [Holding] {
        let all = holdings
        guard !holdingOrder.isEmpty else { return all }
        let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.securityId, $0) })
        var ordered: [Holding] = []
        var placed = Set<String>()
        for securityId in holdingOrder {
            guard let holding = byId[securityId], placed.insert(securityId).inserted else { continue }
            ordered.append(holding)
        }
        ordered += all.filter { !placed.contains($0.securityId) }
        return ordered
    }

    /// 持仓列表拖动排序（只在「全部」地区下可用，传入的顺序对应 orderedHoldings 全量列表）。
    func moveHoldings(from source: IndexSet, to destination: Int) {
        var order = orderedHoldings.map(\.securityId)
        order.move(fromOffsets: source, toOffset: destination)
        holdingOrder = order
        mutateOrder()
    }

    /// 排序改动：立即落本地缓存，稍等一下再推上云端（机制与交易记录一致）。
    private func mutateOrder() {
        orderPendingSync = true
        persistHoldingOrder()
        pushOrderTask?.cancel()
        pushOrderTask = Task { [service] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                _ = try await service.saveHoldingOrder(self.holdingOrder)
                self.orderPendingSync = false
                self.persistHoldingOrder()
            } catch {
                guard !Task.isCancelled else { return }
                self.syncError = "云端同步失败，持仓排序已保存在本机，联网后会自动同步"
            }
        }
    }

    // ------------------------------------------------------------ 行情与汇率

    /// 刷新线上持仓标的的最新报价（批量接口一次取回）。
    func refreshQuotes() {
        let ids = holdings.filter { !$0.manual }.map(\.securityId)
        guard !ids.isEmpty else {
            quotes = [:]
            return
        }
        refreshQuotesTask?.cancel()
        refreshQuotesTask = Task { [quoteService] in
            do {
                let fetched = try await quoteService.quotes(ids: ids)
                guard !Task.isCancelled else { return }
                // 持仓变化后已不在列表里的报价要清掉
                self.quotes = fetched
            } catch {
                // 行情刷新失败静默：列表继续显示旧报价
            }
        }
    }

    /// 取最新汇率。10 分钟内重复调用直接跳过。
    func refreshFx() {
        if let fetchedAt = fxFetchedAt, Date().timeIntervalSince(fetchedAt) < Self.fxRefreshInterval {
            return
        }
        fxFetchedAt = Date()
        Task { [fxService] in
            do {
                self.fxRates = try await fxService.fetchRates()
            } catch {
                self.fxFetchedAt = nil  // 下次进入重试
            }
        }
    }

    /// 记录手动标的的当前价格（等同新增一条今天日期的价格记录）。
    func setManualPrice(_ price: Double, for securityId: String) {
        addManualPrice(price, on: WealthAnalysis.todayString(), for: securityId)
    }

    /// 新增（或同日覆盖）一条手动标的价格记录。
    func addManualPrice(_ price: Double, on date: String, for securityId: String) {
        guard price >= 0 else { return }
        var records = manualPriceHistory[securityId] ?? []
        let point = ManualPricePoint(date: date, price: price)
        if let index = records.firstIndex(where: { $0.date == date }) {
            records[index] = point
        } else {
            records.append(point)
            records.sort { $0.date < $1.date }
        }
        manualPriceHistory[securityId] = records
        mutateManualPrices()
    }

    /// 删除一条手动标的价格记录。
    func removeManualPrice(on date: String, for securityId: String) {
        guard var records = manualPriceHistory[securityId],
              records.contains(where: { $0.date == date }) else { return }
        records.removeAll { $0.date == date }
        manualPriceHistory[securityId] = records
        mutateManualPrices()
    }

    /// 价格记录改动：立即落本地缓存，稍等一下再把最新快照推上云端（机制与交易记录一致）。
    private func mutateManualPrices() {
        manualPricesPendingSync = true
        persistManualPrices()
        syncError = nil
        pushManualPricesTask?.cancel()
        pushManualPricesTask = Task { [service] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                _ = try await service.saveManualPrices(self.manualPriceHistory)
                self.manualPricesPendingSync = false
                self.persistManualPrices()
            } catch {
                guard !Task.isCancelled else { return }
                self.syncError = "云端同步失败，价格记录已保存在本机，联网后会自动同步"
            }
        }
    }

    /// 持仓标的的展示价格：线上标的用行情报价，手动标的用最新一条价格记录。
    func price(for holding: Holding) -> Double? {
        if holding.manual {
            return manualPrices[holding.securityId]
        }
        return quotes[holding.securityId]?.price
    }

    // ------------------------------------------------------------ 分红与收益

    /// 分红数据的最小刷新间隔（分红事件很少变化）。
    private static let dividendsRefreshInterval: TimeInterval = 6 * 3600

    /// 拉取线上持仓标的的分红事件。标的集合变化或超过 6 小时才重新拉。
    func refreshDividends() {
        let ids = Set(holdings.filter { !$0.manual }.map(\.securityId))
        guard !ids.isEmpty else {
            dividends = [:]
            dividendsFetchedIds = []
            dividendsFetchedAt = nil
            return
        }
        let stale = dividendsFetchedAt.map { Date().timeIntervalSince($0) > Self.dividendsRefreshInterval } ?? true
        guard ids != dividendsFetchedIds || stale else { return }
        dividendsFetchedIds = ids
        dividendsFetchedAt = Date()
        Task { [dividendService] in
            do {
                let fetched = try await dividendService.fetchDividends(ids: Array(ids))
                guard !Task.isCancelled else { return }
                self.dividends = fetched
            } catch {
                // 分红拉取失败静默：收益先按没有分红显示，下次进入重试
                self.dividendsFetchedAt = nil
            }
        }
    }

    /// 计算一笔持仓的盈亏（摊薄成本法，纯计算逻辑见 HoldingProfit.compute）。查不到现价时返回 nil。
    func profit(for holding: Holding) -> HoldingProfit? {
        guard let price = price(for: holding) else { return nil }
        let trades = trades.filter { $0.securityId == holding.securityId }
        // 有手动分红记录时忽略接口分红数据，避免同一笔分红重复摊薄
        return HoldingProfit.compute(holding: holding,
                                     trades: trades,
                                     dividendEvents: effectiveDividendEvents(
                                        autoEvents: dividends[holding.securityId] ?? [], trades: trades),
                                     price: price,
                                     quote: quotes[holding.securityId],
                                     fxRates: fxRates)
    }

    // ------------------------------------------------------------ 本地缓存

    private struct CachedTrades: Codable {
        let savedAt: TimeInterval
        let pendingSync: Bool
        let trades: [TradeRecord]
    }

    private struct CachedManualPrices: Codable {
        let savedAt: TimeInterval
        let pendingSync: Bool
        let history: [String: [ManualPricePoint]]
    }

    /// 旧版本地手动价（只有当前价，无历史序列）的缓存格式，迁移用。
    private struct LegacyCachedManualPrices: Codable {
        let savedAt: TimeInterval
        let prices: [String: Double]
    }

    private struct CachedHoldingOrder: Codable {
        let savedAt: TimeInterval
        let pendingSync: Bool
        let items: [String]
    }

    private func cacheURL(for accountId: String, name: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("WealthAide", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeId = accountId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent("\(name)-\(safeId).json")
    }

    /// 读本地缓存。超过一年有效期视为没有缓存。
    private func readCache(_ accountId: String) -> CachedTrades? {
        guard let url = cacheURL(for: accountId, name: "trades"),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedTrades.self, from: data) else { return nil }
        guard Date().timeIntervalSince1970 - cached.savedAt < Self.cacheValidity else { return nil }
        return cached
    }

    private func persistCache() {
        guard let accountId, let url = cacheURL(for: accountId, name: "trades") else { return }
        let cached = CachedTrades(savedAt: Date().timeIntervalSince1970,
                                  pendingSync: pendingSync,
                                  trades: trades)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 读本地缓存的手动标的价格记录。超过一年有效期视为没有缓存。
    /// 旧版缓存（只有当前价）迁移为「今天日期」的记录并标记待同步，首次同步推上云端。
    private func readManualPrices(_ accountId: String)
        -> (history: [String: [ManualPricePoint]], pendingSync: Bool)? {
        guard let url = cacheURL(for: accountId, name: "manual-prices"),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        if let cached = try? decoder.decode(CachedManualPrices.self, from: data) {
            guard Date().timeIntervalSince1970 - cached.savedAt < Self.cacheValidity else { return nil }
            return (cached.history, cached.pendingSync)
        }
        if let legacy = try? decoder.decode(LegacyCachedManualPrices.self, from: data) {
            guard Date().timeIntervalSince1970 - legacy.savedAt < Self.cacheValidity else { return nil }
            let today = WealthAnalysis.todayString()
            let history = legacy.prices.mapValues { [ManualPricePoint(date: today, price: $0)] }
            return (history, true)
        }
        return nil
    }

    private func persistManualPrices() {
        guard let accountId, let url = cacheURL(for: accountId, name: "manual-prices") else { return }
        let cached = CachedManualPrices(savedAt: Date().timeIntervalSince1970,
                                        pendingSync: manualPricesPendingSync,
                                        history: manualPriceHistory)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 读本地缓存的持仓排序。超过一年有效期视为没有缓存。
    private func readHoldingOrderCache(_ accountId: String) -> CachedHoldingOrder? {
        guard let url = cacheURL(for: accountId, name: "holding-order"),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedHoldingOrder.self, from: data) else { return nil }
        guard Date().timeIntervalSince1970 - cached.savedAt < Self.cacheValidity else { return nil }
        return cached
    }

    private func persistHoldingOrder() {
        guard let accountId, let url = cacheURL(for: accountId, name: "holding-order") else { return }
        let cached = CachedHoldingOrder(savedAt: Date().timeIntervalSince1970,
                                        pendingSync: orderPendingSync,
                                        items: holdingOrder)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
