import XCTest
@testable import WealthAide

/// 持仓收益计算的单元测试（摊薄成本法）：买卖结转、分红摊薄、手续费、除息补偿、时区和跨币种折算。
/// 交易时间戳用注释里的 UTC 时间构造，除息日边界见各用例说明。
final class HoldingProfitTests: XCTestCase {

    // ------------------------------------------------------------ 构造工具

    /// 一条交易记录。side/数量/价格/时间/手续费可变，其余字段用固定值。
    private func trade(_ side: TradeSide, securityId: String = "SH.600519",
                       quantity: Double, price: Double, at tradedAt: TimeInterval,
                       currency: CurrencyCode = .CNY, fee: Double = 0, manual: Bool = false) -> TradeRecord {
        TradeRecord(id: UUID().uuidString, side: side, securityId: securityId, manual: manual,
                    name: "测试标的", quantity: quantity, price: price, currency: currency,
                    fee: fee, category: .stableStock, tradedAt: tradedAt)
    }

    private func holding(securityId: String = "SH.600519", quantity: Double,
                         costPrice: Double, currency: CurrencyCode = .CNY,
                         manual: Bool = false) -> Holding {
        Holding(securityId: securityId, manual: manual, name: "测试标的", currency: currency,
                category: .stableStock, quantity: quantity, costPrice: costPrice)
    }

    private func quote(price: Double, prevClose: Double?, exDividend: Double? = nil) -> Quote {
        Quote(id: "HK.00700", code: "00700", name: "腾讯控股", market: "HK", currency: "HKD",
              priceType: "realtime", price: price, prevClose: prevClose, exDividend: exDividend,
              change: nil, changePercent: nil, open: nil, high: nil, low: nil,
              time: nil, date: nil, accNav: nil, yieldPer10k: nil, sevenDayYield: nil, source: "test")
    }

    private func dividend(_ date: String, _ amount: Double, currency: String = "CNY") -> DividendEvent {
        DividendEvent(date: date, amount: amount, currency: currency)
    }

    /// 汇率：1 USD = 7 CNY，1 HKD = 0.875 CNY（即 1 USD = 8 HKD）。
    private let fx = FxRates(base: "CNY", rates: ["CNY": 1.0, "USD": 7.0, "HKD": 0.875],
                             time: nil, source: "test")

    /// 2026-06-01 12:00:00 UTC（中国时间 20:00，纽约时间 08:00）。
    private let june1NoonUTC: TimeInterval = 1_780_315_200

    // ------------------------------------------------------------ 买卖收益

    func testBuyOnlyProfit() {
        // 10 元买 100 股，现价 12：收益 200，收益率 20%
        let h = holding(quantity: 100, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
                                      dividendEvents: [], price: 12, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 200, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 1000, accuracy: 1e-9)
        XCTAssertEqual(p.rate ?? 0, 0.2, accuracy: 1e-9)
        XCTAssertNil(p.daily)  // 没有报价就没有当日收益
    }

    func testSellCarriesCostOut() {
        // 10 元买 100 股（成本 1000），12 元卖 40 股：按单位成本 10 结转 400，兑现收益 80；
        // 剩余成本 600，现价 12 → 市值 720，浮动收益 120，收益率 = 120/600 = 20%
        let h = holding(quantity: 60, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.sell, quantity: 40, price: 12, at: june1NoonUTC + 86400),
        ], dividendEvents: [], price: 12, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 120, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 600, accuracy: 1e-9)
        XCTAssertEqual(p.realized, 80, accuracy: 1e-9)
        XCTAssertEqual(p.buyTotal, 1000, accuracy: 1e-9)
        XCTAssertEqual(p.rate ?? 0, 0.2, accuracy: 1e-9)
    }

    func testFeesIncluded() {
        // 买入手续费 10 入成本（成本 1010，单位成本 10.1）；卖出手续费 2 从回款扣除：
        // 卖 40 股结转 1010×0.4 = 404，兑现 = 480 − 2 − 404 = 74；剩余成本 606
        // 现价 12 → 市值 720，浮动收益 = 720 − 606 = 114
        let h = holding(quantity: 60, costPrice: 10.1)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC, fee: 10),
            trade(.sell, quantity: 40, price: 12, at: june1NoonUTC + 86400, fee: 2),
        ], dividendEvents: [], price: 12, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 114, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 606, accuracy: 1e-9)
        XCTAssertEqual(p.realized, 74, accuracy: 1e-9)
        XCTAssertEqual(p.buyTotal, 1010, accuracy: 1e-9)
        XCTAssertEqual(p.rate ?? 0, 114.0 / 606.0, accuracy: 1e-9)
    }

    func testDilutedCostUserScenario() {
        // 用户案例：1-01 买 1000 股 10 元；3-01 分红每股 1 元（成本 9000，单位 9）；
        // 6-01 卖 200 股 15 元（结转 1800，兑现 1200，剩余成本 7200）；现价 18
        // → 浮动收益 14400 − 7200 = 7200，收益率 100%，累计收益 7200 + 1200 = 8400
        let jan1NoonUTC: TimeInterval = 1_767_268_800  // 2026-01-01 12:00 UTC（中国 20:00）
        let h = holding(quantity: 800, costPrice: 9)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 1000, price: 10, at: jan1NoonUTC),
            trade(.sell, quantity: 200, price: 15, at: june1NoonUTC),
        ], dividendEvents: [dividend("2026-03-01", 1)], price: 18, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 7200, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 7200, accuracy: 1e-9)
        XCTAssertEqual(p.rate ?? 0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(p.realized, 1200, accuracy: 1e-9)
        XCTAssertEqual(p.buyTotal, 10000, accuracy: 1e-9)
        XCTAssertEqual(p.profit + p.realized, 8400, accuracy: 1e-9)  // 累计收益
        XCTAssertEqual((p.profit + p.realized) / p.buyTotal, 0.84, accuracy: 1e-9)  // 累计收益率
    }

    func testManualHoldingProfit() {
        // 手动标的用传入的手动价格：成本 5000，手动现价 5.5，1000 份 → 收益 500
        let h = holding(securityId: "SIMU001", quantity: 1000, costPrice: 5, manual: true)
        let p = HoldingProfit.compute(holding: h,
                                      trades: [trade(.buy, securityId: "SIMU001", quantity: 1000, price: 5,
                                                     at: june1NoonUTC, manual: true)],
                                      dividendEvents: [], price: 5.5, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 500, accuracy: 1e-9)
        XCTAssertNil(p.daily)
    }

    // ------------------------------------------------------------ 分红

    func testDividendCountsWhenBoughtBeforeExDate() {
        // 2026-06-01 买入，2026-06-26 除息每股 2 元：100 股分红 200 元摊薄成本（1000 → 800），
        // 现价 10 → 浮动收益 = 1000 − 800 = 200
        let h = holding(quantity: 100, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
                                      dividendEvents: [dividend("2026-06-26", 2)],
                                      price: 10, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 200, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 800, accuracy: 1e-9)
    }

    func testBuyOnExDateNotEntitled() {
        // 除息日当天（中国时间）买入不享受本次分红：2026-06-26 10:00 中国时间买入
        // = 2026-06-26 02:00 UTC = 1782439200
        let h = holding(quantity: 100, costPrice: 10)
        let buyOnExDate: TimeInterval = 1_782_439_200
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 10, at: buyOnExDate)],
                                      dividendEvents: [dividend("2026-06-26", 2)],
                                      price: 10, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 0, accuracy: 1e-9)
    }

    func testSellOnExDateStillEntitled() {
        // 6-01 买 100 股 10 元；除息日 6-26 分红每股 2 元先摊薄成本（1000 → 800，单位 8）；
        // 当天卖出 40 股 11 元：按摊薄后成本结转 320，兑现 440 − 320 = 120，剩余成本 480；
        // 现价 11 → 市值 660，浮动收益 = 660 − 480 = 180（累计 = 180 + 120 = 300）
        let sellOnExDate: TimeInterval = 1_782_439_200  // 2026-06-26 10:00 中国时间
        let h = holding(quantity: 60, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.sell, quantity: 40, price: 11, at: sellOnExDate),
        ], dividendEvents: [dividend("2026-06-26", 2)], price: 11, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 180, accuracy: 1e-9)
        XCTAssertEqual(p.costBasis, 480, accuracy: 1e-9)
        XCTAssertEqual(p.realized, 120, accuracy: 1e-9)
    }

    func testDividendBeforeBuyNotCounted() {
        // 除息日早于买入日，分红不计入
        let h = holding(quantity: 100, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)],
                                      dividendEvents: [dividend("2025-12-19", 2)],
                                      price: 10, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 0, accuracy: 1e-9)
    }

    func testUSDividendUsesNewYorkDate() {
        // 美股除息日按纽约时间判断。除息日 2026-06-10：
        // 买入时间 2026-06-10 01:00 UTC = 纽约 2026-06-09 21:00（除息日前）→ 享受分红
        let h = holding(securityId: "US.AAPL", quantity: 100, costPrice: 100, currency: .USD)
        let buyBeforeEx: TimeInterval = 1_781_053_200  // 2026-06-10 01:00 UTC
        let p = HoldingProfit.compute(holding: h,
                                      trades: [trade(.buy, securityId: "US.AAPL", quantity: 100,
                                                     price: 100, at: buyBeforeEx, currency: .USD)],
                                      dividendEvents: [dividend("2026-06-10", 0.25, currency: "USD")],
                                      price: 100, quote: nil, fxRates: nil)
        XCTAssertEqual(p.profit, 25, accuracy: 1e-9)

        // 买入时间 2026-06-10 05:00 UTC = 纽约 2026-06-10 01:00（除息日当天）→ 不享受
        let buyOnEx: TimeInterval = 1_781_067_600
        let p2 = HoldingProfit.compute(holding: h,
                                       trades: [trade(.buy, securityId: "US.AAPL", quantity: 100,
                                                      price: 100, at: buyOnEx, currency: .USD)],
                                       dividendEvents: [dividend("2026-06-10", 0.25, currency: "USD")],
                                       price: 100, quote: nil, fxRates: nil)
        XCTAssertEqual(p2.profit, 0, accuracy: 1e-9)
    }

    func testCrossCurrencyDividendConverted() {
        // 港股持仓 HKD，分红是 USD（如阿里）：1 美元 × 100 股 = 100 USD = 800 HKD
        let h = holding(securityId: "HK.09988", quantity: 100, costPrice: 80, currency: .HKD)
        let p = HoldingProfit.compute(holding: h,
                                      trades: [trade(.buy, securityId: "HK.09988", quantity: 100,
                                                     price: 80, at: june1NoonUTC, currency: .HKD)],
                                      dividendEvents: [dividend("2026-06-10", 1, currency: "USD")],
                                      price: 80, quote: nil, fxRates: fx)
        XCTAssertEqual(p.profit, 800, accuracy: 1e-6)

        // 没有汇率时这笔分红跳过，收益不含分红
        let p2 = HoldingProfit.compute(holding: h,
                                       trades: [trade(.buy, securityId: "HK.09988", quantity: 100,
                                                      price: 80, at: june1NoonUTC, currency: .HKD)],
                                       dividendEvents: [dividend("2026-06-10", 1, currency: "USD")],
                                       price: 80, quote: nil, fxRates: nil)
        XCTAssertEqual(p2.profit, 0, accuracy: 1e-9)
    }

    // ------------------------------------------------------------ 手动分红记录（side = dividend）

    func testManualDividendDilutesCost() {
        // 买 100 股 10 元（成本 1000），手动分红 300 元（手续费 0）摊薄成本 → 700；
        // 现价 10 → 市值 1000，浮动收益 300；buyTotal 不含分红
        let h = holding(quantity: 100, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.dividend, quantity: 0, price: 300, at: june1NoonUTC + 86400),
        ], dividendEvents: [], price: 10, quote: nil, fxRates: nil)
        XCTAssertEqual(p.costBasis, 700, accuracy: 1e-9)
        XCTAssertEqual(p.profit, 300, accuracy: 1e-9)
        XCTAssertEqual(p.buyTotal, 1000, accuracy: 1e-9)
        XCTAssertEqual(p.unitCost(quantity: 100) ?? 0, 7, accuracy: 1e-9)
    }

    func testManualDividendFeeDeducted() {
        // 分红 300 元扣手续费 5 元 → 净额 295 摊薄成本；成本 1000 → 705
        let h = holding(quantity: 100, costPrice: 10)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.dividend, quantity: 0, price: 300, at: june1NoonUTC + 86400, fee: 5),
        ], dividendEvents: [], price: 10, quote: nil, fxRates: nil)
        XCTAssertEqual(p.costBasis, 705, accuracy: 1e-9)
        XCTAssertEqual(p.profit, 295, accuracy: 1e-9)
    }

    func testManualDividendSameDayAsBuy() {
        // 手动分红和买入同一天：分红先于当天交易摊薄（与自动分红同一约定），
        // 成本 = 1000 - 300 + 1200 = 1900；quantity 200
        let h = holding(quantity: 200, costPrice: 9.5)
        let p = HoldingProfit.compute(holding: h, trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.dividend, quantity: 0, price: 300, at: june1NoonUTC),
            trade(.buy, quantity: 100, price: 12, at: june1NoonUTC + 3600),
        ], dividendEvents: [], price: 12, quote: nil, fxRates: nil)
        XCTAssertEqual(p.costBasis, 1900, accuracy: 1e-9)
        XCTAssertEqual(p.profit, 2400 - 1900, accuracy: 1e-9)
    }

    func testManualDividendIgnoredInHoldingAggregation() {
        // Holding.from：分红记录不影响数量和成本价（两笔买入 + 一笔分红 → 200 份，均价 11）
        let h = Holding.from(trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.dividend, quantity: 0, price: 500, at: june1NoonUTC + 50),
            trade(.buy, quantity: 100, price: 12, at: june1NoonUTC + 100),
        ])
        XCTAssertEqual(h?.quantity ?? 0, 200, accuracy: 1e-9)
        XCTAssertEqual(h?.costPrice ?? 0, 11, accuracy: 1e-9)
    }

    func testManualDividendSuppressesAutoEvents() {
        // 手动分红优先：有手动分红记录时，接口分红事件被忽略，避免同一笔分红重复摊薄；
        // 没有手动记录时接口事件照常生效
        let autoEvents = [dividend("2026-06-26", 2)]
        let withManual = [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
                          trade(.dividend, quantity: 0, price: 200, at: june1NoonUTC + 86400)]
        XCTAssertTrue(effectiveDividendEvents(autoEvents: autoEvents, trades: withManual).isEmpty)
        let withoutManual = [trade(.buy, quantity: 100, price: 10, at: june1NoonUTC)]
        XCTAssertEqual(effectiveDividendEvents(autoEvents: autoEvents, trades: withoutManual), autoEvents)
    }

    // ------------------------------------------------------------ 当日收益

    func testDailyProfitWithQuote() {
        // 昨收 10，现价 10.5，100 股 → 当日 +50，当日收益率 = 50/1000 = 5%
        let h = holding(quantity: 100, costPrice: 9)
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 9, at: june1NoonUTC)],
                                      dividendEvents: [], price: 10.5,
                                      quote: quote(price: 10.5, prevClose: 10), fxRates: nil)
        XCTAssertEqual(p.daily ?? 0, 50, accuracy: 1e-9)
        XCTAssertEqual(p.prevValue ?? 0, 1000, accuracy: 1e-9)
        XCTAssertEqual(p.dailyRate ?? 0, 0.05, accuracy: 1e-9)
    }

    func testDailyProfitWithExDividendCompensation() {
        // 除息日：昨收 10（未扣分红），现价 9.8，每股分红 0.5 → 当日 = (9.8-10+0.5)×100 = +30
        let h = holding(securityId: "HK.00700", quantity: 100, costPrice: 9, currency: .HKD)
        let p = HoldingProfit.compute(holding: h,
                                      trades: [trade(.buy, securityId: "HK.00700", quantity: 100,
                                                     price: 9, at: june1NoonUTC, currency: .HKD)],
                                      dividendEvents: [], price: 9.8,
                                      quote: quote(price: 9.8, prevClose: 10, exDividend: 0.5), fxRates: nil)
        XCTAssertEqual(p.daily ?? 0, 30, accuracy: 1e-9)
    }

    func testDailyNilWhenPrevCloseMissing() {
        let h = holding(quantity: 100, costPrice: 9)
        let p = HoldingProfit.compute(holding: h, trades: [trade(.buy, quantity: 100, price: 9, at: june1NoonUTC)],
                                      dividendEvents: [], price: 10,
                                      quote: quote(price: 10, prevClose: nil), fxRates: nil)
        XCTAssertNil(p.daily)
        XCTAssertNil(p.prevValue)
        XCTAssertNil(p.dailyRate)
    }

    // ------------------------------------------------------------ 聚合

    func testHoldingFromTrades() {
        // Holding.from 聚合：两笔买入一笔卖出，数量 150，加权成本价 (100×10+100×12)/200 = 11
        let h = Holding.from(trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.buy, quantity: 100, price: 12, at: june1NoonUTC + 100),
            trade(.sell, quantity: 50, price: 15, at: june1NoonUTC + 200),
        ])
        XCTAssertEqual(h?.quantity ?? 0, 150, accuracy: 1e-9)
        XCTAssertEqual(h?.costPrice ?? 0, 11, accuracy: 1e-9)
        // 全部卖出后没有持仓
        XCTAssertNil(Holding.from(trades: [
            trade(.buy, quantity: 100, price: 10, at: june1NoonUTC),
            trade(.sell, quantity: 100, price: 10, at: june1NoonUTC + 100),
        ]))
    }
}
