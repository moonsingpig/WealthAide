import SwiftUI

/// 修改交易记录：买入/卖出可修改交易时间、数量、价格和标的类别，分红可修改时间、金额和标的类别。
/// 修改后该标的任何时刻卖出数量超过当时持仓（超卖）时提示错误，不保存修改。
struct EditTradeView: View {
    @ObservedObject private var store = TradeStore.shared
    @Environment(\.dismiss) private var dismiss

    let trade: TradeRecord

    @State private var tradedAt: Date
    @State private var quantityInput: String
    @State private var priceInput: String
    @State private var category: AssetCategory
    @State private var message: String?

    init(trade: TradeRecord) {
        self.trade = trade
        _tradedAt = State(initialValue: Date(timeIntervalSince1970: trade.tradedAt))
        _quantityInput = State(initialValue: Self.format(trade.quantity))
        _priceInput = State(initialValue: Self.format(trade.price))
        _category = State(initialValue: trade.category)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("标的") {
                    LabeledContent("名称", value: trade.name)
                    LabeledContent("代码", value: trade.code)
                    DatePicker("交易时间", selection: $tradedAt,
                               displayedComponents: [.date, .hourAndMinute])
                }
                Section("成交") {
                    if trade.side != .dividend {
                        TextField("数量", text: $quantityInput)
                            .keyboardType(.decimalPad)
                    }
                    TextField(trade.side == .dividend ? "分红金额" : "价格", text: $priceInput)
                        .keyboardType(.decimalPad)
                    Picker("标的类别", selection: $category) {
                        ForEach(AssetCategory.allCases) { category in
                            Text(category.rawValue).tag(category)
                        }
                    }
                }
                if let message {
                    Section {
                        Text(message)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("修改\(trade.side.displayName)记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .disabled(!isValid)
                }
            }
        }
    }

    private var isValid: Bool {
        guard let price = Double(priceInput) else { return false }
        switch trade.side {
        case .buy, .sell:
            guard let quantity = Double(quantityInput), quantity > 0, price >= 0 else { return false }
            return true
        case .dividend:
            return price > 0
        }
    }

    private func save() {
        var updated = trade
        updated.tradedAt = tradedAt.timeIntervalSince1970
        if trade.side != .dividend {
            updated.quantity = Double(quantityInput) ?? trade.quantity
        }
        updated.price = Double(priceInput) ?? trade.price
        updated.category = category
        if let error = TradeValidation.oversellError(replacing: updated, in: store.trades) {
            message = error
            return
        }
        store.update(updated)
        dismiss()
    }

    private static func format(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(format: "%.4f", value)
    }
}
