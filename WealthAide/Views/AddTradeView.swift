import SwiftUI

/// 添加交易记录：买入需要完整信息（编码可联网查询并自动带出名称），卖出从当前持仓中选择标的。
struct AddTradeView: View {
    @ObservedObject private var store = TradeStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var side: TradeSide = .buy
    @State private var tradedAt = Date()
    @State private var codeInput = ""
    @State private var nameInput = ""
    @State private var quantityInput = ""
    @State private var priceInput = ""
    @State private var feeInput = ""
    @State private var currency: CurrencyCode = .CNY
    @State private var category: AssetCategory = .bondFund

    /// 买入：查询到的线上标的；为 nil 且查询过未找到时按手动标的录入。
    @State private var resolved: SearchItem?
    /// 买入：查询过但没找到的标记（此时编码按手动标的处理）。
    @State private var notFound = false
    /// 卖出：按编码匹配到的持仓。
    @State private var matchedHolding: Holding?
    @State private var isQuerying = false
    @State private var message: String?
    @State private var isSaving = false

    private let quoteService = QuoteService.shared

    var body: some View {
        NavigationStack {
            Form {
                Picker("交易类型", selection: $side) {
                    ForEach(TradeSide.allCases) { side in
                        Text(side.displayName).tag(side)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: side) { _, _ in resetResolved() }

                Section("标的") {
                    DatePicker("交易时间", selection: $tradedAt,
                               displayedComponents: [.date, .hourAndMinute])

                    HStack {
                        TextField(side == .buy ? "股票 / 基金代码" : "持仓标的代码", text: $codeInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            query()
                        } label: {
                            if isQuerying {
                                ProgressView()
                            } else {
                                Text("查询")
                            }
                        }
                        .disabled(isQuerying || codeInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    }

                    if let resolved {
                        resolvedChip("\(resolved.id) \(resolved.name)", sub: resolved.typeName)
                    } else if notFound {
                        resolvedChip("\(codeInput.trimmingCharacters(in: .whitespaces))（手动标的）",
                                     sub: "网上查不到该标的，价格需手动维护")
                    } else if let matchedHolding {
                        resolvedChip("\(matchedHolding.securityId) \(matchedHolding.name)",
                                     sub: "当前持仓 \(formatNumber(matchedHolding.quantity)) 份")
                    }

                    if side == .dividend {
                        LabeledContent("资产名称", value: nameInput)
                    } else {
                        TextField("资产名称", text: $nameInput)
                    }
                }

                Section("成交") {
                    if side == .dividend {
                        TextField("分红金额", text: $priceInput)
                            .keyboardType(.decimalPad)
                        TextField("手续费（默认 0）", text: $feeInput)
                            .keyboardType(.decimalPad)
                        if let matchedHolding {
                            LabeledContent("货币种类", value: matchedHolding.currency.displayName)
                            LabeledContent("标的类别", value: matchedHolding.category.rawValue)
                        }
                    } else {
                        TextField("数量", text: $quantityInput)
                            .keyboardType(.decimalPad)
                        TextField("价格", text: $priceInput)
                            .keyboardType(.decimalPad)
                        TextField("手续费（默认 0）", text: $feeInput)
                            .keyboardType(.decimalPad)
                        if side == .buy {
                            Picker("货币种类", selection: $currency) {
                                ForEach(CurrencyCode.allCases) { currency in
                                    Text(currency.displayName).tag(currency)
                                }
                            }
                            Picker("标的类别", selection: $category) {
                                ForEach(AssetCategory.allCases) { category in
                                    Text(category.rawValue).tag(category)
                                }
                            }
                        } else if let matchedHolding {
                            LabeledContent("货币种类", value: matchedHolding.currency.displayName)
                            LabeledContent("标的类别", value: matchedHolding.category.rawValue)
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
            .navigationTitle("添加交易")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .disabled(!isValid || isSaving)
                }
            }
        }
    }

    // ------------------------------------------------------------ 查询

    private func query() {
        let code = codeInput.trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty else { return }
        isQuerying = true
        message = nil
        if side != .buy {
            // 卖出/分红从当前持仓里按编码匹配（支持完整 id 或纯代码）
            let upper = code.uppercased()
            matchedHolding = store.holdings.first { $0.securityId.uppercased() == upper }
                ?? store.holdings.first { $0.code.uppercased() == upper }
            if let matchedHolding {
                nameInput = matchedHolding.name
            } else {
                message = "当前持仓里没有这个标的"
            }
            isQuerying = false
            return
        }

        Task {
            defer { isQuerying = false }
            do {
                let items = try await quoteService.search(query: code)
                let upper = code.uppercased()
                if let match = items.first(where: { $0.id.uppercased() == upper || $0.code.uppercased() == upper })
                    ?? items.first {
                    resolved = match
                    notFound = false
                    nameInput = match.name
                    currency = CurrencyCode(rawValue: match.currency) ?? .CNY
                } else {
                    // 网上查不到：按手动标的录入，名称由用户手动填写
                    resolved = nil
                    notFound = true
                    if nameInput.trimmingCharacters(in: .whitespaces).isEmpty {
                        message = "没有找到该标的，请手动输入资产名称"
                    }
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func resetResolved() {
        resolved = nil
        notFound = false
        matchedHolding = nil
        message = nil
    }

    private func resolvedChip(_ title: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.bold())
            Text(sub).font(.caption).foregroundStyle(.secondary)
        }
        .foregroundStyle(Color.accentColor)
    }

    // ------------------------------------------------------------ 校验与保存

    private var isValid: Bool {
        let price = Double(priceInput)
        let fee = feeInput.isEmpty ? 0 : Double(feeInput)
        switch side {
        case .buy:
            let quantity = Double(quantityInput)
            guard let quantity, quantity > 0, let price, price >= 0, let fee, fee >= 0 else { return false }
            guard !nameInput.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            return resolved != nil || notFound
        case .sell:
            let quantity = Double(quantityInput)
            guard let quantity, quantity > 0, let price, price >= 0, let fee, fee >= 0 else { return false }
            guard !nameInput.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            guard let matchedHolding, quantity <= matchedHolding.quantity else { return false }
            return true
        case .dividend:
            guard let price, price > 0, let fee, fee >= 0 else { return false }
            return matchedHolding != nil
        }
    }

    private func save() {
        let quantity = Double(quantityInput) ?? 0
        let price = Double(priceInput) ?? 0
        let fee = feeInput.isEmpty ? 0 : (Double(feeInput) ?? 0)
        let name = nameInput.trimmingCharacters(in: .whitespaces)

        let record: TradeRecord
        switch side {
        case .buy:
            record = TradeRecord(
                id: UUID().uuidString,
                side: .buy,
                securityId: resolved?.id ?? codeInput.trimmingCharacters(in: .whitespaces),
                manual: resolved == nil,
                name: name,
                quantity: quantity,
                price: price,
                currency: currency,
                fee: fee,
                category: category,
                tradedAt: tradedAt.timeIntervalSince1970)
        case .sell:
            guard let matchedHolding else { return }
            record = TradeRecord(
                id: UUID().uuidString,
                side: .sell,
                securityId: matchedHolding.securityId,
                manual: matchedHolding.manual,
                name: matchedHolding.name,
                quantity: quantity,
                price: price,
                currency: matchedHolding.currency,
                fee: fee,
                category: matchedHolding.category,
                tradedAt: tradedAt.timeIntervalSince1970)
        case .dividend:
            guard let matchedHolding else { return }
            // 分红记录约定：数量 0，price 是分红金额，币种/类别跟随持仓标的
            record = TradeRecord(
                id: UUID().uuidString,
                side: .dividend,
                securityId: matchedHolding.securityId,
                manual: matchedHolding.manual,
                name: matchedHolding.name,
                quantity: 0,
                price: price,
                currency: matchedHolding.currency,
                fee: fee,
                category: matchedHolding.category,
                tradedAt: tradedAt.timeIntervalSince1970)
        }
        if store.add(record) {
            dismiss()
        } else {
            message = "交易记录数量已到上限"
        }
    }

    private func formatNumber(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(format: "%.4f", value)
    }
}

#Preview {
    AddTradeView()
}
