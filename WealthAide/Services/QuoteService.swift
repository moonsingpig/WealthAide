import Foundation

/// 访问云服务器上的 WealthAide 行情服务。App 不直接请求公共行情接口。
final class QuoteService {
    static let shared = QuoteService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct SearchResponse: Decodable {
        let items: [SearchItem]
    }

    private struct QuoteResponse: Decodable {
        let quote: Quote
    }

    private struct QuotesResponse: Decodable {
        let quotes: [String: Quote]
    }

    /// 按代码或名称搜索候选标的。
    func search(query: String) async throws -> [SearchItem] {
        var components = URLComponents(url: Config.apiBaseURL.appendingPathComponent("api/v1/search"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let response: SearchResponse = try await get(components.url!)
        return response.items
    }

    /// 查询一个标的的最新报价，id 形如 SH.600519、OF.110022。
    func quote(id: String) async throws -> Quote {
        var components = URLComponents(url: Config.apiBaseURL.appendingPathComponent("api/v1/quote"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: id)]
        let response: QuoteResponse = try await get(components.url!)
        return response.quote
    }

    /// 一次查询多个标的的最新报价，返回 {标的 id: 报价}，取不到的标的不在结果里。
    func quotes(ids: [String]) async throws -> [String: Quote] {
        var components = URLComponents(url: Config.apiBaseURL.appendingPathComponent("api/v1/quotes"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "ids", value: ids.joined(separator: ","))]
        let response: QuotesResponse = try await get(components.url!)
        return response.quotes
    }

    private func get<Response: Decodable>(_ url: URL) async throws -> Response {
        var request = URLRequest(url: url)
        request.setValue(AuthService.shared.currentToken, forHTTPHeaderField: "X-API-Key")
        request.timeoutInterval = 10

        let (data, urlResponse) = try await session.data(for: request)
        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                // 会话在服务端已失效（过期或被登出），退回登录页
                AuthService.shared.handleUnauthorized()
            }
            if let envelope = try? decoder.decode(ErrorEnvelope.self, from: data) {
                throw envelope.error
            }
            throw URLError(URLError.Code(rawValue: httpResponse.statusCode))
        }
        // 会话 token 滑动续期：服务端每次响应都带回新的有效期
        if let expiresHeader = httpResponse.value(forHTTPHeaderField: "X-Token-Expires"),
           let expiresAt = TimeInterval(expiresHeader) {
            AuthService.shared.updateExpiry(Date(timeIntervalSince1970: expiresAt))
        }
        return try decoder.decode(Response.self, from: data)
    }
}
