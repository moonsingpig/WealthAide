import Foundation

/// 交易类型：买入、卖出或手动录入的现金分红。
enum TradeSide: String, Codable, CaseIterable, Identifiable {
    case buy, sell, dividend

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .buy: "买入"
        case .sell: "卖出"
        case .dividend: "分红"
        }
    }
}

/// 标的类别。rawValue 即展示文案，与服务端校验集合一致。
enum AssetCategory: String, Codable, CaseIterable, Identifiable {
    case bondFund = "债券基金"
    case stableStock = "稳健股票"
    case growthStock = "高成长股票"
    case gold = "黄金"
    case privateFund = "私募"
    case cash = "现金"

    var id: String { rawValue }
}

/// 货币种类。rawValue 与服务端和行情数据里的货币代码一致。
enum CurrencyCode: String, Codable, CaseIterable, Identifiable {
    case CNY, USD, HKD

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .CNY: "人民币"
        case .USD: "美元"
        case .HKD: "港币"
        }
    }

    /// 金额前展示用的符号。
    var symbol: String {
        switch self {
        case .CNY: "¥"
        case .USD: "$"
        case .HKD: "HK$"
        }
    }
}

/// 一条买入、卖出或手动分红记录，与服务端 /api/v1/trades 对应。
/// securityId 对线上标的是「市场.代码」（如 SH.600519），对手动录入的标的是用户输入的原始代码。
/// 分红记录（side = dividend）约定：quantity = 0，price = 分红金额，fee = 分红手续费，
/// 币种、类别、manual 跟随持仓标的，不参与持仓数量聚合。
struct TradeRecord: Codable, Identifiable, Hashable {
    let id: String              // 客户端生成的 UUID，整条记录的唯一标识
    var side: TradeSide
    var securityId: String
    var manual: Bool            // true 表示查不到行情的线下标的（如私募），价格由用户手动维护
    var name: String
    var quantity: Double
    var price: Double
    var currency: CurrencyCode
    var fee: Double
    var category: AssetCategory
    var tradedAt: TimeInterval  // 交易时间（Unix 秒）

    /// 代码部分：线上标的去掉市场前缀，手动标的原样返回。
    var code: String {
        securityId.split(separator: ".").last.map(String.init) ?? securityId
    }
}

/// 由交易记录聚合出来的当前持仓。quantity = 累计买入 - 累计卖出；
/// costPrice 是所有买入的加权平均价（不含手续费），卖出不改变成本价。
struct Holding: Identifiable, Hashable {
    let securityId: String
    let manual: Bool
    var name: String
    var currency: CurrencyCode
    var category: AssetCategory
    var quantity: Double
    var costPrice: Double

    var id: String { securityId }
    var code: String {
        securityId.split(separator: ".").last.map(String.init) ?? securityId
    }

    /// 市场部分（SH/SZ/BJ/HK/US/OF）；手动标的没有市场前缀，返回 nil。
    var market: String? {
        manual ? nil : securityId.split(separator: ".").first.map(String.init)
    }

    /// 持仓成本 = 成本价 × 当前持仓数量。
    var cost: Double { costPrice * quantity }

    /// 按一组交易记录聚合出持仓；全部为卖出或数量为 0 时返回 nil。
    static func from(trades: [TradeRecord]) -> Holding? {
        guard let latest = trades.max(by: { $0.tradedAt < $1.tradedAt }) else { return nil }
        var quantity = 0.0
        var buyAmount = 0.0
        var buyQuantity = 0.0
        for trade in trades {
            switch trade.side {
            case .buy:
                quantity += trade.quantity
                buyAmount += trade.quantity * trade.price
                buyQuantity += trade.quantity
            case .sell:
                quantity -= trade.quantity
            case .dividend:
                break  // 手动分红不影响持仓数量和买入均价
            }
        }
        guard quantity > 0 else { return nil }
        return Holding(securityId: latest.securityId,
                       manual: latest.manual,
                       name: latest.name,
                       currency: latest.currency,
                       category: latest.category,
                       quantity: quantity,
                       costPrice: buyQuantity > 0 ? buyAmount / buyQuantity : 0)
    }
}

/// 一次现金分红事件，与服务端 /api/v1/dividends 返回的条目对应。
struct DividendEvent: Decodable, Hashable {
    let date: String    // 除息日 YYYY-MM-DD（市场当地日期）
    let amount: Double  // 每股/每份现金分红（税前）
    let currency: String  // CNY/HKD/USD
}

/// 一条手动标的历史价格记录，与服务端 /api/v1/manual-prices 的条目对应。
/// date 为 yyyy-mm-dd（同一标的同日唯一）；price 自该日期起生效，直到下一条更近的记录。
/// 时间段收益统计按这个序列取值（与 PricePoint 的取价语义一致）；最新记录即当前价。
struct ManualPricePoint: Codable, Hashable {
    let date: String
    let price: Double
}

/// 交易记录修改的校验：把修改后的记录放回去，按时间重放该标的的买卖，不允许超卖。
enum TradeValidation {
    /// 校验用 record 替换 trades 里的同 id 记录后，该标的任何时刻卖出都不超过当时持仓。
    /// 返回 nil 表示合法；返回错误文案表示会超卖（调用方不保存）。分红记录不影响数量，恒为合法。
    static func oversellError(replacing record: TradeRecord, in trades: [TradeRecord]) -> String? {
        // 时间相同时保持原列表里的相对顺序（稳定排序），避免同刻买卖的先后误判
        let substituted = trades.map { $0.id == record.id ? record : $0 }
        let relevant = substituted.filter {
            $0.securityId == record.securityId && $0.side != .dividend
        }
        let ordered = relevant.enumerated()
            .sorted { lhs, rhs in
                lhs.element.tradedAt < rhs.element.tradedAt
                    || (lhs.element.tradedAt == rhs.element.tradedAt && lhs.offset < rhs.offset)
            }
            .map(\.element)
        var quantity = 0.0
        for trade in ordered {
            switch trade.side {
            case .buy:
                quantity += trade.quantity
            case .sell:
                quantity -= trade.quantity
                if quantity < -1e-9 {
                    let time = Date(timeIntervalSince1970: trade.tradedAt)
                        .formatted(.dateTime.month().day().hour().minute())
                    let available = AmountFormat.number(quantity + trade.quantity)
                    let wanted = AmountFormat.number(trade.quantity)
                    return "该修改会导致超卖：\(time) 卖出 \(wanted) 份超过当时持仓 \(available) 份，未保存修改"
                }
            case .dividend:
                break  // 已在上方过滤，这里不会走到
            }
        }
        return nil
    }
}

/// 标的自动分红事件是否生效：该标的有手动录入的分红记录（side = dividend）时，
/// 接口分红数据视为重复（同一笔分红两边都摊薄会算两遍成本），全部忽略。
/// 手动录入是用户确认过的事实，优先级高于接口数据。
func effectiveDividendEvents(autoEvents: [DividendEvent], trades: [TradeRecord]) -> [DividendEvent] {
    trades.contains { $0.side == .dividend } ? [] : autoEvents
}

/// 一笔持仓的盈亏（以持仓币种计价），按摊薄成本法计算：
/// 现金分红视为本金回收、摊低持仓成本；卖出按当时的单位成本结转，剩余持仓单位成本不变；
/// 买入手续费计入成本，卖出手续费从回款中扣除。均不作个税处理（税前）。
struct HoldingProfit: Hashable {
    /// 持仓浮动收益 = 当前市值 − 剩余持仓总成本。
    let profit: Double
    /// 剩余持仓总成本（持仓收益率的分母）：累计买入（含买入手续费）− 持有期分红 − 卖出结转成本。
    let costBasis: Double
    /// 卖出兑现收益：卖出净回款（已扣卖出手续费）− 按当时单位成本结转的成本。
    let realized: Double
    /// 累计买入金额（含买入手续费），资产分析里累计收益率的分母。
    let buyTotal: Double
    /// 当日收益 = (现价 − 昨收) × 持仓数量 + 除息补偿；没有昨收数据时为 nil（手动标的等）。
    let daily: Double?
    /// 昨收市值（持仓币种），当日收益率的分母；没有昨收数据时为 nil。
    let prevValue: Double?

    /// 持仓收益率 = 持仓浮动收益 / 剩余持仓总成本。
    var rate: Double? { costBasis > 0 ? profit / costBasis : nil }

    /// 摊薄后的每股成本（分红和费用已摊入）。
    func unitCost(quantity: Double) -> Double? {
        quantity > 0 ? costBasis / quantity : nil
    }

    /// 当日收益率 = 当日收益 / 昨收市值。
    var dailyRate: Double? {
        guard let daily, let prevValue, prevValue > 0 else { return nil }
        return daily / prevValue
    }

    /// 除息日比较用的日期格式化：分红事件里的日期是市场当地日期，
    /// 交易时间要换算到同一时区再比较（美股用纽约时间，其余用中国时间）。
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

    /// 由交易记录、分红事件、现价和昨收算出持仓盈亏的纯计算（便于单测）。
    /// - trades: 该标的的全部交易记录；dividendEvents: 该标的的分红事件；
    /// - price: 现价（线上标的用行情价，手动标的用手动价）；quote: 线上标的的报价（算当日收益用）。
    static func compute(holding: Holding, trades: [TradeRecord], dividendEvents: [DividendEvent],
                        price: Double, quote: Quote?, fxRates: FxRates?) -> HoldingProfit {
        let formatter = holding.market == "US" ? Self.usDayFormatter : Self.chinaDayFormatter

        // 交易和分红按市场当地日期交织成事件流。同一天的分红在该日交易之前生效：
        // 除息日当天的交易不享受本次分红（当天买入无权、当天卖出仍享受），
        // 且当天的卖出按分红摊薄后的单位成本结转。
        struct DayEvents {
            var trades: [TradeRecord] = []
            var dividends: [DividendEvent] = []
        }
        var days: [String] = []
        var eventsByDay: [String: DayEvents] = [:]
        for trade in trades {
            let day = formatter.string(from: Date(timeIntervalSince1970: trade.tradedAt))
            if eventsByDay[day] == nil { eventsByDay[day] = DayEvents(); days.append(day) }
            eventsByDay[day]!.trades.append(trade)
        }
        for event in dividendEvents {
            if eventsByDay[event.date] == nil { eventsByDay[event.date] = DayEvents(); days.append(event.date) }
            eventsByDay[event.date]!.dividends.append(event)
        }
        days.sort()

        var quantity = 0.0  // 当前持仓数量
        var cost = 0.0      // 剩余持仓总成本
        var realized = 0.0  // 卖出兑现收益累计
        var buyTotal = 0.0  // 累计买入金额（含买入手续费）
        for day in days {
            let events = eventsByDay[day]!
            // 分红先摊薄成本：按当天交易发生前持有的数量计算，币种不同时按汇率折算成持仓币种
            for event in events.dividends where quantity > 0 {
                var amount = event.amount * quantity
                if event.currency != holding.currency.rawValue {
                    guard let fxRates,
                          let eventCurrency = CurrencyCode(rawValue: event.currency),
                          let converted = fxRates.convert(amount, from: eventCurrency, to: holding.currency)
                    else { continue }  // 汇率不可用时跳过这笔分红
                    amount = converted
                }
                cost -= amount
            }
            let dayTrades = events.trades.sorted(by: { $0.tradedAt < $1.tradedAt })
            // 手动录入的分红与自动分红事件同序：当天交易之前摊薄成本（手续费从分红中扣除）
            for trade in dayTrades where trade.side == .dividend {
                cost -= trade.price - trade.fee
            }
            for trade in dayTrades where trade.side != .dividend {
                switch trade.side {
                case .buy:
                    // 买入手续费计入成本，抬高每股成本
                    quantity += trade.quantity
                    cost += trade.quantity * trade.price + trade.fee
                    buyTotal += trade.quantity * trade.price + trade.fee
                case .sell:
                    // 按当前单位成本结转，卖出手续费从回款扣除；清仓时把剩余成本全部结转
                    let carry = trade.quantity >= quantity ? cost : cost / quantity * trade.quantity
                    realized += trade.quantity * trade.price - trade.fee - carry
                    quantity -= trade.quantity
                    cost -= carry
                case .dividend:
                    break  // 已在上方处理
                }
            }
        }

        let profit = holding.quantity * price - cost
        var daily: Double?
        var prevValue: Double?
        if let quote, let prevClose = quote.prevClose {
            prevValue = prevClose * holding.quantity
            if let current = quote.price {
                // 除息补偿：港股/美股/场外基金的昨收没有扣掉分红，除息当天补上每股分红
                daily = (current - prevClose + (quote.exDividend ?? 0)) * holding.quantity
            }
        }
        return HoldingProfit(profit: profit, costBasis: cost, realized: realized, buyTotal: buyTotal,
                             daily: daily, prevValue: prevValue)
    }
}

/// 服务端 /api/v1/fx 返回的汇率：1 单位外币值多少人民币。
struct FxRates: Decodable {
    let base: String
    let rates: [String: Double]
    let time: Int?
    let source: String?

    /// 把 amount（currency 计价）折算成 target 币种。
    func convert(_ amount: Double, from currency: CurrencyCode, to target: CurrencyCode) -> Double? {
        guard let fromRate = rates[currency.rawValue], let toRate = rates[target.rawValue],
              fromRate > 0, toRate > 0 else { return nil }
        return amount * fromRate / toRate
    }
}
