import SwiftUI

/// 账号页：显示当前登录账号、有效期，提供退出登录。
/// 不再单独占一个底 tab，由行情 tab 的账号入口进入。
struct AccountView: View {
    @EnvironmentObject private var authViewModel: AuthViewModel
    @State private var showSignOutConfirm = false

    private var credential: SessionCredential? {
        authViewModel.signedInCredential
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    Image(systemName: credential?.account.isDemo == true
                          ? "play.circle.fill" : "person.crop.circle.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(credential?.account.name ?? "")
                            .font(.headline)
                        Text(credential?.account.isDemo == true ? "演示账号" : "Apple 账号")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            if let credential {
                Section("登录状态") {
                    if credential.account.isDemo {
                        LabeledContent("有效期", value: "长期有效")
                    } else if let expiresAt = credential.expiresAt {
                        LabeledContent("有效期至",
                                       value: expiresAt.formatted(date: .numeric, time: .omitted))
                        Text("一个月内登录过会自动续期一个月")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button("退出登录", role: .destructive) {
                    showSignOutConfirm = true
                }
            }
        }
        .navigationTitle("账号")
        .confirmationDialog("确定退出登录吗？", isPresented: $showSignOutConfirm, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                Task { await authViewModel.signOut() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后下次进入需要重新选择登录方式")
        }
    }
}

#Preview {
    NavigationStack {
        AccountView()
            .environmentObject(AuthViewModel())
    }
}
