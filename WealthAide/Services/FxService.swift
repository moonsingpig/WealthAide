import Foundation

/// 汇率接口：查询最新汇率，用于持仓总价值的货币折算。
final class FxService {
    static let shared = FxService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    /// 查询最新汇率（人民币为基准，含 USD、HKD）。
    func fetchRates() async throws -> FxRates {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/fx")
        var request = URLRequest(url: url)
        request.setValue(AuthService.shared.currentToken, forHTTPHeaderField: "X-API-Key")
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
        return try decoder.decode(FxRates.self, from: data)
    }
}
