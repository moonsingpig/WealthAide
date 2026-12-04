import SwiftUI

struct NewsView: View {
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    AccountLinkButton()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                Spacer()
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

#Preview {
    NewsView()
        .environmentObject(AuthViewModel())
}
