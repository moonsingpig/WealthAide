import Charts
import SwiftUI

/// 盈亏分析：按地区（或全部）汇总持仓的盈亏。
/// 上方是各时间段（近1月/3月/半年/1年/今年以来/持仓以来）的收益和收益率表格；
/// 下方是总资产价值和累计收益两条折线图，时间单位支持按月/按年聚合。
/// 计算口径：累计收益 = 市值 + 累计卖出净回款 − 累计买入（含费）+ 持有期分红，
/// 与摊薄成本法的「浮动收益 + 卖出兑现收益」恒等，即与资产分析的累计收益一致。
struct ProfitAnalysisView: View {
    @ObservedObject private var store = TradeStore.shared
    @ObservedObject private var analysis = AnalysisStore.shared
    /// 收益统计的地区。
    @State private var region: HoldingRegion = .all
    /// 金额折算的货币单位。
    @State private var displayCurrency: CurrencyCode = .CNY
    /// 折线图的时间单位（月/年）。
    @State private var unit: ChartTimeUnit = .month

    /// 期间收益表（日线粒度），汇率或价格缺失的标的会被跳过并计数。
    private var periodResult: (rows: [PeriodProfit], missingIds: Set<String>) {
        WealthAnalysis.periodProfits(inputs: analysis.inputs(currency: region.currency,
                                                             granularity: "day"),
                                     target: displayCurrency, fx: store.fxRates)
    }

    /// 折线图的采样点（月线粒度），最后一个点用现价。
    private var chartResult: (snapshots: [WealthSnapshot], missingIds: Set<String>) {
        let inputs = analysis.inputs(currency: region.currency, granularity: "month")
        guard let firstDay = WealthAnalysis.firstTradeDay(of: inputs) else { return ([], []) }
        let dates = WealthAnalysis.sampleDates(fromDay: firstDay, unit: unit)
        return WealthAnalysis.snapshots(inputs: inputs, dates: dates,
                                        today: WealthAnalysis.todayString(),
                                        target: displayCurrency, fx: store.fxRates)
    }

    /// 是否有资产因为缺少汇率而无法计入（全部地区混合币种时）。
    private var needsFx: Bool {
        store.fxRates == nil && store.trades.contains { $0.currency != displayCurrency }
    }

    var body: some View {
        VStack(spacing: 0) {
            regionPicker
            if store.trades.isEmpty {
                Spacer()
                ContentUnavailableView {
                    Label("还没有交易记录", systemImage: "chart.line.uptrend.xyaxis")
                } description: {
                    Text("在「交易」tab 添加交易后，这里会展示盈亏分析")
                }
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 16) {
                        periodTable
                        chartSection
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
            }
        }
        .onAppear {
            store.refreshQuotes()
            store.refreshFx()
            store.refreshDividends()
            analysis.refresh()
        }
    }

    // ------------------------------------------------------------ 地区筛选（联动货币单位）

    private var regionPicker: some View {
        Picker("", selection: $region) {
            ForEach(HoldingRegion.allCases) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .onChange(of: region) { _, newRegion in
            displayCurrency = newRegion.currency ?? .CNY
        }
    }

    // ------------------------------------------------------------ 期间收益表

    private var periodTable: some View {
        let result = periodResult
        return VStack(spacing: 0) {
            HStack {
                Text("时间段")
                Spacer()
                Text("收益")
                    .frame(width: 110, alignment: .trailing)
                Text("收益率")
                    .frame(width: 80, alignment: .trailing)
                Menu {
                    ForEach(CurrencyCode.allCases) { currency in
                        Button(currency.displayName) { displayCurrency = currency }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text(displayCurrency.displayName)
                            .font(.caption)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .foregroundStyle(Color.accentColor)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 6)

            Divider()

            ForEach(result.rows) { row in
                HStack {
                    Text(row.period.rawValue)
                        .font(.subheadline)
                    Spacer()
                    Text(AmountFormat.signed(row.profit))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(HoldingsView.profitColor(row.profit))
                        .frame(width: 110, alignment: .trailing)
                    Text(row.rate.map { String(format: "%+.2f%%", $0 * 100) } ?? "--")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(row.rate.map(HoldingsView.profitColor) ?? .secondary)
                        .frame(width: 80, alignment: .trailing)
                }
                .padding(.vertical, 8)
                if row.period != ProfitPeriod.allCases.last {
                    Divider()
                }
            }

            if !result.missingIds.isEmpty {
                Text("\(result.missingIds.count) 个资产缺少价格数据，未计入收益")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
            if needsFx {
                Text("汇率不可用，部分资产未计入")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
        }
    }

    // ------------------------------------------------------------ 折线图（总价值 + 收益）

    private var chartSection: some View {
        let result = chartResult
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("走势")
                    .font(.headline)
                Spacer()
                Picker("", selection: $unit) {
                    ForEach(ChartTimeUnit.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 90)
            }

            WealthChart(title: "资产总价值",
                        points: result.snapshots.map {
                            ChartPoint(date: Self.chartDate($0.date), value: $0.value, rate: nil)
                        },
                        unit: unit, showRate: false)

            WealthChart(title: "累计收益",
                        points: result.snapshots.map {
                            ChartPoint(date: Self.chartDate($0.date), value: $0.profit,
                                       rate: $0.buyAmount > 0 ? $0.profit / $0.buyAmount : nil)
                        },
                        unit: unit, showRate: true)

            if analysis.loadingHistory {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在拉取历史价格…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !result.missingIds.isEmpty {
                Text("\(result.missingIds.count) 个资产缺少价格数据，未计入当前数值")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 折线图的日期解析：yyyy-MM-dd → Date（中国时区零点）。
    static func chartDate(_ day: String) -> Date {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return formatter.date(from: day) ?? Date.distantPast
    }
}

/// 折线图上一点：date 是横坐标，value 是金额（总价值或收益额），rate 是收益率（收益图用）。
struct ChartPoint: Identifiable {
    let date: Date
    let value: Double
    let rate: Double?

    var id: Date { date }
}

/// 一条金额折线图。showRate 时同时叠加收益率曲线（右轴，蓝色），金额在左轴（红色）。
struct WealthChart: View {
    let title: String
    let points: [ChartPoint]
    let unit: ChartTimeUnit
    let showRate: Bool

    /// 把收益率映射到金额坐标系的缩放系数（双轴效果）。
    private var rateScale: Double {
        guard showRate else { return 1 }
        let maxProfit = points.map { abs($0.value) }.max() ?? 0
        let maxRate = points.compactMap { $0.rate }.map { abs($0) }.max() ?? 0
        guard maxRate > 0, maxProfit > 0 else { return 1 }
        return maxProfit / maxRate
    }

    /// 左轴金额的范围：以数据最大/最小值为准，留 10% 边距。
    private var domain: ClosedRange<Double> {
        let values = points.map(\.value)
        let rawMin = values.min() ?? 0
        let rawMax = values.max() ?? 0
        let span = max(rawMax - rawMin, abs(rawMax) * 0.1, 1)
        return (rawMin - span * 0.1)...(rawMax + span * 0.1)
    }

    /// 左轴 4 个刻度，右轴对应收益率。
    private var ticks: [Double] {
        let step = (domain.upperBound - domain.lowerBound) / 4
        return (0...4).map { domain.lowerBound + Double($0) * step }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.bold())
            if points.count < 2 {
                Text("历史数据不足")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Chart {
                    ForEach(points) { point in
                        LineMark(x: .value("日期", point.date),
                                 y: .value("金额", point.value))
                            .foregroundStyle(by: .value("系列", showRate ? "收益额" : title))
                    }
                    if showRate {
                        ForEach(points.filter { $0.rate != nil }) { point in
                            LineMark(x: .value("日期", point.date),
                                     y: .value("金额", (point.rate ?? 0) * rateScale))
                                .foregroundStyle(by: .value("系列", "收益率"))
                                .lineStyle(StrokeStyle(lineWidth: 1.5))
                        }
                    }
                }
                .chartForegroundStyleScale(showRate
                    ? ["收益额": Color.red, "收益率": Color.blue]
                    : [title: Color.red])
                .chartYScale(domain: domain)
                .chartXAxis {
                    AxisMarks { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(xAxisLabel(date))
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: ticks) { value in
                        AxisGridLine()
                        AxisValueLabel(chartAmountLabel(value.as(Double.self) ?? 0))
                    }
                }
                .chartOverlay { proxy in
                    if showRate, let plotAnchor = proxy.plotFrame {
                        GeometryReader { geometry in
                            let plotFrame = geometry[plotAnchor]
                            ForEach(ticks, id: \.self) { tick in
                                let yFraction = (domain.upperBound - tick)
                                    / (domain.upperBound - domain.lowerBound)
                                let y = plotFrame.minY + plotFrame.height * yFraction
                                Text(rateLabel(tick / rateScale))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Color.blue)
                                    .position(x: plotFrame.maxX + 26, y: y)
                            }
                        }
                    }
                }
                .padding(.trailing, showRate ? 50 : 0)
                .frame(height: 180)

                if showRate {
                    HStack(spacing: 16) {
                        legendItem(color: .red, text: "收益额（左轴）")
                        legendItem(color: .blue, text: "收益率（右轴）")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func legendItem(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(text)
        }
    }

    /// 横坐标日期格式：按月聚合显示 年/月（如 26/06），按年聚合只显示年。
    private func xAxisLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = unit == .month ? "yy/MM" : "yyyy"
        return formatter.string(from: date)
    }

    /// 金额坐标轴的紧凑格式：过万用「万」缩写。
    private func chartAmountLabel(_ value: Double) -> String {
        let absolute = abs(value)
        if absolute >= 10000 {
            return String(format: "%.1f万", value / 10000)
        }
        return String(format: "%.0f", value)
    }

    /// 右轴收益率刻度格式。
    private func rateLabel(_ rate: Double) -> String {
        String(format: "%.0f%%", rate * 100)
    }
}
