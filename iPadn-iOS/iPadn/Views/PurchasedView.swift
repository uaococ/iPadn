import SwiftUI

struct PurchasedView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var ownedState: OwnedState
    @EnvironmentObject private var apple: AppleService
    @EnvironmentObject private var manager: DownloadManager
    @State private var term = ""
    /// `term` after typing pauses: large purchase lists filter once, not per key.
    @State private var query = ""
    @State private var viewingApp: StoreApp?
    @State private var headerAway = false
    private static let pageSize = 80
    @MainActor
    private static let purchaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()

    /// Only purchases no longer on sale in the account's storefront.
    @State private var delistedOnly = false
    @State private var cachedFiltered: [OwnedApp] = []
    @State private var hasComputedFilter = false
    @State private var displayLimit = PurchasedView.pageSize
    @State private var lastFilterCriteria: FilterCriteria?

    private struct FilterCriteria: Equatable {
        let accountID: String?
        let query: String
        let delistedOnly: Bool
    }

    private struct FilterTaskKey: Equatable {
        let criteria: FilterCriteria
        let structureVersion: Int
        let listedVersion: Int
    }

    private var currentFilterCriteria: FilterCriteria {
        FilterCriteria(
            accountID: apple.activeID,
            query: query,
            delistedOnly: delistedOnly
        )
    }

    private var filterTaskKey: FilterTaskKey {
        FilterTaskKey(
            criteria: currentFilterCriteria,
            structureVersion: store.ownedStructureVersion,
            listedVersion: store.ownedListedVersion
        )
    }

    /// settings.store.country already follows the signed-in account's
    /// storefront (auto-detected, no manual selection; see ToolStore)
    /// and keeps the last region when signed out, so the header follows
    /// account switches and never goes blank (item 90). Same source as
    /// the home chart header.
    private var country: String { store.settings.store.country }

    nonisolated private static func applyFilter(
        owned: [OwnedApp],
        listed: [String: Bool],
        query: String,
        delistedOnly: Bool
    ) throws -> [OwnedApp] {
        let term = query.trimmingCharacters(in: .whitespaces)
        if term.isEmpty && !delistedOnly { return owned }
        var result: [OwnedApp] = []
        result.reserveCapacity(min(owned.count, 256))
        for (index, item) in owned.enumerated() {
            if index & 0xFF == 0 { try Task.checkCancellation() }
            if delistedOnly && listed[item.id] != false { continue }
            if !term.isEmpty && !item.id.contains(term)
                && !item.name.localizedCaseInsensitiveContains(term)
                && !item.bundleID.localizedCaseInsensitiveContains(term) { continue }
            result.append(item)
        }
        return result
    }

    private func runFilterUpdate(for key: FilterTaskKey) async {
        let resetPagination = lastFilterCriteria != key.criteria
        guard apple.active != nil else {
            cachedFiltered = []
            hasComputedFilter = true
            lastFilterCriteria = key.criteria
            displayLimit = Self.pageSize
            return
        }
        let owned = store.owned
        let listed = store.ownedListed
        let term = key.criteria.query.trimmingCharacters(in: .whitespaces)
        let hasActiveFilter = !term.isEmpty || key.criteria.delistedOnly
        let filtered: [OwnedApp]
        if !hasActiveFilter {
            filtered = owned
        } else if owned.count > 1000 {
            do {
                filtered = try await Task.detached(priority: .userInitiated) {
                    try Self.applyFilter(
                        owned: owned,
                        listed: listed,
                        query: key.criteria.query,
                        delistedOnly: key.criteria.delistedOnly
                    )
                }.value
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        } else {
            filtered = (try? Self.applyFilter(
                owned: owned,
                listed: listed,
                query: key.criteria.query,
                delistedOnly: key.criteria.delistedOnly
            )) ?? owned
        }
        cachedFiltered = filtered
        hasComputedFilter = true
        lastFilterCriteria = key.criteria
        if resetPagination {
            displayLimit = Self.pageSize
        } else {
            let clamped = max(Self.pageSize, min(displayLimit, max(Self.pageSize, filtered.count)))
            if displayLimit != clamped { displayLimit = clamped }
        }
    }

    /// Patches newly fetched icon URLs into `cachedFiltered` without re-running text filters.
    private func patchCachedArtwork() {
        guard hasComputedFilter, !cachedFiltered.isEmpty else { return }
        var iconByID: [String: URL] = [:]
        iconByID.reserveCapacity(store.owned.count)
        for item in store.owned {
            if let url = item.iconURL { iconByID[item.id] = url }
        }
        var updated = cachedFiltered
        var changed = false
        for index in updated.indices {
            if updated[index].iconURL == nil, let url = iconByID[updated[index].id] {
                updated[index].iconURL = url
                changed = true
            }
        }
        if changed { cachedFiltered = updated }
    }

    private func loadNextPageIfNeeded(expectedLimit: Int? = nil) {
        if let expectedLimit, displayLimit != expectedLimit { return }
        guard displayLimit < cachedFiltered.count else { return }
        displayLimit = min(cachedFiltered.count, displayLimit + Self.pageSize)
    }
    /// Download state per App ID: a newer store version first, then downloaded.
    private var downloadBadges: [String: (text: LocalizedStringKey, tint: Color)] {
        var badges: [String: (text: LocalizedStringKey, tint: Color)] = [:]
        // Purchases are iPhone and iPad apps; a Mac or Apple TV download under
        // a shared App ID is a different package.
        for job in manager.jobs where job.status == .completed && (job.updatePlatform == .iOS || job.updatePlatform == .iPadOS) {
            if let key = job.updateKey, let latest = store.availableUpdates[key] {
                badges[job.app.id] = ("有新版本 \(latest.version)", UX.tint)
            } else if badges[job.app.id] == nil {
                badges[job.app.id] = (job.app.version.isEmpty ? "已下载" : "已下载 \(job.app.version)", .green)
            }
        }
        return badges
    }
    private func storeApp(_ app: OwnedApp, artworkMap: [String: URL]) -> StoreApp {
        var listing = app.storeApp
        // Item 134: fill version/size (and bundle/icon if missing)
        // from the store lookup; keep the purchased Chinese name.
        if let found = store.ownedListings[app.id] {
            if listing.version.isEmpty { listing.version = found.version }
            if listing.size <= 0 { listing.size = found.size }
            if listing.bundleID.isEmpty { listing.bundleID = found.bundleID }
            if listing.iconURL == nil { listing.iconURL = found.iconURL }
        }
        if listing.iconURL == nil { listing.iconURL = artworkMap[app.id] }
        if store.ownedListed[app.id] == false { listing.delisted = true }
        return listing
    }
    /// Segmented filter (item 100): 全部 shows everything; tapping
    /// 已下架 runs the delisted scan (the old 找出已下架的应用) and
    /// filters to delisted only. Re-tapping 已下架 rescans.
    private enum PurchasedFilter: Hashable { case all, delisted }
    private func selectFilter(_ filter: PurchasedFilter) {
        UX.feedback()
        switch filter {
        case .all:
            withAnimation { delistedOnly = false }
        case .delisted:
            withAnimation { delistedOnly = true; term = ""; query = "" }
            Task {
                if await store.checkOwnedListings() == nil, !store.checkingListings {
                    store.errorMessage = AppText.text("暂时无法检查商店状态，请稍后重试。")
                }
            }
        }
    }
    /// Section header: flag + region + count on the left, the
    /// 已下架/全部 segmented bar on the right (item 100). Shown for
    /// the empty state too, so the filter can always be switched back.
    @ViewBuilder private func purchasedHeader(count: Int) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: "\(StoreRegions.flag(country.uppercased()))\(country.uppercased())")
                .textCase(nil).padding(.leading, 8)
            if store.purchasedTapRefreshing || store.checkingListings
                || ((store.ownedLoading || store.cacheLoading) && store.owned.isEmpty) {
                ProgressView().controlSize(.small)
                    .accessibilityIdentifier("purchased.refreshing")
            }
            Spacer()
            SegmentedBar(
                options: [(.delisted, "已下架"), (.all, "全部")],
                selection: delistedOnly ? PurchasedFilter.delisted : .all
            ) { selectFilter($0) }
            .accessibilityIdentifier("purchased.filter")
        }
        .cardAlignedHeader()
    }
    var body: some View {
        let visible: [OwnedApp] = {
            guard apple.active != nil else { return [] }
            if hasComputedFilter { return cachedFiltered }
            if query.trimmingCharacters(in: .whitespaces).isEmpty && !delistedOnly {
                return store.owned
            }
            return []
        }()
        let displayed = visible.prefix(displayLimit)
        let hasMore = displayed.count < visible.count
        List {
            Section {
                PageHeader(title: "已购")
                .onScrolledUnderBar { headerAway = $0 }
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 16))
                if apple.active != nil {
                    SearchInput(text: $term, placeholder: "搜索已购项目或 App ID", capsule: true)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
            if apple.active != nil {
                if let error = store.ownedError { Section { InlineIssue(message: error) { Task { await store.refreshOwned() } }.standaloneCard() } }
                if (store.ownedLoading || store.cacheLoading) && store.owned.isEmpty {
                    // Item 126: icon-only loading, no skeleton card:
                    // region header with its spinner, nothing else.
                    Section {
                        purchasedHeader(count: 0)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                let badges = downloadBadges
                let artworkMap = store.localArtworkMap()
                if !visible.isEmpty {
                    Section {
                        ForEach(displayed) { app in
                            let listing = storeApp(app, artworkMap: artworkMap)
                            let footer = app.purchaseDate.map {
                                AppText.text("购于 \(Self.purchaseDateFormatter.string(from: $0))")
                            }
                            // Separated card + four-state button
                            // (items 109/111).
                            Button { viewingApp = listing } label: {
                                AppRow(app: listing, footer: footer, badge: badges[app.id]) {
                                    StoreDownloadActionButton(app: listing, idleTitle: store.isOwned(listing) ? "下载" : "获取", showsInstalledState: true,
                                                              insideNavigationLink: true)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RevealRowButtonStyle())
                            .onAppear {
                                if listing.iconURL == nil {
                                    store.noteVisibleMissingOwnedArtwork(app.id)
                                }
                                if listing.version.isEmpty || listing.size <= 0 {
                                    Task { await store.enrichOwnedListings(ids: [app.id]) }
                                }
                            }
                            .standaloneCard()
                        }
                        if hasMore {
                            let currentLimit = displayLimit
                            Button {
                                loadNextPageIfNeeded(expectedLimit: currentLimit)
                            } label: {
                                HStack(spacing: 8) {
                                    Spacer()
                                    ProgressView().controlSize(.small)
                                    Text("加载更多（已显示 \(displayed.count) / \(visible.count)）")
                                        .font(UX.Fonts.note.monospacedDigit())
                                        .foregroundStyle(UX.Palette.secondaryText)
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("purchased.load-more")
                            .task(id: displayed.count) {
                                await Task.yield()
                                guard !Task.isCancelled else { return }
                                loadNextPageIfNeeded(expectedLimit: currentLimit)
                            }
                        }
                    } header: {
                        purchasedHeader(count: visible.count)
                    }
                } else if !store.ownedLoading && !store.cacheLoading && store.ownedError == nil {
                    Section {
                        // The filter bar stays reachable when the
                        // filtered list is empty (item 100).
                        purchasedHeader(count: visible.count)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        if delistedOnly && term.isEmpty && store.checkingListings {
                            // Scan still running (item 107): never claim
                            // "none delisted" before it finishes; the
                            // header spinner is the only feedback
                            // (item 126).
                            Color.clear.frame(height: 1)
                                .accessibilityIdentifier("purchased.delisted-scanning")
                        } else if delistedOnly && term.isEmpty {
                            EmptyState(title: "没有已下架的应用", message: "你获取过的应用都还在商店出售。", symbol: "checkmark.seal", actionTitle: "显示全部", action: { UX.feedback(); delistedOnly = false })
                        } else if term.isEmpty {
                            EmptyState(title: "暂无已购记录", message: "同步后可在这里查找并下载你获取过的应用。", symbol: "clock.arrow.circlepath", actionTitle: "立即同步", action: { Task { await store.refreshOwned() } })
                        } else {
                            EmptyState(title: "没有匹配的应用", message: "换个关键词。", symbol: "line.3.horizontal.decrease.circle", actionTitle: "清除筛选", action: { UX.feedback(); term = ""; query = ""; delistedOnly = false })
                        }
                    }
                }
            } else if apple.accounts.contains(where: \.needsReauthentication) {
                Section {
                    EmptyState(title: "需要重新登录",
                               message: "已导入的账号仅包含配置信息，点按下方按钮或前往「账号」页完成登录后即可同步已购项目。",
                               symbol: "person.crop.circle.badge.exclamationmark",
                               actionTitle: "前往账号",
                               action: { store.selectTab(.accounts) })
                }
            } else {
                // Same card size and position as the Downloads empty
                // state: a header row of the same height above it.
                Section {
                    EmptyState(title: "尚未登录", symbol: "person.crop.circle.badge.checkmark")
                } header: {
                    Text(" ").frame(height: 28).padding(.leading, 8).cardAlignedHeader()
                        .accessibilityHidden(true)
                }
            }
        }
        .compatibleNavigationDestination(item: $viewingApp) { app in AppDetailView(app: app) }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnRefreshActivePage)) { _ in
            guard store.tabs.id == .purchased, apple.active != nil else { return }
            Task { await store.refreshOwned() }
        }
        .task { await store.ensureOwnedLoaded() }
        .toolPage()
        .dismissKeyboardOnOutsideTap()
        .rootTabBar("已购", headerScrolledAway: headerAway)
        .task(id: "\(apple.activeID ?? "")|\(store.ownedRevision)") { await store.loadOwnedArtwork() }
        .task(id: displayed.map(\.id).joined(separator: ",")) {
            await store.enrichOwnedListings(ids: displayed.map(\.id))
        }
        // Purchased-root visibility for the re-tap refresh gate
        // (item 124), same as the search root (item 89).
        .onAppear { store.purchasedRootVisible = true; store.refreshInstalledAppsIfStale() }
        .onDisappear { store.purchasedRootVisible = false }
        .refreshable {
            // Background installed-list re-query (item 110).
            Task { await store.refreshInstalledApps() }
            if apple.active != nil { await store.refreshOwned() }
        }
        .task(id: term) {
            // Clearing is instant; typing waits for a short pause.
            if !term.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            query = term
        }
        .task { await store.checkForUpdates() }
        .task(id: filterTaskKey) {
            await runFilterUpdate(for: filterTaskKey)
        }
        .compatibleOnChange(of: store.ownedArtworkVersion) { _ in
            patchCachedArtwork()
        }
        .compatibleOnChange(of: apple.activeID) { _ in
            delistedOnly = false
            term = ""
            query = ""
        }
    }
}
