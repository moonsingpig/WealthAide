import Foundation

/// 关注列表的状态与同步：
/// - 云端存储在登录账号下，多终端同步，启动时自动拉取；
/// - 本地缓存一份（有效期一年），云端拉不到时用本地缓存；
/// - 所有改动（新增、取消关注、排序）先落本地再推云端，推送失败标记待同步，
///   下次启动或下次改动时重试。
@MainActor
final class WatchlistStore: ObservableObject {
    static let shared = WatchlistStore()

    /// 关注列表，顺序即用户手动调整过的顺序。
    @Published private(set) var items: [WatchlistItem] = []
    /// 列表里各标的的最新报价，key 是标的 id。进入关注列表时刷新一次，之后每 10 分钟刷新一次。
    @Published private(set) var quotes: [String: Quote] = [:]
    @Published private(set) var isRefreshingQuotes = false
    /// 云端同步失败时展示一句提示（本地数据仍在）。
    @Published private(set) var syncError: String?

    private let service = WatchlistService.shared
    private let quoteService = QuoteService.shared
    private static let maxItems = 200
    /// 本地缓存有效期一年。
    private static let cacheValidity: TimeInterval = 365 * 24 * 3600

    private var accountId: String?
    /// 本地有改动还没推上云端时置 true，下次启动会先推送再拉取。
    private var pendingSync = false
    private var pushTask: Task<Void, Never>?
    private var refreshQuotesTask: Task<Void, Never>?

    // ------------------------------------------------------------ 账号生命周期

    /// 登录成功后调用：先展示本地缓存（有的话），然后推送本地待同步改动、拉取云端最新列表。
    func load(for account: Account) {
        guard accountId != account.id else { return }
        clearInMemory()
        accountId = account.id
        if let cached = readCache(account.id) {
            items = cached.items
            pendingSync = cached.pendingSync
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
        refreshQuotesTask?.cancel()
        items = []
        quotes = [:]
        pendingSync = false
        syncError = nil
    }

    // ------------------------------------------------------------ 增删排序

    func contains(_ id: String) -> Bool {
        items.contains { $0.id == id }
    }

    /// 添加关注。返回 false 表示已在列表或超过上限。
    @discardableResult
    func add(_ item: WatchlistItem) -> Bool {
        guard !contains(item.id), items.count < Self.maxItems else { return false }
        items.append(item)
        mutate()
        refreshQuotes()
        return true
    }

    /// 取消关注。
    func remove(_ id: String) {
        guard contains(id) else { return }
        items.removeAll { $0.id == id }
        quotes[id] = nil
        mutate()
    }

    /// 手动拖动调整次序。
    func move(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        mutate()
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
                _ = try await service.saveWatchlist(self.items)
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
                _ = try await service.saveWatchlist(items)
                pendingSync = false
                persistCache()
            } catch {
                self.syncError = "云端同步失败，使用本机缓存的关注列表"
                return
            }
        }
        do {
            let remote = try await service.fetchWatchlist()
            items = remote
            pendingSync = false
            persistCache()
            refreshQuotes()
        } catch {
            // 云端拉取失败：保留本地缓存展示
            syncError = "云端暂时不可用，使用本机缓存的关注列表"
        }
    }

    // ------------------------------------------------------------ 行情刷新

    /// 刷新关注列表里所有标的的最新报价（批量接口一次取回）。
    func refreshQuotes() {
        guard !items.isEmpty else {
            quotes = [:]
            return
        }
        guard !isRefreshingQuotes else { return }
        isRefreshingQuotes = true
        refreshQuotesTask?.cancel()
        refreshQuotesTask = Task { [quoteService] in
            defer { self.isRefreshingQuotes = false }
            do {
                let fetched = try await quoteService.quotes(ids: self.items.map(\.id))
                guard !Task.isCancelled else { return }
                self.quotes.merge(fetched) { _, new in new }
            } catch {
                // 行情刷新失败静默：列表继续显示旧报价
            }
        }
    }

    // ------------------------------------------------------------ 本地缓存

    private struct CachedWatchlist: Codable {
        let savedAt: TimeInterval
        let pendingSync: Bool
        let items: [WatchlistItem]
    }

    private func cacheURL(for accountId: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("WealthAide", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeId = accountId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent("watchlist-\(safeId).json")
    }

    /// 读本地缓存。超过一年有效期视为没有缓存。
    private func readCache(_ accountId: String) -> CachedWatchlist? {
        guard let url = cacheURL(for: accountId),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedWatchlist.self, from: data) else { return nil }
        guard Date().timeIntervalSince1970 - cached.savedAt < Self.cacheValidity else { return nil }
        return cached
    }

    private func persistCache() {
        guard let accountId, let url = cacheURL(for: accountId) else { return }
        let cached = CachedWatchlist(savedAt: Date().timeIntervalSince1970,
                                     pendingSync: pendingSync,
                                     items: items)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
