import AuthenticationServices
import Foundation
import UIKit

/// 登录状态机：App 启动总是进登录选择页（signedOut），由用户选择登录方式。
@MainActor
final class AuthViewModel: ObservableObject {
    enum State {
        case signedOut
        case signedIn(SessionCredential)
    }

    @Published private(set) var state: State = .signedOut
    @Published var isLoggingIn = false
    @Published var loginError: String?

    private let authService = AuthService.shared
    private let appleCoordinator = AppleSignInCoordinator()
    /// App 启动时在后台校验上次 Apple 登录的会话（只校验，不自动进入）。
    private var prepareTask: Task<Void, Never>?

    init() {
        // 服务端判定会话失效时（比如换设备后旧 token 被删），退回登录页
        authService.onSessionInvalid = { [weak self] in
            Task { @MainActor in
                self?.loginError = "登录已过期，请重新登录"
                self?.state = .signedOut
            }
        }
        prepareTask = Task { await authService.restoreAppleSession() }
    }

    var signedInCredential: SessionCredential? {
        if case .signedIn(let credential) = state { return credential }
        return nil
    }

    /// 用户点击 Apple 登录：上次登录的会话没过期也没退出时直接进入，否则重新授权。
    func signInWithApple() async {
        isLoggingIn = true
        loginError = nil
        defer { isLoggingIn = false }

        await prepareTask?.value
        if let stored = authService.appleCredential {
            authService.activate(stored)
            state = .signedIn(stored)
            return
        }

        let result = await appleCoordinator.request()
        await handleAppleSignIn(result: result)
    }

    /// 处理 Sign in with Apple 授权结果，成功则换取服务端会话 token。
    private func handleAppleSignIn(result: Result<ASAuthorization, Error>) async {
        let credential: ASAuthorizationAppleIDCredential
        let identityToken: String
        switch result {
        case .success(let authorization):
            guard let appleCredential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let identityTokenData = appleCredential.identityToken,
                  let token = String(data: identityTokenData, encoding: .utf8) else {
                loginError = "获取 Apple 登录凭证失败"
                return
            }
            credential = appleCredential
            identityToken = token
        case .failure(let error):
            // 用户主动取消不算错误，不提示
            if (error as? ASAuthorizationError)?.code == .canceled { return }
            loginError = "Apple 登录失败：\(error.localizedDescription)"
            return
        }

        // 完整姓名只在首次授权时返回
        let name = [credential.fullName?.givenName, credential.fullName?.familyName]
            .compactMap { $0 }.joined()

        do {
            let session = try await authService.signInWithApple(
                identityToken: identityToken,
                name: name.isEmpty ? nil : name)
            state = .signedIn(session)
        } catch {
            loginError = error.localizedDescription
        }
    }

    /// demo 登录：无密码，凭证只在内存，不影响已存的 Apple 会话。
    func signInDemo() {
        state = .signedIn(authService.signInDemo())
    }

    /// 退出登录：Apple 会话作废并删除本地存储；demo 只清内存。回到登录选择页。
    func signOut() async {
        await authService.signOut()
        state = .signedOut
    }
}

/// 程序化调起 Sign in with Apple 授权面板（不依赖原生按钮样式，便于先做会话检查）。
@MainActor
final class AppleSignInCoordinator: NSObject {
    private var continuation: CheckedContinuation<Result<ASAuthorization, Error>, Never>?
    private var controller: ASAuthorizationController?

    /// 调起授权面板，返回授权结果。用户取消时返回 .canceled 错误。
    func request() async -> Result<ASAuthorization, Error> {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let provider = ASAuthorizationAppleIDProvider()
            let request = provider.createRequest()
            request.requestedScopes = [.fullName]
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            controller.performRequests()
        }
    }
}

extension AppleSignInCoordinator: ASAuthorizationControllerDelegate {
    nonisolated func authorizationController(controller: ASAuthorizationController,
                                             didCompleteWithAuthorization authorization: ASAuthorization) {
        Task { @MainActor in
            continuation?.resume(returning: .success(authorization))
            continuation = nil
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController,
                                             didCompleteWithError error: Error) {
        Task { @MainActor in
            continuation?.resume(returning: .failure(error))
            continuation = nil
        }
    }
}

extension AppleSignInCoordinator: ASAuthorizationControllerPresentationContextProviding {
    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) {
                return keyWindow
            }
            if let first = windowScene.windows.first { return first }
        }
        return UIWindow()
    }
}
