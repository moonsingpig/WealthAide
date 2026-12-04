import XCTest
@testable import WealthAide

/// 交易记录修改的超卖校验：修改一条记录后按时间重放，任何时刻卖出不得超过当时持仓。
final class TradeValidationTests: XCTestCase {

    /// 一条交易记录。side/数量/时间可变，其余字段用固定值。
    private func trade(_ side: TradeSide, id: String, securityId: String = "SH.600519",
                       quantity: Double, at tradedAt: TimeInterval) -> TradeRecord {
        TradeRecord(id: id, side: side, securityId: securityId, manual: false,
                    name: "测试标的", quantity: quantity, price: 10, currency: .CNY,
                    fee: 0, category: .stableStock, tradedAt: tradedAt)
    }

    private let t1: TimeInterval = 1_700_000_000
    private let t2: TimeInterval = 1_700_100_000
    private let t3: TimeInterval = 1_700_200_000

    func testNoOversellKeepsValid() {
        // 买 100 后卖 60，把卖出改成 40 仍合法
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 60, at: t2)
        var updated = sell
        updated.quantity = 40
        XCTAssertNil(TradeValidation.oversellError(replacing: updated, in: [buy, sell]))
    }

    func testIncreasingSellQuantityOversells() {
        // 买 100 后卖 60，把卖出改成 120 → 超卖
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 60, at: t2)
        var updated = sell
        updated.quantity = 120
        XCTAssertNotNil(TradeValidation.oversellError(replacing: updated, in: [buy, sell]))
    }

    func testMovingBuyAfterSellOversells() {
        // 买 100（t1）后卖 60（t2），把买入时间改到卖出之后 → 卖出时没有持仓
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 60, at: t2)
        var updated = buy
        updated.tradedAt = t3
        XCTAssertNotNil(TradeValidation.oversellError(replacing: updated, in: [buy, sell]))
    }

    func testReducingBuyQuantityOversellsLaterSell() {
        // 买 100 后卖 80，把买入改成 50 → 后面卖出超卖
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 80, at: t2)
        var updated = buy
        updated.quantity = 50
        XCTAssertNotNil(TradeValidation.oversellError(replacing: updated, in: [buy, sell]))
    }

    func testDividendNeverOversells() {
        // 分红记录不影响数量：已清仓的标的修改分红时间也合法
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 100, at: t2)
        var dividend = trade(.dividend, id: "d", quantity: 0, at: t3)
        dividend.price = 500
        XCTAssertNil(TradeValidation.oversellError(replacing: dividend, in: [buy, sell, dividend]))
    }

    func testOtherSecurityNotAffected() {
        // 不同标的互不影响：A 标的的修改不因 B 标的的记录误判
        let buyA = trade(.buy, id: "ba", securityId: "SH.600519", quantity: 100, at: t1)
        let sellA = trade(.sell, id: "sa", securityId: "SH.600519", quantity: 100, at: t2)
        let buyB = trade(.buy, id: "bb", securityId: "HK.00700", quantity: 50, at: t1)
        var updated = sellA
        updated.quantity = 100
        XCTAssertNil(TradeValidation.oversellError(replacing: updated, in: [buyA, sellA, buyB]))
    }

    func testSameTimestampKeepsOriginalOrder() {
        // 同一时刻的记录保持原列表顺序：先买后卖合法，先卖后买超卖
        let buy = trade(.buy, id: "b", quantity: 100, at: t1)
        let sell = trade(.sell, id: "s", quantity: 100, at: t1)
        var priceOnlyUpdate = sell
        priceOnlyUpdate.price = 12  // 改价格不动时间，顺序不变
        XCTAssertNil(TradeValidation.oversellError(replacing: priceOnlyUpdate, in: [buy, sell]))
        XCTAssertNotNil(TradeValidation.oversellError(replacing: priceOnlyUpdate, in: [sell, buy]))
    }
}
