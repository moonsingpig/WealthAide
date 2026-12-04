import Foundation

/// 投资组合的状态与同步（机制与 TradeStore 一致）：
/// - 组合云端存储在登录账号下，多终端同步，登录后自动拉取；
/// - 本地缓存一份（有效期一年），云端拉不到时用本地缓存；
/// - 所有改动先落本地再推云端，推送失败标记待同步，下次启动或改动时重试。
@MainActor
final class PortfolioStore: ObservableObject {
    static let shared = PortfolioStore()

    /// 全部投资组合，按手动调整过的顺序。
    @Published private(set) var portfolios: [Portfolio] = []
    /// 云端同步失败时展示一句提示（本地数据仍在）。
    @Published private(set) var syncError: String?

    private let service = PortfolioService.shared
    private static let maxItems = 50
    /// 本地缓存有效期一年。
    private static let cacheValidity: TimeInterval = 365 * 24 * 3600

    private var accountId: String?
    /// 本地有改动还没推上云端时置 true，下次启动会先推送再拉取。
    private var pendingSync = false
    private var pushTask: Task<Void, Never>?

    // ------------------------------------------------------------ 账号生命周期

    /// 登录成功后调用：先展示本地缓存（有的话），然后推送本地待同步改动、拉取云端最新组合。
    func load(for account: Account) {
        guard accountId != account.id else { return }
        clearInMemory()
        accountId = account.id
        if let cached = readCache(account.id) {
            portfolios = cached.portfolios
            pendingSync = cached.pendingSync
        }
        syncError = nil
        Task { await syncFromCloud() }
    }

    /// 退出登录或切换账号前调用：清空内存中的数据（本地缓存文件保留）。
    func clear() {
        clearInMemory()
        accountId = nil
    }

    private func clearInMemory() {
        pushTask?.cancel()
        portfolios = []
        pendingSync = false
        syncError = nil
    }

    // ------------------------------------------------------------ 增删改

    /// 新建一个投资组合。返回 false 表示超过上限。
    @discardableResult
    func add(name: String, securityIds: [String]) -> Portfolio? {
        guard portfolios.count < Self.maxItems else { return nil }
        let portfolio = Portfolio(id: UUID().uuidString, name: name,
                                  securityIds: securityIds, thresholds: [:])
        portfolios.append(portfolio)
        mutate()
        return portfolio
    }

    /// 修改一个投资组合（名称、成员、阈值）。
    func update(_ portfolio: Portfolio) {
        guard let index = portfolios.firstIndex(where: { $0.id == portfolio.id }) else { return }
        portfolios[index] = portfolio
        mutate()
    }

    /// 删除一个投资组合。
    func delete(id: String) {
        guard portfolios.contains(where: { $0.id == id }) else { return }
        portfolios.removeAll { $0.id == id }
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
                _ = try await service.savePortfolios(self.portfolios)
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
                _ = try await service.savePortfolios(portfolios)
                pendingSync = false
                persistCache()
            } catch {
                self.syncError = "云端同步失败，使用本机缓存的投资组合"
                return
            }
        }
        do {
            let remote = try await service.fetchPortfolios()
            portfolios = remote
            pendingSync = false
            persistCache()
        } catch {
            // 云端拉取失败：保留本地缓存展示
            syncError = "云端暂时不可用，使用本机缓存的投资组合"
        }
    }

    /// 进入组合分析时刷新一次云端数据（本地有待同步改动时先推送）。
    func refreshFromCloud() {
        Task { await syncFromCloud() }
    }

    // ------------------------------------------------------------ 本地缓存

    private struct CachedPortfolios: Codable {
        let savedAt: TimeInterval
        let pendingSync: Bool
        let portfolios: [Portfolio]
    }

    private func cacheURL(for accountId: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let directory = base.appendingPathComponent("WealthAide", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeId = accountId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent("portfolios-\(safeId).json")
    }

    /// 读本地缓存。超过一年有效期视为没有缓存。
    private func readCache(_ accountId: String) -> CachedPortfolios? {
        guard let url = cacheURL(for: accountId),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedPortfolios.self, from: data) else { return nil }
        guard Date().timeIntervalSince1970 - cached.savedAt < Self.cacheValidity else { return nil }
        return cached
    }

    private func persistCache() {
        guard let accountId, let url = cacheURL(for: accountId) else { return }
        let cached = CachedPortfolios(savedAt: Date().timeIntervalSince1970,
                                      pendingSync: pendingSync,
                                      portfolios: portfolios)
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
