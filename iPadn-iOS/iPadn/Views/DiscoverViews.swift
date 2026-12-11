import SwiftUI

/// Home grossing-chart state, owned by ToolStore so it survives the
/// home view being torn down and rebuilt (tab switches, detail pushes):
/// the chart loads once when the app opens and after that only when the
/// storefront or platform changes (account switch) or the user
/// explicitly refreshes by re-tapping 首页 while already on it
/// (item 88).
@MainActor
final class GrossingChartState: ObservableObject {
    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var loading = true
    @Published private(set) var issue: String?
    /// The country/platform the last load (successful or not) was for.
    /// A failed first load is retried only by an explicit refresh, not
    /// by switching back to the home tab.
    private var attemptedKey: String?
    private var task: Task<Void, Never>?

    func loadIfNeeded(country: String, platform: AppPlatform) {
        let key = "\(country)-\(platform.rawValue)"
        guard attemptedKey != key else { return }
        start(key: key, country: country, platform: platform)
    }

    func refresh(country: String, platform: AppPlatform) {
        start(key: "\(country)-\(platform.rawValue)", country: country, platform: platform)
    }

    private func start(key: String, country: String, platform: AppPlatform) {
        attemptedKey = key
        task?.cancel()
        loading = true; issue = nil; apps = []
        task = Task { [weak self] in
            do {
                let next = try await ChartService.apps(platform: platform, country: country)
                guard let self, !Task.isCancelled else { return }
                apps = next; loading = false
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                issue = error.localizedDescription; apps = []; loading = false
            }
        }
    }
}

/// The grossing chart embedded on the home page, directly under the
/// search box (item 87). Always the signed-in account's storefront,
/// this device's platform and all categories, top 100: no chart tabs,
/// no region/genre pickers. Hidden while searching so results are
/// never covered. Loads once per app launch; re-tapping 首页 while
/// already on it refreshes (item 88). All rows share one section,
/// matching the row spacing of the downloads/decrypt pages (one
/// section each, inset grouped).
struct GrossingChartSection: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var chart: GrossingChartState

    private var platform: AppPlatform { store.settings.store.platform }
    /// settings.store.country already follows the signed-in account's
    /// storefront (auto-detected, no manual selection; see ToolStore)
    /// and keeps the last region when signed out, so the chart follows
    /// account switches and never goes blank.
    private var country: String { store.settings.store.country }

    var body: some View {
        content
            .task(id: "\(country)-\(platform.rawValue)") {
                chart.loadIfNeeded(country: country, platform: platform)
            }
    }

    @ViewBuilder private var content: some View {
        if !store.hasSearched && !store.searching {
            Section {
                if let issue = chart.issue, chart.apps.isEmpty {
                    InlineIssue(message: issue) { store.refreshGrossingChart() }
                } else if chart.loading && chart.apps.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("正在刷新…").foregroundStyle(.secondary) }
                    AppSkeleton(); AppSkeleton(); AppSkeleton()
                } else if chart.apps.isEmpty {
                    Text("这个排行榜暂时没有内容。").foregroundStyle(.secondary)
                }
                ForEach(Array(chart.apps.enumerated()), id: \.element.id) { index, app in
                    NavigationLink { AppDetailView(app: app) } label: {
                        // The rank leads the category line, so the name keeps the full width.
                        // No download/get button on chart rows (item 32): the button
                        // lives only on the app detail page.
                        AppRow(app: app, subtitle: ["\(index + 1)", app.displayCategory].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    .contextMenu {
                        Button(store.isFavorite(app) ? "取消关注" : "关注", systemImage: store.isFavorite(app) ? "bell.slash" : "bell") {
                            store.toggleFavorite(app); UX.feedback()
                        }
                    }
                }
            } header: {
                // Which storefront's chart this is; display only, not a
                // picker. Same header construction as PurchasedView's
                // "N 个项目" so both render in the identical system
                // section-header font (item 88).
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "\(StoreRegions.flag(country.uppercased()))\(StoreRegions.name(country.uppercased()))" + AppText.text("畅销榜"))
                        .textCase(nil)
                }
            }
        }
    }
}
