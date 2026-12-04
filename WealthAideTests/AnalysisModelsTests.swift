import XCTest
@testable import WealthAide

/// 盈亏分析核心计算（WealthAnalysis）的单元测试：时间序列汇总、期间收益、日期工具。
final class WealthAnalysisTests: XCTestCase {

    // ------------------------------------------------------------ 构造工具

    private func trade(_ side: TradeSide, securityId: String = "SH.600519",
                       quantity: Double, price: Double, at tradedAt: TimeInterval,
                       currency: CurrencyCode = .CNY, manual: Bool = false) -> TradeRecord {
        TradeRecord(id: UUID().uuidString, side: side, securityId: securityId, manual: manual,
                    name: "测试标的", quantity: quantity, price: price, currency: currency,
                    fee: 0, category: .stableStock, tradedAt: tradedAt)
    }

    private func input(securityId: String = "SH.600519", currency: CurrencyCode = .CNY,
                       market: String? = "SH", trades: [TradeRecord], prices: [PricePoint],
                       dividends: [DividendEvent] = [], currentPrice: Double? = nil) -> SecurityAnalysisInput {
        SecurityAnalysisInput(securityId: securityId, currency: currency, market: market,
                              trades: trades, prices: prices, dividends: dividends,
                              currentPrice: currentPrice)
    }

    /// 汇率：1 USD = 7 CNY，1 HKD = 0.875 CNY。
    private let fx = FxRates(base: "CNY", rates: ["CNY": 1.0, "USD": 7.0, "HKD": 0.875],
                             time: nil, source: "test")

    /// 2026-06-01 12:00:00 UTC（中国时间 20:00）。
    private let june1NoonUTC: TimeInterval = 1_780_315_200
    /// 2026-06-30 10:00:00 UTC（中国时间 18:00）。
    private let june30UTC: TimeInterval = 1_782_813_600
    /// 2026-07-31 10:00:00 UTC（中国时间 18:00）。
    private let july31UTC: TimeInterval = 1_785_492_000

    /// 一个标准的测试场景：6-01 以 10 元买入 100 股，6-30 收盘 12，7-31 收盘（现价）15。
    private func standardInput() -> SecurityAnalysisInput {
        input(trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
              prices: [PricePoint(date: "2026-06-01", close: 10),
                       PricePoint(date: "2026-06-30", close: 12)],
              currentPrice: 15)
    }

    private func date(_ day: String) -> Date {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return formatter.date(from: day)!
    }

    // ------------------------------------------------------------ 时间序列汇总

    func testSnapshotsIncludeFees() {
        // 手续费口径：买入费入成本、卖出费扣回款。6-01 买 100 股 10 元 + 费 10（成本 1010）；
        // 6-30 卖 40 股 14 元 − 费 5（净回款 555），收盘 12 → 收益 = 60×12 + 555 − 1010 = 265
        var buy = trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)
        buy.fee = 10
        var sell = trade(.sell, quantity: 40, price: 14, at: june30UTC)
        sell.fee = 5
        let result = WealthAnalysis.snapshots(
            inputs: [input(trades: [buy, sell],
                           prices: [PricePoint(date: "2026-06-01", close: 10),
                                    PricePoint(date: "2026-06-30", close: 12)],
                           currentPrice: 12)],
            dates: ["2026-06-30"], today: "2026-06-30", target: .CNY, fx: nil)
        XCTAssertEqual(result.snapshots[0].value, 720, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].profit, 265, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].buyAmount, 1010, accuracy: 1e-9)
    }

    func testSnapshotsValueAndProfit() {
        let result = WealthAnalysis.snapshots(inputs: [standardInput()],
                                              dates: ["2026-06-30", "2026-07-31"],
                                              today: "2026-07-31",
                                              target: .CNY, fx: nil)
        XCTAssertEqual(result.missingIds.count, 0)
        // 6-30：100 股 × 12 = 1200，收益 200
        XCTAssertEqual(result.snapshots[0].value, 1200, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].profit, 200, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].buyAmount, 1000, accuracy: 1e-9)
        // 7-31 是今天：用现价 15 → 1500，收益 500
        XCTAssertEqual(result.snapshots[1].value, 1500, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[1].profit, 500, accuracy: 1e-9)
    }

    func testSnapshotsBackwardFillBeforeFirstPrice() {
        // 采样日期早于第一根收盘价：用最早一根向前填充
        var input = standardInput()
        input = self.input(trades: input.trades, prices: input.prices, currentPrice: input.currentPrice)
        let result = WealthAnalysis.snapshots(inputs: [input],
                                              dates: ["2026-05-15"], today: "2026-07-31",
                                              target: .CNY, fx: nil)
        // 5-15 还没有交易：数量和收益都为 0（不需要价格）
        XCTAssertEqual(result.snapshots[0].value, 0, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].profit, 0, accuracy: 1e-9)
    }

    func testSnapshotsSellBetweenDates() {
        // 6-01 买 100 股，6-30 以 14 卖出 40 股：6-30 收益 = 60×12 + 40×14 − 1000 = 280
        let trades = [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
                      trade(.sell, quantity: 40, price: 14, at: june30UTC)]
        let result = WealthAnalysis.snapshots(
            inputs: [input(trades: trades,
                           prices: [PricePoint(date: "2026-06-01", close: 10),
                                    PricePoint(date: "2026-06-30", close: 12)],
                           currentPrice: 12)],
            dates: ["2026-06-30"], today: "2026-06-30", target: .CNY, fx: nil)
        XCTAssertEqual(result.snapshots[0].value, 720, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[0].profit, 280, accuracy: 1e-9)
    }

    func testSnapshotsDividendAccumulates() {
        // 6-20 除息每股 2 元，100 股 → 分红 200；7-31 快照收益 = 1500 − 1000 + 200 = 700
        let result = WealthAnalysis.snapshots(
            inputs: [input(trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
                           prices: [PricePoint(date: "2026-06-01", close: 10)],
                           dividends: [DividendEvent(date: "2026-06-20", amount: 2, currency: "CNY")],
                           currentPrice: 15)],
            dates: ["2026-07-31"], today: "2026-07-31", target: .CNY, fx: nil)
        XCTAssertEqual(result.snapshots[0].profit, 700, accuracy: 1e-9)
    }

    func testSnapshotsCrossCurrencyConversion() {
        // 美股 USD 持仓折算成 CNY：100 股 × 现价 10 USD × 7 = 7000 CNY
        let result = WealthAnalysis.snapshots(
            inputs: [input(securityId: "US.AAPL", currency: .USD, market: "US",
                           trades: [trade(.buy, securityId: "US.AAPL", quantity: 100, price: 10,
                                          at: june1NoonUTC, currency: .USD)],
                           prices: [PricePoint(date: "2026-06-01", close: 10)],
                           currentPrice: 10)],
            dates: ["2026-07-31"], today: "2026-07-31", target: .CNY, fx: fx)
        XCTAssertEqual(result.snapshots[0].value, 7000, accuracy: 1e-6)
        // 没有汇率时折算失败，标的计入缺失
        let noFx = WealthAnalysis.snapshots(
            inputs: [input(securityId: "US.AAPL", currency: .USD, market: "US",
                           trades: [trade(.buy, securityId: "US.AAPL", quantity: 100, price: 10,
                                          at: june1NoonUTC, currency: .USD)],
                           prices: [], currentPrice: 10)],
            dates: ["2026-07-31"], today: "2026-07-31", target: .CNY, fx: nil)
        XCTAssertTrue(noFx.missingIds.contains("US.AAPL"))
        XCTAssertEqual(noFx.snapshots[0].value, 0, accuracy: 1e-9)
    }

    // ------------------------------------------------------------ 期间收益

    func testPeriodProfitsMonth1() {
        // 近1月期初 6-30：收益 200（100 股 × 12），期末 7-31：收益 500 → 期间收益 300
        // 分母 = 期初市值 1200 + 期间买入 0 → 收益率 25%
        let result = WealthAnalysis.periodProfits(inputs: [standardInput()], target: .CNY,
                                                  fx: nil, today: date("2026-07-31"))
        let m1 = result.rows.first { $0.period == .m1 }!
        XCTAssertEqual(m1.profit, 300, accuracy: 1e-9)
        XCTAssertEqual(m1.rate ?? 0, 0.25, accuracy: 1e-9)
    }

    func testPeriodProfitsSinceHolding() {
        // 持仓以来：期初在首次交易前，全为 0 → 收益 500，收益率 = 500/1000 = 50%
        let result = WealthAnalysis.periodProfits(inputs: [standardInput()], target: .CNY,
                                                  fx: nil, today: date("2026-07-31"))
        let all = result.rows.first { $0.period == .all }!
        XCTAssertEqual(all.profit, 500, accuracy: 1e-9)
        XCTAssertEqual(all.rate ?? 0, 0.5, accuracy: 1e-9)
        // 今年以来：期初 2025-12-31 还没买入 → 期初为 0，收益率 = 500/(0+1000) = 50%
        let ytd = result.rows.first { $0.period == .ytd }!
        XCTAssertEqual(ytd.profit, 500, accuracy: 1e-9)
        XCTAssertEqual(ytd.rate ?? 0, 0.5, accuracy: 1e-9)
    }

    // ------------------------------------------------------------ 手动标的价格记录

    /// 手动标的的测试场景：6-01 以 1.0 买入 100 份；价格记录 6-15 → 1.10，7-10 → 1.20。
    private func manualPriceInput() -> SecurityAnalysisInput {
        input(securityId: "私募A", market: nil,
              trades: [trade(.buy, securityId: "私募A", quantity: 100, price: 1.0,
                             at: june1NoonUTC, manual: true)],
              prices: [PricePoint(date: "2026-06-15", close: 1.10),
                       PricePoint(date: "2026-07-10", close: 1.20)],
              currentPrice: 1.20)
    }

    func testSnapshotsManualPriceRecords() {
        // 每条价格自其日期起生效直到下一条更近的记录；首条记录之前的日期用最早记录向前填充
        let result = WealthAnalysis.snapshots(
            inputs: [manualPriceInput()],
            dates: ["2026-06-14", "2026-06-15", "2026-07-09", "2026-07-10"],
            today: "2026-07-31", target: .CNY, fx: nil)
        // 6-14：首条记录之前，向前填充 1.10 → 市值 110
        XCTAssertEqual(result.snapshots[0].value, 110, accuracy: 1e-9)
        // 6-15 起第一条记录生效：1.10 → 110，收益 10
        XCTAssertEqual(result.snapshots[1].value, 110, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[1].profit, 10, accuracy: 1e-9)
        // 7-09 仍生效第一条：1.10 → 110
        XCTAssertEqual(result.snapshots[2].value, 110, accuracy: 1e-9)
        // 7-10 起第二条记录生效：1.20 → 120，收益 20
        XCTAssertEqual(result.snapshots[3].value, 120, accuracy: 1e-9)
        XCTAssertEqual(result.snapshots[3].profit, 20, accuracy: 1e-9)
    }

    func testPeriodProfitsManualPriceRecords() {
        // 近1月期初 6-30 生效记录 1.10 → 收益 10；期末（今天）现价 1.20 → 收益 20 → 期间收益 10
        // 分母 = 期初市值 110 + 期间买入 0 → 收益率 = 10/110
        let result = WealthAnalysis.periodProfits(inputs: [manualPriceInput()], target: .CNY,
                                                  fx: nil, today: date("2026-07-31"))
        let m1 = result.rows.first { $0.period == .m1 }!
        XCTAssertEqual(m1.profit, 10, accuracy: 1e-9)
        XCTAssertEqual(m1.rate ?? 0, 10.0 / 110.0, accuracy: 1e-9)
    }

    // ------------------------------------------------------------ 日期工具

    func testSampleDatesMonth() {
        let dates = WealthAnalysis.sampleDates(fromDay: "2026-01-15", unit: .month,
                                               today: date("2026-03-10"))
        XCTAssertEqual(dates, ["2026-01-31", "2026-02-28", "2026-03-10"])  // 2026 不是闰年
    }

    func testSampleDatesYear() {
        let dates = WealthAnalysis.sampleDates(fromDay: "2024-05-10", unit: .year,
                                               today: date("2026-03-10"))
        XCTAssertEqual(dates, ["2024-12-31", "2025-12-31", "2026-03-10"])
    }

    func testSampleDatesCurrentMonthOnly() {
        let dates = WealthAnalysis.sampleDates(fromDay: "2026-03-05", unit: .month,
                                               today: date("2026-03-10"))
        XCTAssertEqual(dates, ["2026-03-10"])
    }

    func testFirstTradeDay() {
        let inputs = [standardInput()]
        XCTAssertEqual(WealthAnalysis.firstTradeDay(of: inputs), "2026-06-01")
    }
}

/// 资产分析（AssetAnalysis.totalProfit）的单元测试：持仓 + 卖出合并计算总盈亏。
final class AssetAnalysisTests: XCTestCase {

    private func trade(_ side: TradeSide, quantity: Double, price: Double,
                       at tradedAt: TimeInterval) -> TradeRecord {
        TradeRecord(id: UUID().uuidString, side: side, securityId: "SH.600519", manual: false,
                    name: "测试标的", quantity: quantity, price: price, currency: .CNY,
                    fee: 0, category: .stableStock, tradedAt: tradedAt)
    }

    private let june1NoonUTC: TimeInterval = 1_780_315_200

    func testHeldAssetProfit() {
        // 持有中：10 元买 100 股，现价 11 → 总盈亏 100，收益率 10%
        let result = AssetAnalysis.totalProfit(
            trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
            dividendEvents: [], price: 11, fxRates: nil)!
        XCTAssertEqual(result.profit, 100, accuracy: 1e-9)
        XCTAssertEqual(result.quantity, 100, accuracy: 1e-9)
        XCTAssertEqual(result.rate ?? 0, 0.1, accuracy: 1e-9)
    }

    func testSoldAssetProfitIncludesDividend() {
        // 已清仓：6-01 以 10 元买 100 股，6-21 以 12 元全卖，6-20 除息每股 1 元（卖出前持有）→ 总盈亏 300
        let result = AssetAnalysis.totalProfit(
            trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
                     trade(.sell, quantity: 100, price: 12, at: june1NoonUTC + 86400 * 20)],
            dividendEvents: [DividendEvent(date: "2026-06-20", amount: 1, currency: "CNY")],
            price: nil, fxRates: nil)!
        XCTAssertEqual(result.profit, 300, accuracy: 1e-9)
        XCTAssertEqual(result.quantity, 0, accuracy: 1e-9)
        XCTAssertEqual(result.sellAmount, 1200, accuracy: 1e-9)
        XCTAssertEqual(result.rate ?? 0, 0.3, accuracy: 1e-9)
    }

    func testHeldAssetWithoutPriceReturnsNil() {
        // 持有中但查不到现价 → 无法计算
        let result = AssetAnalysis.totalProfit(
            trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
            dividendEvents: [], price: nil, fxRates: nil)
        XCTAssertNil(result)
    }

    func testDilutedCostUserScenario() {
        // 用户案例：1-01 买 1000 股 10 元；3-01 分红每股 1 元；6-01 卖 200 股 15 元；现价 18
        // 浮动收益 7200 + 兑现收益 1200 = 累计收益 8400，累计收益率 = 8400/10000 = 84%
        let jan1NoonUTC: TimeInterval = 1_767_268_800  // 2026-01-01 12:00 UTC（中国 20:00）
        let result = AssetAnalysis.totalProfit(
            trades: [trade(.buy, quantity: 1000, price: 10, at: jan1NoonUTC),
                     trade(.sell, quantity: 200, price: 15, at: june1NoonUTC)],
            dividendEvents: [DividendEvent(date: "2026-03-01", amount: 1, currency: "CNY")],
            price: 18, fxRates: nil)!
        XCTAssertEqual(result.profit, 8400, accuracy: 1e-9)
        XCTAssertEqual(result.buyAmount, 10000, accuracy: 1e-9)
        XCTAssertEqual(result.rate ?? 0, 0.84, accuracy: 1e-9)
        XCTAssertEqual(result.quantity, 800, accuracy: 1e-9)
    }

    func testFeesIncluded() {
        // 买入手续费 10 入成本（成本 1010）；卖出手续费 5 扣回款：
        // 6-01 买 100 股 10 元 + 费 10；6-21 全卖 12 元 − 费 5 → 兑现 = 1195 − 1010 = 185
        // 已清仓 → 累计收益 = 185，累计收益率 = 185/1010
        var buy = trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)
        buy.fee = 10
        var sell = trade(.sell, quantity: 100, price: 12, at: june1NoonUTC + 86400 * 20)
        sell.fee = 5
        let result = AssetAnalysis.totalProfit(
            trades: [buy, sell],
            dividendEvents: [], price: nil, fxRates: nil)!
        XCTAssertEqual(result.profit, 185, accuracy: 1e-9)
        XCTAssertEqual(result.buyAmount, 1010, accuracy: 1e-9)
        XCTAssertEqual(result.sellAmount, 1195, accuracy: 1e-9)
        XCTAssertEqual(result.rate ?? 0, 185.0 / 1010.0, accuracy: 1e-9)
    }
}

/// 组合分析（PortfolioAnalysis.categoryShares）的单元测试：类别占比和阈值检查。
final class PortfolioAnalysisTests: XCTestCase {

    private func holding(_ securityId: String, _ category: AssetCategory,
                         quantity: Double, currency: CurrencyCode = .CNY) -> Holding {
        Holding(securityId: securityId, manual: false, name: securityId, currency: currency,
                category: category, quantity: quantity, costPrice: 1)
    }

    private func portfolio(_ ids: [String], thresholds: [String: PortfolioThreshold]) -> Portfolio {
        Portfolio(id: "p1", name: "测试组合", securityIds: ids, thresholds: thresholds)
    }

    func testCategorySharesAndBreach() {
        // 稳健股票 100 股 × 60 = 6000，黄金 100 股 × 40 = 4000 → 占比 60% / 40%
        let holdings = ["SH.A": holding("SH.A", .stableStock, quantity: 100),
                        "SH.B": holding("SH.B", .gold, quantity: 100)]
        let prices = ["SH.A": 60.0, "SH.B": 40.0]
        let portfolio = portfolio(["SH.A", "SH.B"],
                                  thresholds: ["稳健股票": PortfolioThreshold(min: nil, max: 50),
                                               "黄金": PortfolioThreshold(min: 50, max: nil)])
        let result = PortfolioAnalysis.categoryShares(portfolio: portfolio, holdings: holdings,
                                                      prices: prices, target: .CNY, fx: nil)
        XCTAssertEqual(result.totalValue, 10000, accuracy: 1e-9)
        XCTAssertEqual(result.missingCount, 0)
        let stable = result.shares.first { $0.category == .stableStock }!
        XCTAssertEqual(stable.share, 0.6, accuracy: 1e-9)
        XCTAssertTrue(stable.breach)   // 60% > 上限 50%
        let gold = result.shares.first { $0.category == .gold }!
        XCTAssertTrue(gold.breach)     // 40% < 下限 50%
    }

    func testSharesIncludeAllCategoriesInFixedOrder() {
        // 全部 6 类都返回，按固定顺序（债券基金/稳健股票/高成长股票/黄金/私募/现金），
        // 组合里没有的类别价值为 0、占比为 0，方便设置阈值
        let holdings = ["SH.A": holding("SH.A", .gold, quantity: 100)]
        let result = PortfolioAnalysis.categoryShares(
            portfolio: portfolio(["SH.A"], thresholds: ["现金": PortfolioThreshold(min: 5, max: nil)]),
            holdings: holdings, prices: ["SH.A": 60.0], target: .CNY, fx: nil)
        XCTAssertEqual(result.shares.map(\.category), AssetCategory.allCases)
        XCTAssertEqual(result.shares.map(\.category),
                       [.bondFund, .stableStock, .growthStock, .gold, .privateFund, .cash])
        let gold = result.shares.first { $0.category == .gold }!
        XCTAssertEqual(gold.share, 1.0, accuracy: 1e-9)
        let cash = result.shares.first { $0.category == .cash }!
        XCTAssertEqual(cash.value, 0, accuracy: 1e-9)
        XCTAssertEqual(cash.share, 0, accuracy: 1e-9)
        XCTAssertTrue(cash.breach)     // 0% < 下限 5%
    }

    func testMissingPriceExcluded() {
        // 一个资产缺价格不计入：只有稳健股票 6000 → 占比 100%
        let holdings = ["SH.A": holding("SH.A", .stableStock, quantity: 100),
                        "SH.B": holding("SH.B", .gold, quantity: 100)]
        let result = PortfolioAnalysis.categoryShares(
            portfolio: portfolio(["SH.A", "SH.B"], thresholds: [:]),
            holdings: holdings, prices: ["SH.A": 60.0], target: .CNY, fx: nil)
        XCTAssertEqual(result.missingCount, 1)
        let stable = result.shares.first { $0.category == .stableStock }!
        XCTAssertEqual(stable.share, 1.0, accuracy: 1e-9)
        XCTAssertFalse(stable.breach)  // 没有阈值不算越限
        let gold = result.shares.first { $0.category == .gold }!
        XCTAssertEqual(gold.value, 0, accuracy: 1e-9)
    }

    func testSoldMemberIgnored() {
        // 组合里的资产已经卖出（不在持仓里）→ 自动忽略
        let holdings = ["SH.A": holding("SH.A", .stableStock, quantity: 100)]
        let result = PortfolioAnalysis.categoryShares(
            portfolio: portfolio(["SH.A", "SH.B"], thresholds: [:]),
            holdings: holdings, prices: ["SH.A": 60.0], target: .CNY, fx: nil)
        XCTAssertEqual(result.totalValue, 6000, accuracy: 1e-9)
        XCTAssertEqual(result.shares.filter { $0.value > 0 }.count, 1)
    }

    func testThresholdBreaches() {
        let threshold = PortfolioThreshold(min: 20, max: 60)
        XCTAssertFalse(threshold.breaches(0.4))
        XCTAssertTrue(threshold.breaches(0.1))   // 低于下限
        XCTAssertTrue(threshold.breaches(0.7))   // 高于上限
        XCTAssertFalse(PortfolioThreshold(min: nil, max: nil).breaches(0.5))
    }
}
