import SwiftUI

/// Home grossing-chart state, owned by ToolStore so it survives the
/// home view being torn down and rebuilt (tab switches, detail pushes):
/// the chart loads once when the app opens and after that only when the
/// storefront or platform changes (account switch) or the user
/// explicitly refreshes by re-tapping 搜索 while already on it
/// (item 88).
@MainActor
final class GrossingChartState: ObservableObject {
    @Published private(set) var apps: [StoreApp] = []
    @Published private(set) var loading = true
    /// Item 125: tab-tap refresh shows a small spinner after the
    /// region label; pull-to-refresh shows only the system spinner.
    @Published private(set) var headerRefreshing = false
    @Published private(set) var issue: String?
    /// The selected chart (item 103); switching loads that chart.
    @Published private(set) var kind: ChartKind = .grossing
    /// The country/platform the last load (successful or not) was for.
    /// A failed first load is retried only by an explicit refresh, not
    /// by switching back to the home tab.
    private var attemptedKey: String?
    private var task: Task<Void, Never>?
    /// Item 126: last chart per country/platform/kind persists across
    /// launches, so first open shows the previous list at once and
    /// auto-refreshes behind the header spinner instead of a blank
    /// centred 正在刷新 page.
    private struct ChartCache: Codable {
        var lastKey: String
        var byKey: [String: [StoreApp]]
    }
    private static let cacheFilename = "chart-cache.json"
    private var cache: ChartCache?
    init() {
        cache = LocalResources.load(ChartCache.self, filename: Self.cacheFilename)
        if let cache { apps = cache.byKey[cache.lastKey] ?? [] }
    }

    func loadIfNeeded(country: String, platform: AppPlatform) {
        let key = "\(country)-\(platform.rawValue)-\(kind.rawValue)"
        guard attemptedKey != key else { return }
        start(key: key, country: country, platform: platform, showHeaderSpinner: true)
    }

    func refresh(country: String, platform: AppPlatform, showHeaderSpinner: Bool = false) {
        start(key: "\(country)-\(platform.rawValue)-\(kind.rawValue)", country: country, platform: platform,
              showHeaderSpinner: showHeaderSpinner)
    }

    /// Switching chart type loads the newly selected chart at once;
    /// re-tapping the current one reloads it.
    func select(_ next: ChartKind, country: String, platform: AppPlatform) {
        kind = next
        refresh(country: country, platform: platform, showHeaderSpinner: true)
    }

    private func start(key: String, country: String, platform: AppPlatform, showHeaderSpinner: Bool = false) {
        attemptedKey = key
        if let cached = cache?.byKey[key], !cached.isEmpty { apps = cached }
        task?.cancel()
        // Item 125: the displayed list stays in place during any
        // refresh; the new list replaces it when loading finishes.
        // Only a first load (nothing shown yet) gets the centred
        // 正在刷新 placeholder.
        loading = true; issue = nil
        headerRefreshing = showHeaderSpinner && !apps.isEmpty
        let kind = kind
        task = Task { [weak self] in
            do {
                let next = try await ChartService.apps(kind: kind, platform: platform, country: country)
                guard let self, !Task.isCancelled else { return }
                apps = next; loading = false; headerRefreshing = false
                var updated = cache ?? ChartCache(lastKey: key, byKey: [:])
                updated.lastKey = key; updated.byKey[key] = next; cache = updated
                try? LocalResources.save(updated, filename: Self.cacheFilename)
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                issue = error.localizedDescription; loading = false; headerRefreshing = false
                if apps.isEmpty { UX.warning() }
            }
        }
    }
}

/// The chart embedded on the home page, under the search box
    /// and recent searches (items 87/105). Always the signed-in
    /// account's storefront, this device's platform and all
    /// categories, top 100; the header's segmented bar switches
    /// 免费榜/付费榜/畅销榜 (items 103/106), default 畅销榜. Hidden
/// while searching so results are never covered. Loads once per app
/// launch; re-tapping 搜索 while already on it refreshes (item 88).
/// Each row is its own standalone card, like the purchased list
/// (item 111); the header sits outside any card (item 113).
struct GrossingChartSection: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var chart: GrossingChartState
    @EnvironmentObject private var searchState: SearchState
    @EnvironmentObject private var ownedState: OwnedState
    @State private var viewingApp: StoreApp?

    private var platform: AppPlatform { store.settings.store.platform }
    /// settings.store.country already follows the signed-in account's
    /// storefront (auto-detected, no manual selection; see ToolStore)
    /// and keeps the last region when signed out, so the chart follows
    /// account switches and never goes blank.
    private var country: String { store.settings.store.country }

    var body: some View {
        // No modifiers on the Section itself: wrapping it turns the
        // whole section into one grouped list row (header inside the
        // card, rows joined), and an empty section still renders one
        // empty card while searching (items 113/115). The load task
        // and navigation destination hang off the header instead.
        content
    }

    @ViewBuilder private var content: some View {
        if !store.hasSearched && !store.searching {
            Section {
                if let issue = chart.issue, chart.apps.isEmpty {
                    InlineIssue(message: issue) { UX.tapLight(); store.refreshGrossingChart() }
                } else if chart.loading && chart.apps.isEmpty {
                    // Item 124: centred spinner + 正在刷新, exactly
                    // like 正在搜索 (item 119); no skeleton card.
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在刷新").foregroundStyle(UX.Palette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, minHeight: 420)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else if chart.apps.isEmpty {
                    EmptyState(
                        title: "暂无榜单内容",
                        message: "这个排行榜暂时没有内容。",
                        symbol: "chart.bar",
                        actionTitle: "重试",
                        action: { UX.feedback(); store.refreshGrossingChart() }
                    )
                }
                ForEach(chart.apps) { app in
                    // Separated cards like downloads/decrypt (item 111),
                    // with the four-state button (item 109). Same row
                    // as search results: name, version · size, no
                    // rank number and no category (item 118).
                    Button { viewingApp = app } label: {
                        AppRow(app: app) {
                            StoreDownloadActionButton(app: app, idleTitle: store.isOwned(app) ? "下载" : "获取", showsInstalledState: true,
                                                      insideNavigationLink: true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RevealRowButtonStyle())
                    .contextMenu {
                        Button(store.isFavorite(app) ? "取消关注" : "关注", systemImage: store.isFavorite(app) ? "bell.slash" : "bell") {
                            store.toggleFavorite(app); UX.feedback()
                        }
                    }
                    .standaloneCard()
                }
            } header: {
                // Storefront on the left, chart switcher on the right
                // (item 103): the same SegmentedBar as the purchased
                // filter, so both bars share height/font/padding.
                HStack(alignment: .center, spacing: 8) {
                    Text(verbatim: "\(StoreRegions.flag(country.uppercased()))\(country.uppercased())")
                        .textCase(nil).padding(.leading, 8)
                    if chart.headerRefreshing {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("chart.refreshing")
                    }
                    Spacer()
                    SegmentedBar(
                        options: [(.free, "免费榜"), (.paid, "付费榜"), (.grossing, "畅销榜")],
                        selection: chart.kind
                    ) { next in
                        UX.feedback()
                        chart.select(next, country: country, platform: platform)
                    }
                }
                .cardAlignedHeader()
                .task(id: "\(country)-\(platform.rawValue)") {
                    chart.loadIfNeeded(country: country, platform: platform)
                }
                // Register & prefetch chart icons into the shared index as
                // soon as a chart (cached or freshly loaded) is on screen,
                // so detail/purchased rows reuse them without a lookup.
                .task(id: "chart-artwork-\(chart.apps.prefix(14).map(\.id).joined(separator: ","))") {
                    let apps = chart.apps
                    guard !apps.isEmpty else { return }
                    let chartIcons = Dictionary(apps.compactMap { item in item.iconURL.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
                    store.registerSharedArtwork(chartIcons)
                    IconCache.prefetch(apps.prefix(14).compactMap(\.iconURL), size: 64, scope: "chart")
                }
                .compatibleNavigationDestination(item: $viewingApp) { app in AppDetailView(app: app) }
            }
        }
    }
}
