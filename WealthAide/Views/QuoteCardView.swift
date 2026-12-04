import SwiftUI

/// 选中标的的基本信息卡片：名称、最新价、涨跌幅、开高低收等。
struct QuoteCardView: View {
    let quote: Quote

    /// A 股习惯：涨红跌绿。
    private var changeColor: Color {
        guard let change = quote.change else { return .secondary }
        if change > 0 { return .red }
        if change < 0 { return .green }
        return .secondary
    }

    private var isFund: Bool { quote.market == "OF" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(quote.name)
                    .font(.title3.bold())
                Text(quote.id)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(isFund ? "净值" : "实时")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(formatPrice(quote.price))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(changeColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(formatSigned(quote.change))
                    .font(.headline)
                    .foregroundStyle(changeColor)
                    .lineLimit(1)
                Text(formatPercent(quote.changePercent))
                    .font(.headline)
                    .foregroundStyle(changeColor)
                    .lineLimit(1)
                Spacer()
                Text(quote.currency)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if isFund {
                gridRow("昨结净值", formatPrice(quote.prevClose), "累计净值", quote.accNav.map(formatPrice) ?? "--")
            } else {
                gridRow("今开", formatPrice(quote.open), "昨收", formatPrice(quote.prevClose))
                gridRow("最高", formatPrice(quote.high), "最低", formatPrice(quote.low))
            }

            HStack {
                Text(timestampText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let source = quote.source {
                    Text("来源: \(source)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
    }

    private func gridRow(_ leftTitle: String, _ leftValue: String, _ rightTitle: String, _ rightValue: String) -> some View {
        HStack {
            LabeledContent(leftTitle, value: leftValue)
            Spacer()
            LabeledContent(rightTitle, value: rightValue)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private var timestampText: String {
        if let date = quote.date {
            return "净值日期 \(date)"
        }
        guard let time = quote.time else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(time))
        return "更新于 " + date.formatted(date: .omitted, time: .shortened)
    }

    private func formatPrice(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%.\(isFund ? 4 : 2)f", value)
    }

    private func formatSigned(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%+.2f", value)
    }

    private func formatPercent(_ value: Double?) -> String {
        guard let value else { return "--" }
        return String(format: "%+.2f%%", value)
    }
}

#Preview {
    QuoteCardView(quote: Quote(
        id: "SH.600519", code: "600519", name: "贵州茅台", market: "SH", currency: "CNY",
        priceType: "realtime", price: 1465.5, prevClose: 1472.36, exDividend: nil, change: -6.86,
        changePercent: -0.47, open: 1465.0, high: 1490.0, low: 1456.36,
        time: 1796026488, date: nil, accNav: nil, yieldPer10k: nil, sevenDayYield: nil, source: "tencent"
    ))
    .padding()
}
