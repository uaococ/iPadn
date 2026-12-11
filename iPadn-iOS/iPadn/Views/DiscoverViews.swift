import SwiftUI

/// The grossing chart embedded on the home page, directly under the
/// search box (item 87). Always the signed-in account's storefront and
/// all categories: no chart tabs, no region/genre pickers. Hidden while
/// searching so results are never covered; the view stays in the list
/// hierarchy, so its state survives search/clear without reloading.
/// All rows share one section, matching the row spacing of the
/// downloads/decrypt pages (one section each, inset grouped).
struct GrossingChartSection: View {
    @EnvironmentObject private var store: ToolStore
    @State private var apps: [StoreApp] = []
    @State private var loading = true
    @State private var issue: String?

    private var platform: AppPlatform { store.settings.store.platform }
    /// settings.store.country already follows the signed-in account's
    /// storefront (auto-detected, no manual selection; see ToolStore)
    /// and keeps the last region when signed out, so the chart follows
    /// account switches and never goes blank.
    private var country: String { store.settings.store.country }

    var body: some View {
        content
            .task(id: "\(country)-\(platform.rawValue)") { await load() }
    }

    @ViewBuilder private var content: some View {
        if !store.hasSearched && !store.searching {
            Section {
                if let issue, apps.isEmpty {
                    InlineIssue(message: issue) { Task { await load() } }
                } else if loading && apps.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("正在读取排行榜…").foregroundStyle(.secondary) }
                    AppSkeleton(); AppSkeleton(); AppSkeleton()
                } else if apps.isEmpty {
                    Text("这个排行榜暂时没有内容。").foregroundStyle(.secondary)
                }
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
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
                // Which storefront's chart this is; display only, not a picker.
                Text(verbatim: "\(StoreRegions.flag(country.uppercased())) \(StoreRegions.name(country.uppercased())) · \(platform.title) · 全部")
                    .textCase(nil)
            }
        }
    }

    private func load() async {
        loading = true; issue = nil; apps = []
        defer { loading = false }
        do {
            let next = try await ChartService.apps(platform: platform, country: country)
            guard !Task.isCancelled else { return }
            apps = next
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription; apps = [] }
        }
    }
}
