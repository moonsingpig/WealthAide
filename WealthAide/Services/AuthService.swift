import Foundation

/// 登录账号信息。
struct Account: Equatable {
    let id: String
    let name: String
    let isDemo: Bool
}

/// 登录凭证：token + 账号 + 有效期（demo 账号无有效期）。
struct SessionCredential: Equatable {
    let token: String
    let account: Account
    let expiresAt: Date?
}

/// 登录与凭证管理：
/// - Apple 登录：把 Apple 签发的 identity token 发给服务端换会话 token。
///   会话凭证持久化在 Keychain；下次启动时校验有效就保留，用户点击 Apple 登录
///   直接进入，无需重新授权；退出登录或会话过期则删除，下次需要重新授权。
/// - demo 登录：使用内置演示口令，凭证只保存在内存，不持久化，
///   也不覆盖已存的 Apple 会话凭证。
/// - 凭证有效期一个月，每次请求服务端都会滑动续期。
final class AuthService {
    static let shared = AuthService()

    private let session = URLSession.shared
    private let decoder = JSONDecoder()
    private let keychain = KeychainStore(service: "com.wealthaide.WealthAide.session")

    /// 当前生效的会话凭证（Apple 或 demo）。nil 表示未登录。
    private(set) var credential: SessionCredential?

    /// 已持久化的 Apple 会话凭证，与当前生效凭证独立保存。
    /// demo 登录不会覆盖它，下次启动仍可凭它直接进入。
    private(set) var appleCredential: SessionCredential?

    /// 服务端判定 token 失效（401）时回调，由 AuthViewModel 设置为退回登录页。
    var onSessionInvalid: (() -> Void)?

    // ------------------------------------------------------------ 登录

    private struct AppleLoginRequest: Encodable {
        let identityToken: String
        let name: String?
    }

    private struct AppleLoginResponse: Decodable {
        let token: String
        let expiresAt: TimeInterval
        let account: AccountPayload
    }

    private struct AccountPayload: Decodable {
        let id: String
        let name: String?
    }

    private struct ErrorEnvelope: Decodable {
        let error: APIError
    }

    private struct MeResponse: Decodable {
        let account: AccountPayload
        let expiresAt: TimeInterval?
    }

    /// 用 Apple 的 identity token 换服务端会话 token，持久化到 Keychain 并设为当前会话。
    func signInWithApple(identityToken: String, name: String?) async throws -> SessionCredential {
        let url = Config.apiBaseURL.appendingPathComponent("api/v1/auth/apple")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(AppleLoginRequest(identityToken: identityToken, name: name))
        request.timeoutInterval = 15

        let (data, urlResponse) = try await session.data(for: request)
        guard let httpResponse = urlResponse as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let envelope = try? decoder.decode(ErrorEnvelope.self, from: data)
            throw APIError(code: "login_failed", message: envelope?.error.message ?? "登录失败，请稍后再试")
        }
        let response = try decoder.decode(AppleLoginResponse.self, from: data)
        let credential = SessionCredential(
            token: response.token,
            account: Account(id: response.account.id,
                             name: response.account.name ?? "Apple 用户",
                             isDemo: false),
            expiresAt: Date(timeIntervalSince1970: response.expiresAt))
        appleCredential = credential
        keychainSave(credential)
        self.credential = credential
        return credential
    }

    /// demo 登录：无密码，凭证只在内存，不影响已存的 Apple 会话。
    func signInDemo() -> SessionCredential {
        let credential = SessionCredential(
            token: Config.demoToken,
            account: Account(id: "demo", name: "演示账号", isDemo: true),
            expiresAt: nil)
        self.credential = credential
        return credential
    }

    /// 把一个已校验的凭证设为当前会话（比如启动时恢复出来的 Apple 会话）。
    func activate(_ credential: SessionCredential) {
        self.credential = credential
    }

    /// 退出登录：Apple 会话通知服务端作废并删除本地存储；demo 只清内存。
    func signOut() async {
        if let credential, !credential.account.isDemo {
            var request = URLRequest(url: Config.apiBaseURL.appendingPathComponent("api/v1/auth/logout"))
            request.httpMethod = "POST"
            request.setValue(credential.token, forHTTPHeaderField: "X-API-Key")
            request.timeoutInterval = 10
            _ = try? await session.data(for: request)
            clearAppleCredential()
        }
        credential = nil
    }

    // ------------------------------------------------------------ Apple 会话恢复与续期

    /// App 启动时恢复并校验上次 Apple 登录的会话（只校验，不进入 App）。
    /// 本地过期直接清除；服务端确认失效也清除；网络异常时信任本地有效期。
    /// 校验通过则存入 appleCredential，返回它，否则返回 nil。
    @discardableResult
    func restoreAppleSession() async -> SessionCredential? {
        guard let credential = keychainRestore() else { return nil }
        if let expiresAt = credential.expiresAt, expiresAt < Date() {
            clearAppleCredential()
            return nil
        }
        do {
            let refreshed = try await refreshExpiry(credential)
            appleCredential = refreshed
            return refreshed
        } catch is APIError {
            clearAppleCredential()
            return nil
        } catch {
            // 网络异常时先信任本地凭证，有效期本地已校验
            appleCredential = credential
            return credential
        }
    }

    /// 每次请求后调用：按服务端返回的新有效期更新当前 Apple 会话（滑动续期）。
    func updateExpiry(_ expiresAt: Date) {
        guard let credential, !credential.account.isDemo else { return }
        let updated = SessionCredential(token: credential.token, account: credential.account,
                                        expiresAt: expiresAt)
        self.credential = updated
        appleCredential = updated
        keychainSave(updated)
    }

    /// 向服务端校验并滑动续期一个 Apple 会话，返回更新后的凭证；会话失效抛 APIError。
    private func refreshExpiry(_ credential: SessionCredential) async throws -> SessionCredential {
        var request = URLRequest(url: Config.apiBaseURL.appendingPathComponent("api/v1/auth/me"))
        request.setValue(credential.token, forHTTPHeaderField: "X-API-Key")
        request.timeoutInterval = 10
        let (data, urlResponse) = try await session.data(for: request)
        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard httpResponse.statusCode == 200 else {
            throw APIError(code: "unauthorized", message: "登录已过期")
        }
        let response = try decoder.decode(MeResponse.self, from: data)
        guard let expiresAt = response.expiresAt else { return credential }
        let updated = SessionCredential(token: credential.token, account: credential.account,
                                        expiresAt: Date(timeIntervalSince1970: expiresAt))
        keychainSave(updated)
        return updated
    }

    // ------------------------------------------------------------ 请求辅助

    /// 当前请求的访问口令（会话 token 或演示口令）。
    var currentToken: String? { credential?.token }

    /// 请求返回 401：会话在服务端已失效，清空并退回登录页。
    func handleUnauthorized() {
        if let credential, !credential.account.isDemo {
            clearAppleCredential()
        }
        credential = nil
        onSessionInvalid?()
    }

    // ------------------------------------------------------------ Keychain

    private func clearAppleCredential() {
        appleCredential = nil
        keychain.deleteAll()
    }

    private func keychainSave(_ credential: SessionCredential) {
        keychain.set(credential.token, forKey: "token")
        keychain.set(credential.account.id, forKey: "accountId")
        keychain.set(credential.account.name, forKey: "accountName")
        keychain.delete("isDemo")  // 旧版本可能写入过 demo 标记，清掉
        if let expiresAt = credential.expiresAt {
            keychain.set(String(expiresAt.timeIntervalSince1970), forKey: "expiresAt")
        } else {
            keychain.delete("expiresAt")
        }
    }

    private func keychainRestore() -> SessionCredential? {
        guard let token = keychain.get("token"),
              let accountId = keychain.get("accountId"),
              let accountName = keychain.get("accountName") else { return nil }
        // 旧版本可能把 demo 凭证写进了 Keychain，直接清掉
        if keychain.get("isDemo") == "1" {
            keychain.deleteAll()
            return nil
        }
        let expiresAt = keychain.get("expiresAt").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
        return SessionCredential(token: token,
                                 account: Account(id: accountId, name: accountName, isDemo: false),
                                 expiresAt: expiresAt)
    }
}

/// 极简 Keychain 封装，按 service + key 存取字符串。
private final class KeychainStore {
    private let service: String

    init(service: String) {
        self.service = service
    }

    func set(_ value: String, forKey key: String) {
        delete(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }

    func deleteAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
