import Foundation

/// 历史价格接口：查询一个标的的历史收盘价（日线约 19 个月，月线最长约 30 年）。
final class HistoryService {
    static let shared = HistoryService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct HistoryResponse: Decodable {
        let points: [PricePoint]
    }

    /// 查询一个标的的历史收盘价，升序。场外货币基金返回空数组（每份恒为 1 元）。
    func fetchHistory(id: String, granularity: String) async throws -> [PricePoint] {
        var components = URLComponents(url: Config.apiBaseURL.appendingPathComponent("api/v1/history"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: id),
                                 URLQueryItem(name: "granularity", value: granularity)]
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
        return try decoder.decode(HistoryResponse.self, from: data).points
    }
}
