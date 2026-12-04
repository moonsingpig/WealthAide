import Foundation

/// 关注列表里的一个标的。id 形如 SH.600519、OF.110022，与服务端 /api/v1/watchlist 对应。
struct WatchlistItem: Codable, Identifiable, Hashable {
    let id: String          // 市场.代码
    var name: String
    var typeName: String    // 沪A、港股、场外基金等展示标签

    /// id 前缀即市场（SH/SZ/BJ/HK/US/OF）。
    var market: String {
        String(id.prefix(while: { $0 != "." }))
    }

    var code: String {
        String(id.split(separator: ".").last ?? "")
    }

    /// 按地区归组：A 股（含沪深北和场外基金）、港股、美股。
    var region: WatchlistRegion {
        switch market {
        case "HK": return .hk
        case "US": return .us
        default: return .aShare
        }
    }

    /// 由搜索结果构造，typeName 直接沿用搜索结果里的分类。
    init(id: String, name: String, typeName: String) {
        self.id = id
        self.name = name
        self.typeName = typeName
    }

    init(searchItem: SearchItem) {
        self.init(id: searchItem.id, name: searchItem.name, typeName: searchItem.typeName)
    }

    /// 只有报价信息时按市场推断一个展示标签。
    static func typeName(forMarket market: String) -> String {
        switch market {
        case "SH": return "沪A"
        case "SZ": return "深A"
        case "BJ": return "京A"
        case "HK": return "港股"
        case "US": return "美股"
        case "OF": return "场外基金"
        default: return market
        }
    }
}

/// 关注列表的地区筛选。A 股含 SH/SZ/BJ/OF（大陆市场）。
enum WatchlistRegion: String, CaseIterable, Identifiable {
    case all = "全部"
    case aShare = "A股"
    case hk = "港股"
    case us = "美股"

    var id: String { rawValue }
}

/// 服务端关注列表接口的响应。
struct WatchlistResponse: Decodable {
    let items: [WatchlistItem]
}
