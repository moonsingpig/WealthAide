import Foundation

/// 搜索到的候选标的，与服务端 /api/v1/search 返回的 item 对应。
struct SearchItem: Decodable, Identifiable, Hashable {
    let id: String          // 市场.代码，如 SH.600519
    let code: String
    let name: String
    let market: String      // SH/SZ/BJ/HK/US/OF
    let kind: String        // stock/exchangeFund/fund
    let typeName: String    // 沪A、深A、港股、美股、场外基金等
    let currency: String
}

/// 一个标的的最新报价，与服务端 /api/v1/quote 返回的 quote 对应。
/// 股票是盘中实时价（priceType=realtime），场外基金是净值（priceType=nav）。
struct Quote: Decodable, Identifiable {
    let id: String
    let code: String
    let name: String
    let market: String
    let currency: String
    let priceType: String?
    let price: Double?
    let prevClose: Double?
    /// 报价当天除息、而且昨收没有扣掉分红时的每股分红（A 股昨收已除息，始终为 nil）。
    let exDividend: Double?
    let change: Double?
    let changePercent: Double?
    let open: Double?
    let high: Double?
    let low: Double?
    let time: Int?          // 行情时间（Unix 秒），股票有
    let date: String?       // 净值日期，场外基金有
    let accNav: Double?     // 累计净值
    let yieldPer10k: Double?
    let sevenDayYield: Double?
    let source: String?
}

/// 服务端错误返回 {"error": {"code", "message"}}。
struct APIError: Decodable, Error, LocalizedError {
    let code: String
    let message: String

    var errorDescription: String? { message }
}
