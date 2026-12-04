import Foundation

@MainActor
final class QuotesViewModel: ObservableObject {
    @Published var query = ""
    @Published var results: [SearchItem] = []
    @Published var quote: Quote?
    @Published var isSearching = false
    @Published var isLoadingQuote = false
    @Published var errorMessage: String?

    /// 当前选中标的的分类标签（沪A、港股等），添加关注时用。从关注列表点进来的也有。
    @Published private(set) var selectedTypeName: String?

    private let service = QuoteService.shared
    private var searchTask: Task<Void, Never>?
    private var quoteTask: Task<Void, Never>?

    /// 输入变化后稍等一下再搜索，避免每敲一个字都请求一次。
    func queryChanged() {
        searchTask?.cancel()
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else {
            results = []
            errorMessage = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            isSearching = true
            defer { isSearching = false }
            do {
                results = try await service.search(query: keyword)
                errorMessage = results.isEmpty ? "没有找到相关标的" : nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 选中一个候选标的，查询它的最新报价并展示。
    func select(_ item: SearchItem) {
        selectedTypeName = item.typeName
        fetchQuote(id: item.id)
    }

    /// 从关注列表选中一个标的，查询它的最新报价并展示。
    func select(watchlist item: WatchlistItem) {
        selectedTypeName = item.typeName
        fetchQuote(id: item.id)
    }

    private func fetchQuote(id: String) {
        quoteTask?.cancel()
        isLoadingQuote = true
        errorMessage = nil
        quoteTask = Task {
            do {
                quote = try await service.quote(id: id)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isLoadingQuote = false
        }
    }

    /// 手动刷新当前展示的报价。
    func refresh() {
        guard let id = quote?.id, !isLoadingQuote else { return }
        isLoadingQuote = true
        quoteTask = Task {
            do {
                quote = try await service.quote(id: id)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isLoadingQuote = false
        }
    }

    /// 清空当前展示的报价，回到搜索。
    func clearQuote() {
        quoteTask?.cancel()
        quote = nil
        selectedTypeName = nil
    }
}
