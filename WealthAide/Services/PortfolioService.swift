import Foundation

/// 投资组合的云端同步接口。云端按账号存储，实现多终端同步。
final class PortfolioService {
    static let shared = PortfolioService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct PortfoliosResponse: Decodable {
        let items: [Portfolio]
    }

    /// PUT 请求体，与服务端约定的 {"items": [...]} 一致。
    private struct SaveRequest: Encodable {
        let items: [Portfolio]
    }

    /// 拉取当前账号的全部投资组合（按手动调整过的顺序返回）。
    func fetchPortfolios() async throws -> [Portfolio] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/portfolios")
        let response: PortfoliosResponse = try await send(.GET, url)
        return response.items
    }

    /// 整体替换当前账号的投资组合（新增、删除、修改都走这里）。
    func savePortfolios(_ items: [Portfolio]) async throws -> [Portfolio] {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/portfolios")
        let body = try JSONEncoder().encode(SaveRequest(items: items))
        let response: PortfoliosResponse = try await send(.PUT, url, body: body)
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
