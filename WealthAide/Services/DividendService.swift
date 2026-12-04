import Foundation

/// 分红接口：查询持仓标的历史现金分红事件（除息日、每股金额），用于收益计算。
final class DividendService {
    static let shared = DividendService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct DividendsResponse: Decodable {
        let dividends: [String: [DividendEvent]]
    }

    /// 一次查询多个标的的分红事件，返回 {标的 id: [事件]}，没有分红的标的不在结果里。
    func fetchDividends(ids: [String]) async throws -> [String: [DividendEvent]] {
        var components = URLComponents(url: Config.apiBaseURL.appendingPathComponent("api/v1/dividends"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "ids", value: ids.joined(separator: ","))]
        var request = URLRequest(url: components.url!)
        request.setValue(AuthService.shared.currentToken, forHTTPHeaderField: "X-API-Key")
        request.timeoutInterval = 15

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
        return try decoder.decode(DividendsResponse.self, from: data).dividends
    }
}
