import Foundation

/// 历史收盘价数据点，与服务端 /api/v1/history 的 points 条目对应。
struct PricePoint: Decodable, Hashable {
    let date: String   // YYYY-MM-DD，升序
    let close: Double
}

/// 盈亏分析里一个标的的输入数据。
struct SecurityAnalysisInput {
    let securityId: String
    let currency: CurrencyCode
    let market: String?           // SH/SZ/BJ/HK/US/OF；手动标的为 nil
    let trades: [TradeRecord]     // 该标的的全部交易记录
    let prices: [PricePoint]      // 历史收盘价，升序（手动标的/货币基金用现价合成的常数序列）
    let dividends: [DividendEvent]
    let currentPrice: Double?     // 现价：线上标的用行情价，手动标的用手动价
}

/// 一个时间点上的汇总状态（已折算成目标货币）。
struct WealthSnapshot: Hashable {
    let date: String
    var value: Double      // 总市值
    var profit: Double     // 累计收益 = 市值 + 累计卖出净回款 − 累计买入（含费）+ 持有期分红
    var buyAmount: Double  // 累计买入金额（含买入手续费，收益率的分母）
}

/// 折线图的时间单位：按月或按年聚合。
enum ChartTimeUnit: String, CaseIterable, Identifiable {
    case month = "月"
    case year = "年"

    var id: String { rawValue }
}

/// 盈亏分析的时间段。
enum ProfitPeriod: String, CaseIterable, Identifiable {
    case m1 = "近1月"
    case m3 = "近3月"
    case m6 = "近半年"
    case y1 = "近1年"
    case ytd = "今年以来"
    case all = "持仓以来"

    var id: String { rawValue }
}

/// 一个时间段的收益结果。
struct PeriodProfit: Identifiable, Hashable {
    let period: ProfitPeriod
    let profit: Double
    let rate: Double?

    var id: String { period.rawValue }
}

/// 盈亏分析的核心计算：把一组标的按时间序列汇总成总市值、累计收益和累计买入金额。
/// 口径：累计收益 = 市值 + 累计卖出净回款（扣卖出手续费）− 累计买入（含买入手续费）+ 持有期分红，
/// 与摊薄成本法下「浮动收益 + 卖出兑现收益」恒等，即与资产分析的累计收益一致。
/// 除息日当天及之后的交易不参与该次分红；不同币种的分红按汇率折算。
enum WealthAnalysis {
    private static var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private static let chinaDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return formatter
    }()

    private static let usDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "America/New_York")
        return formatter
    }()

    /// 一个标的预处理后的时间序列，按日期取值都用二分查找。
    private struct SecurityState {
        let securityId: String
        let currency: CurrencyCode
        let tradeDays: [String]      // 每笔交易的市场当地日期，升序
        let qtyAfter: [Double]       // 该笔交易之后的累计数量
        let buyAfter: [Double]       // 该笔交易之后的累计买入金额（标的币种）
        let sellAfter: [Double]      // 该笔交易之后的累计卖出金额
        let dividendDates: [String]  // 有分红收入的事件日期，升序
        let dividendAmounts: [Double] // 每次事件的分红收入（标的币种），与日期一一对应
        let prices: [PricePoint]     // 升序
        let currentPrice: Double?

        /// 在某个日期（含）之前的累计交易状态；该日期前没有交易时全为 0。
        func tradeState(at date: String) -> (qty: Double, buy: Double, sell: Double) {
            let index = tradeDays.lastIndex(where: { $0 <= date })
            guard let index else { return (0, 0, 0) }
            return (qtyAfter[index], buyAfter[index], sellAfter[index])
        }

        /// 在某个日期（含）之前的累计分红收入。
        func dividendIncome(at date: String) -> Double {
            dividendDates.indices
                .filter { dividendDates[$0] <= date }
                .reduce(0) { $0 + dividendAmounts[$1] }
        }

        /// 历史价格：取该日期（含）之前最后一个收盘价；更早没有数据时用最早一根向前填充。
        func historyPrice(at date: String) -> Double? {
            guard let first = prices.first else { return nil }
            guard let point = prices.last(where: { $0.date <= date }) else { return first.close }
            return point.close
        }

        /// 展示价格：现价优先（今天的数据点），没有现价时退回历史收盘价。
        func displayPrice(at date: String, useCurrent: Bool) -> Double? {
            if useCurrent, let currentPrice { return currentPrice }
            return historyPrice(at: date)
        }
    }

    private static func makeState(_ input: SecurityAnalysisInput, fx: FxRates?) -> SecurityState {
        let formatter = input.market == "US" ? usDayFormatter : chinaDayFormatter
        var quantity = 0.0
        var buyAmount = 0.0
        var sellAmount = 0.0
        var tradeDays: [String] = []
        var qtyAfter: [Double] = []
        var buyAfter: [Double] = []
        var sellAfter: [Double] = []
        let sortedTrades = input.trades.sorted { $0.tradedAt < $1.tradedAt }
        var tradeDayPairs: [(day: String, side: TradeSide, quantity: Double)] = []
        var dividendDates: [String] = []
        var dividendAmounts: [Double] = []
        for trade in sortedTrades {
            let day = formatter.string(from: Date(timeIntervalSince1970: trade.tradedAt))
            switch trade.side {
            case .buy:
                quantity += trade.quantity
                buyAmount += trade.quantity * trade.price + trade.fee  // 买入手续费计入成本
            case .sell:
                quantity -= trade.quantity
                sellAmount += trade.quantity * trade.price - trade.fee  // 卖出手续费从回款扣除
            case .dividend:
                // 手动录入的分红（净额）计入分红收入，不影响持仓数量
                dividendDates.append(day)
                dividendAmounts.append(trade.price - trade.fee)
            }
            tradeDays.append(day)
            qtyAfter.append(quantity)
            buyAfter.append(buyAmount)
            sellAfter.append(sellAmount)
            if trade.side != .dividend {
                tradeDayPairs.append((day, trade.side, trade.quantity))
            }
        }
        // 分红收入：除息日当天及之后的交易不享受该次分红（与 HoldingProfit.compute 同一约定）
        for event in input.dividends.sorted(by: { $0.date < $1.date }) {
            var held = 0.0
            for trade in tradeDayPairs where trade.day < event.date {
                held += trade.side == .buy ? trade.quantity : -trade.quantity
            }
            guard held > 0 else { continue }
            var amount = event.amount * held
            if event.currency != input.currency.rawValue {
                guard let fx,
                      let eventCurrency = CurrencyCode(rawValue: event.currency),
                      let converted = fx.convert(amount, from: eventCurrency, to: input.currency)
                else { continue }  // 汇率不可用时跳过这笔分红
                amount = converted
            }
            dividendDates.append(event.date)
            dividendAmounts.append(amount)
        }
        // 手动分红和自动分红混在一起，按日期排序后供累计查询
        let ordered = zip(dividendDates, dividendAmounts).sorted { $0.0 < $1.0 }
        return SecurityState(securityId: input.securityId, currency: input.currency,
                             tradeDays: tradeDays, qtyAfter: qtyAfter,
                             buyAfter: buyAfter, sellAfter: sellAfter,
                             dividendDates: ordered.map(\.0),
                             dividendAmounts: ordered.map(\.1), prices: input.prices,
                             currentPrice: input.currentPrice)
    }

    /// 一个标的在一个日期的状态（标的币种）。数量为 0 时不需要价格；有持仓但查不到价格时返回 nil。
    private static func snapshot(_ state: SecurityState, at date: String,
                                 useCurrentPrice: Bool) -> (value: Double, profit: Double, buy: Double)? {
        let (qty, buy, sell) = state.tradeState(at: date)
        var value = 0.0
        if qty > 0 {
            guard let price = state.displayPrice(at: date, useCurrent: useCurrentPrice) else { return nil }
            value = qty * price
        }
        let profit = value + sell - buy + state.dividendIncome(at: date)
        return (value, profit, buy)
    }

    private static func conversion(_ currency: CurrencyCode, to target: CurrencyCode,
                                   fx: FxRates?) -> Double? {
        guard let fx else { return currency == target ? 1 : nil }
        guard let fromRate = fx.rates[currency.rawValue], let toRate = fx.rates[target.rawValue],
              fromRate > 0, toRate > 0 else { return nil }
        return fromRate / toRate
    }

    /// 按给定日期序列汇总一组标的。today 对应的数据点用现价（没有现价退回历史收盘价）。
    /// 价格或汇率缺失的标的不计入该日期；返回缺数据标的的集合（今天缺价的才算）。
    static func snapshots(inputs: [SecurityAnalysisInput], dates: [String], today: String,
                          target: CurrencyCode, fx: FxRates?)
        -> (snapshots: [WealthSnapshot], missingIds: Set<String>) {
        let states = inputs.map { makeState($0, fx: fx) }
        var totals = dates.map { WealthSnapshot(date: $0, value: 0, profit: 0, buyAmount: 0) }
        var missing = Set<String>()
        for (index, date) in dates.enumerated() {
            let isToday = date == today
            for state in states {
                guard let factor = conversion(state.currency, to: target, fx: fx) else {
                    missing.insert(state.securityId)
                    continue
                }
                guard let snap = snapshot(state, at: date, useCurrentPrice: isToday) else {
                    if isToday { missing.insert(state.securityId) }
                    continue
                }
                totals[index].value += snap.value * factor
                totals[index].profit += snap.profit * factor
                totals[index].buyAmount += snap.buy * factor
            }
        }
        return (totals, missing)
    }

    /// 汇总一个时间点的状态（期间收益表的期初/期末用）。
    static func aggregate(inputs: [SecurityAnalysisInput], at date: String, isToday: Bool,
                          target: CurrencyCode, fx: FxRates?)
        -> (value: Double, profit: Double, buyAmount: Double, missingIds: Set<String>) {
        let result = snapshots(inputs: inputs, dates: [date], today: isToday ? date : "",
                               target: target, fx: fx)
        let snapshot = result.snapshots[0]
        return (snapshot.value, snapshot.profit, snapshot.buyAmount, result.missingIds)
    }

    // ------------------------------------------------------------ 日期工具

    /// 今天（中国时区）的日期字符串。
    static func todayString(_ date: Date = Date()) -> String {
        chinaDayFormatter.string(from: date)
    }

    /// 交易时间戳对应的市场当地日期字符串（美股用纽约时间，其余用中国时间）。
    static func dayString(of timestamp: TimeInterval, market: String?) -> String {
        let formatter = market == "US" ? usDayFormatter : chinaDayFormatter
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    /// 一组标的里最早的交易日期（市场当地日期字符串）。没有交易返回 nil。
    static func firstTradeDay(of inputs: [SecurityAnalysisInput]) -> String? {
        var earliest: String?
        for input in inputs {
            guard let trade = input.trades.min(by: { $0.tradedAt < $1.tradedAt }) else { continue }
            let day = dayString(of: trade.tradedAt, market: input.market)
            if earliest.map({ day < $0 }) ?? true { earliest = day }
        }
        return earliest
    }

    /// 折线图的采样日期：从首次交易开始按月/按年的最后一天，最后一个点是今天。
    static func sampleDates(fromDay: String, unit: ChartTimeUnit, today: Date = Date()) -> [String] {
        let todayStr = todayString(today)
        guard let from = parseDay(fromDay) else { return [todayStr] }
        var dates: [String] = []
        switch unit {
        case .month:
            var year = calendar.component(.year, from: from)
            var month = calendar.component(.month, from: from)
            let endYear = calendar.component(.year, from: today)
            let endMonth = calendar.component(.month, from: today)
            while (year, month) <= (endYear, endMonth) {
                // 下月第一天减一天 = 本月最后一天
                guard let nextFirst = calendar.date(from: DateComponents(year: year, month: month + 1, day: 1)),
                      let lastDay = calendar.date(byAdding: .day, value: -1, to: nextFirst) else { break }
                let lastDayString = todayString(lastDay)
                guard lastDayString < todayStr else { break }
                dates.append(lastDayString)
                month += 1
                if month > 12 { month = 1; year += 1 }
            }
        case .year:
            let fromYear = calendar.component(.year, from: from)
            let endYear = calendar.component(.year, from: today)
            for year in fromYear...endYear {
                let lastDay = "\(year)-12-31"
                guard lastDay < todayStr else { break }
                dates.append(lastDay)
            }
        }
        dates.append(todayStr)
        return dates
    }

    /// 期间收益表：各时间段的期初日期。
    static func periodStarts(today: Date = Date(), firstTradeDay: String) -> [ProfitPeriod: String] {
        func shifted(_ component: Calendar.Component, value: Int) -> String {
            let date = calendar.date(byAdding: component, value: -value, to: today) ?? today
            return todayString(date)
        }
        let previousYear = String(calendar.component(.year, from: today) - 1)
        let dayBeforeFirst = parseDay(firstTradeDay)
            .flatMap { calendar.date(byAdding: .day, value: -1, to: $0) }
            .map(todayString) ?? firstTradeDay
        return [
            .m1: shifted(.month, value: 1),
            .m3: shifted(.month, value: 3),
            .m6: shifted(.month, value: 6),
            .y1: shifted(.year, value: 1),
            .ytd: "\(previousYear)-12-31",
            .all: dayBeforeFirst,
        ]
    }

    /// 期间收益表：各时间段的收益和收益率。
    /// 收益率 = 期间收益 ÷（期初市值 + 期间买入），分母为 0 或负时没有收益率。
    static func periodProfits(inputs: [SecurityAnalysisInput], target: CurrencyCode, fx: FxRates?,
                              today: Date = Date())
        -> (rows: [PeriodProfit], missingIds: Set<String>) {
        guard let firstDay = firstTradeDay(of: inputs) else { return ([], []) }
        let starts = periodStarts(today: today, firstTradeDay: firstDay)
        let todayString = todayString(today)
        let now = aggregate(inputs: inputs, at: todayString, isToday: true, target: target, fx: fx)
        var missing = now.missingIds
        let rows = ProfitPeriod.allCases.map { period -> PeriodProfit in
            let start = starts[period]!
            let beginning = aggregate(inputs: inputs, at: start, isToday: false, target: target, fx: fx)
            missing.formUnion(beginning.missingIds)
            let profit = now.profit - beginning.profit
            let base = beginning.value + (now.buyAmount - beginning.buyAmount)
            return PeriodProfit(period: period, profit: profit,
                                rate: base > 0 ? profit / base : nil)
        }
        return (rows, missing)
    }

    private static func parseDay(_ day: String) -> Date? {
        chinaDayFormatter.date(from: day)
    }
}

// ------------------------------------------------------------ 资产分析：全历史标的的累计盈亏

/// 一个交易过的标的的累计盈亏 = 持仓浮动收益 + 卖出兑现收益（摊薄成本法，含持有期分红和手续费）。
struct AssetTotalProfit: Hashable {
    let profit: Double      // 累计收益（标的币种）
    let buyAmount: Double   // 累计买入金额（含买入手续费，累计收益率的分母）
    let quantity: Double    // 当前持仓数量（0 = 已清仓）
    let sellAmount: Double  // 累计卖出净回款（已扣卖出手续费）

    /// 累计收益率 = 累计收益 ÷ 累计买入金额。
    var rate: Double? { buyAmount > 0 ? profit / buyAmount : nil }
}

enum AssetAnalysis {
    /// 计算一个交易过的标的（含已清仓）的累计盈亏。持有中但查不到现价时返回 nil。
    /// 内部用 HoldingProfit.compute 的摊薄成本法：累计收益 = 浮动收益 + 卖出兑现收益（数量可以为 0）。
    static func totalProfit(trades: [TradeRecord], dividendEvents: [DividendEvent],
                            price: Double?, fxRates: FxRates?) -> AssetTotalProfit? {
        guard let latest = trades.max(by: { $0.tradedAt < $1.tradedAt }) else { return nil }
        var quantity = 0.0
        var sellAmount = 0.0
        for trade in trades {
            switch trade.side {
            case .buy:
                quantity += trade.quantity
            case .sell:
                quantity -= trade.quantity
                sellAmount += trade.quantity * trade.price - trade.fee
            case .dividend:
                break  // 手动分红不影响数量，收益在 HoldingProfit.compute 里摊薄
            }
        }
        let holdingQuantity = max(quantity, 0)
        guard holdingQuantity == 0 || price != nil else { return nil }
        let holding = Holding(securityId: latest.securityId, manual: latest.manual,
                              name: latest.name, currency: latest.currency,
                              category: latest.category, quantity: holdingQuantity,
                              costPrice: 0)
        let computed = HoldingProfit.compute(holding: holding, trades: trades,
                                             dividendEvents: dividendEvents,
                                             price: price ?? 0, quote: nil, fxRates: fxRates)
        return AssetTotalProfit(profit: computed.profit + computed.realized,
                                buyAmount: computed.buyTotal,
                                quantity: holdingQuantity, sellAmount: sellAmount)
    }
}
