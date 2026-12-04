import SwiftUI

/// 手动标的（私募等查不到行情的资产）的价格管理界面：维护价格记录（日期 + 价格）。
/// 每条价格自其日期起生效，直到下一条更近的记录；最新记录即当前价。
/// 列表按日期由近及远，可新增（同日覆盖）或滑动删除；数据云端同步（TradeStore.manualPriceHistory），
/// 时间段收益统计按此序列取值。
struct ManualPricesView: View {
    let holding: Holding
    @ObservedObject private var store = TradeStore.shared
    @Environment(\.dismiss) private var dismiss
    /// 新增记录弹层的输入。
    @State private var addingRecord = false
    @State private var newDate = Date()
    @State private var newPrice = ""

    /// 该标的的价格记录（存储时按日期升序）。
    private var records: [ManualPricePoint] {
        store.manualPriceHistory[holding.securityId] ?? []
    }

    /// 展示顺序：按日期由近及远。
    private var descendingRecords: [ManualPricePoint] {
        records.sorted { $0.date > $1.date }
    }

    /// 当前价格 = 最新一条记录。
    private var currentPrice: Double? {
        records.last?.price
    }

    /// 新增表单的价格是否可保存。
    private var newPriceValue: Double? {
        guard let price = Double(newPrice), price >= 0 else { return nil }
        return price
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("当前价格")
                        Spacer()
                        Text(currentPrice.map { holding.currency.symbol + AmountFormat.amount($0) } ?? "--")
                            .font(.body.bold().monospacedDigit())
                    }
                } footer: {
                    Text("每条价格自其日期起生效，直到下一条更近的记录；时间段收益统计按此序列取值。")
                }
                Section {
                    if records.isEmpty {
                        Text("还没有价格记录，点右上角 + 新增")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(descendingRecords, id: \.date) { record in
                            HStack {
                                Text(record.date)
                                Spacer()
                                Text(holding.currency.symbol + AmountFormat.amount(record.price))
                                    .font(.body.monospacedDigit())
                            }
                        }
                        .onDelete { offsets in
                            for offset in offsets {
                                store.removeManualPrice(on: descendingRecords[offset].date,
                                                        for: holding.securityId)
                            }
                        }
                    }
                } header: {
                    Text("价格记录")
                }
            }
            .navigationTitle("价格管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newDate = Date()
                        newPrice = ""
                        addingRecord = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $addingRecord) {
                NavigationStack {
                    Form {
                        DatePicker("日期", selection: $newDate, in: ...Date(),
                                   displayedComponents: .date)
                        TextField("价格", text: $newPrice)
                            .keyboardType(.decimalPad)
                        Text("同一天已有记录时会覆盖原有记录")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .navigationTitle("新增价格记录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { addingRecord = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存") {
                                if let price = newPriceValue {
                                    store.addManualPrice(
                                        price, on: WealthAnalysis.todayString(newDate),
                                        for: holding.securityId)
                                }
                                addingRecord = false
                            }
                            .disabled(newPriceValue == nil)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
