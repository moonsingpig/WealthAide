import Foundation

/// 交易记录的云端同步接口。云端按账号存储，实现多终端同步。
final class TradeService {
    static let shared = TradeService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct TradesResponse: Decodable {
        let items: [TradeRecord]
    }

    /// PUT 请求体，与服务端约定的 {"items": [...]} 一致。
    private struct SaveRequest: Encodable {
        let items: [TradeRecord]
    }

    /// 持仓排序的响应/请求体：有序的标的 id 列表。
    private struct HoldingOrderEnvelope: Codable {
        let items: [String]
    }

    /// 手动标的价格记录的云端传输格式：扁平条目，客户端按标的组装/拆组。
    private struct ManualPriceItem: Codable {
        let securityId: String
        let date: String
        let price: Double
    }

    private struct ManualPricesEnvelope: Codable {
        let items: [ManualPriceItem]
    }

    /// 拉取当前账号的全部交易记录（服务端按时间从近到远返回）。
    func fetchTrades() async throws -> [TradeRecord] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/trades")
        let response: TradesResponse = try await send(.GET, url)
        return response.items
    }

    /// 整体替换当前账号的交易记录（新增、删除、修改都走这里）。
    func saveTrades(_ items: [TradeRecord]) async throws -> [TradeRecord] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/trades")
        let body = try JSONEncoder().encode(SaveRequest(items: items))
        let response: TradesResponse = try await send(.PUT, url, body: body)
        return response.items
    }

    /// 拉取当前账号的手动标的价格记录（按标的分组，组内按日期升序）。
    func fetchManualPrices() async throws -> [String: [ManualPricePoint]] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/manual-prices")
        let response: ManualPricesEnvelope = try await send(.GET, url)
        return Self.groupManualPrices(response.items)
    }

    /// 整体替换当前账号的手动标的价格记录（新增、删除都走这里）。
    func saveManualPrices(_ history: [String: [ManualPricePoint]]) async throws -> [String: [ManualPricePoint]] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/manual-prices")
        let items = history.flatMap { securityId, records in
            records.map { ManualPriceItem(securityId: securityId, date: $0.date, price: $0.price) }
        }
        let body = try JSONEncoder().encode(ManualPricesEnvelope(items: items))
        let response: ManualPricesEnvelope = try await send(.PUT, url, body: body)
        return Self.groupManualPrices(response.items)
    }

    /// 把扁平的价格记录按标的分组，组内按日期升序排序。
    private static func groupManualPrices(_ items: [ManualPriceItem]) -> [String: [ManualPricePoint]] {
        var history: [String: [ManualPricePoint]] = [:]
        for item in items {
            history[item.securityId, default: []]
                .append(ManualPricePoint(date: item.date, price: item.price))
        }
        return history.mapValues { $0.sorted { $0.date < $1.date } }
    }

    /// 拉取当前账号的持仓排序（用户手动调整过的标的顺序）。
    func fetchHoldingOrder() async throws -> [String] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/holding-order")
        let response: HoldingOrderEnvelope = try await send(.GET, url)
        return response.items
    }

    /// 整体替换当前账号的持仓排序。
    func saveHoldingOrder(_ items: [String]) async throws -> [String] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/holding-order")
        let body = try JSONEncoder().encode(HoldingOrderEnvelope(items: items))
        let response: HoldingOrderEnvelope = try await send(.PUT, url, body: body)
        return response.items
    }

    private enum Method: String {
        case GET, PUT
    }

    private func send<Response: Decodable>(_ method: Method, _ url: URL, body: Data? = nil) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.setValue(AuthService.shared.currentToken, forHTTPHeaderField: "X-API-Key")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        request.timeoutInterval = 10

        let (data, urlResponse) = try await session.data(for: request)
        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                AuthService.shared.handleUnauthorized()
            }
            if let envelope = try? decoder.decode(ErrorEnvelope.self, from: data) {
                throw envelope.error
            }
            throw URLError(URLError.Code(rawValue: httpResponse.statusCode))
        }
        if let expiresHeader = httpResponse.value(forHTTPHeaderField: "X-Token-Expires"),
           let expiresAt = TimeInterval(expiresHeader) {
            AuthService.shared.updateExpiry(Date(timeIntervalSince1970: expiresAt))
        }
        return try decoder.decode(Response.self, from: data)
    }
}
