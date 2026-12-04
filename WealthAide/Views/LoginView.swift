import AuthenticationServices
import SwiftUI

/// 登录页：每次启动 App 都显示，提供 Apple 授权登录和 demo 账号两种方式。
/// Apple 登录在上次会话未过期、未退出时直接进入，否则重新授权。
struct LoginView: View {
    @EnvironmentObject private var authViewModel: AuthViewModel

    var body: some View {
        VStack(spacing: 32) {
            Spacer()

            Image(systemName: "chart.line.uptrend.xyaxis.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.tint)
            Text("WealthAide")
                .font(.largeTitle.bold())
            Text("登录后可同步你的投资数据")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Spacer()

            VStack(spacing: 16) {
                Button {
                    Task { await authViewModel.signInWithApple() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "applelogo")
                        Text("通过 Apple 登录")
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(.black, in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(authViewModel.isLoggingIn)

                Button {
                    authViewModel.signInDemo()
                } label: {
                    Text("使用演示账号")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)
                .cornerRadius(10)
                .disabled(authViewModel.isLoggingIn)

                if let error = authViewModel.loginError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Text("Apple 登录有效期一个月，期间登录过会自动续期；\n演示账号无需密码，数据为所有用户共享。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 48)
        }
        .overlay {
            if authViewModel.isLoggingIn {
                ProgressView()
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

#Preview {
    LoginView()
        .environmentObject(AuthViewModel())
}
