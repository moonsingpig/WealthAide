import SwiftUI

/// 持仓统计的地区筛选：按计价币种划分（A 股 = 全部人民币计价资产，含场外基金和手动标的）。
enum HoldingRegion: String, CaseIterable, Identifiable {
    case all = "全部"
    case cny = "A股"
    case hkd = "港股"
    case usd = "美股"

    var id: String { rawValue }

    /// 该地区对应的计价币种；「全部」为 nil。
    var currency: CurrencyCode? {
        switch self {
        case .all: return nil
        case .cny: return .CNY
        case .hkd: return .HKD
        case .usd: return .USD
        }
    }

    func contains(_ holding: Holding) -> Bool {
        currency.map { $0 == holding.currency } ?? true
    }
}

/// 顶部右侧的账号入口：显示当前登录账号名称，点击进入账号页。各 tab 通用。
struct AccountLinkButton: View {
    @EnvironmentObject private var authViewModel: AuthViewModel

    private var accountName: String {
        authViewModel.signedInCredential?.account.name ?? ""
    }

    private var isDemoAccount: Bool {
        authViewModel.signedInCredential?.account.isDemo == true
    }

    var body: some View {
        NavigationLink {
            AccountView()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isDemoAccount ? "play.circle.fill" : "person.crop.circle.fill")
                    .font(.title3)
                Text(accountName)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 110)
        }
        .foregroundStyle(.primary)
    }
}

/// 筛选 chips（胶囊按钮），选中高亮。
struct FilterChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(isSelected ? .white : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.15),
                            in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 数字展示格式：整数部分按千分位分节（每 3 位一个逗号），如 123,456,789.12。
enum AmountFormat {
    /// 金额：固定两位小数 + 3 位分节。
    static func amount(_ value: Double) -> String {
        grouped(String(format: "%.2f", value))
    }

    /// 带正负号的金额（收益用）：+1,234.67 / -1,234.67。
    static func signed(_ value: Double) -> String {
        grouped(String(format: "%+.2f", value))
    }

    /// 份额或价格：整数原样，小数最多 4 位并去掉末尾的 0；整数部分 3 位分节。
    static func number(_ value: Double) -> String {
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            return grouped(String(format: "%.0f", value))
        }
        var raw = String(format: "%.4f", value)
        while raw.hasSuffix("0") { raw.removeLast() }
        if raw.hasSuffix(".") { raw.removeLast() }
        return grouped(raw)
    }

    /// 给已格式化数字字符串的整数部分加 3 位分节逗号（符号和小数部分保持不动）。
    private static func grouped(_ formatted: String) -> String {
        var rest = formatted
        var prefix = ""
        if let first = rest.first, first == "+" || first == "-" {
            prefix = String(rest.removeFirst())
        }
        let dotIndex = rest.firstIndex(of: ".")
        var digits = dotIndex.map { String(rest[..<$0]) } ?? rest
        let fraction = dotIndex.map { String(rest[$0...]) } ?? ""
        var groupedInt = ""
        while digits.count > 3 {
            groupedInt = "," + digits.suffix(3) + groupedInt
            digits = String(digits.dropLast(3))
        }
        return prefix + digits + groupedInt + fraction
    }
}
