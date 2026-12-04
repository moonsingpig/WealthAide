import Foundation

/// 组合分析：每类资产的占比阈值（百分比）。某一项为 nil 表示不限制。
struct PortfolioThreshold: Codable, Hashable {
    let min: Double?
    let max: Double?

    /// 占比（0-1）是否越过设置的上下限。
    func breaches(_ share: Double) -> Bool {
        let percent = share * 100
        if let min, percent < min { return true }
        if let max, percent > max { return true }
        return false
    }
}

/// 投资组合：一组持仓资产 + 每类资产的占比阈值。与服务端 /api/v1/portfolios 对应。
struct Portfolio: Codable, Identifiable, Hashable {
    let id: String              // 客户端生成的 UUID
    var name: String
    var securityIds: [String]
    /// 各类别的占比阈值，key 是 AssetCategory 的 rawValue（债券基金/稳健股票/…）。
    var thresholds: [String: PortfolioThreshold]

    func threshold(for category: AssetCategory) -> PortfolioThreshold? {
        thresholds[category.rawValue]
    }
}

/// 组合里某一类资产的占比统计。
struct CategoryShare: Identifiable, Hashable {
    let category: AssetCategory
    let value: Double   // 折算成展示货币的市值
    let share: Double   // 占组合总市值的比例 0-1
    let breach: Bool    // 是否越过设置的阈值

    var id: String { category.rawValue }
}

enum PortfolioAnalysis {
    /// 计算一个组合内各类资产的占比（按组合成员在 holdings 里的最新类别归组）。
    /// 价格或汇率缺失的资产不计入；已卖出（不在持仓里）的成员自动忽略。
    /// 返回全部类别，按固定顺序（债券基金/稳健股票/高成长股票/黄金/私募/现金），
    /// 组合里没有的类别价值为 0 也返回，方便在详情页设置阈值。
    /// - prices: securityId -> 现价（线上=行情价，手动=手动价）。
    static func categoryShares(portfolio: Portfolio, holdings: [String: Holding],
                               prices: [String: Double], target: CurrencyCode, fx: FxRates?)
        -> (shares: [CategoryShare], totalValue: Double, missingCount: Int) {
        var values: [AssetCategory: Double] = [:]
        var missing = 0
        for securityId in portfolio.securityIds {
            guard let holding = holdings[securityId] else { continue }
            guard let price = prices[securityId],
                  let converted = convert(holding.quantity * price,
                                          from: holding.currency, to: target, fx: fx) else {
                missing += 1
                continue
            }
            values[holding.category, default: 0] += converted
        }
        let total = values.values.reduce(0, +)
        let shares = AssetCategory.allCases.map { category in
            let value = values[category] ?? 0
            let share = total > 0 ? value / total : 0
            return CategoryShare(category: category, value: value, share: share,
                                 breach: portfolio.threshold(for: category)?.breaches(share) ?? false)
        }
        return (shares, total, missing)
    }

    private static func convert(_ value: Double, from currency: CurrencyCode,
                                to target: CurrencyCode, fx: FxRates?) -> Double? {
        guard let fx else { return currency == target ? value : nil }
        return fx.convert(value, from: currency, to: target)
    }
}
