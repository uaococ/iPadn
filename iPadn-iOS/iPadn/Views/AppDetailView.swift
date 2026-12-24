import SwiftUI
import UIKit

struct AppDetailView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @EnvironmentObject private var ownedState: OwnedState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let app: StoreApp
    /// Start the primary download as soon as the page opens (search "获取").
    var autoStart = false
    @State private var autoStarted = false
    @State private var versions: [AppVersion] = []
    @State private var versionsLoading = false
    @State private var versionSearch = ""
    @State private var versionError: String?
    /// Shown above a public list when Apple's could not be used.
    @State private var versionNote: String?
    /// Version number, date and IPA size per version ID, kept outside `@State` so
    /// row loads never re-evaluate the entire 400-row detail screen during scroll.
    @StateObject private var metadataBox = VersionMetadataBox()
    @StateObject private var scrollGate = VersionScrollGate()
    @State private var searchMetadataRevision = 0
    @State private var metadataFailures = 0
    @State private var metadataStopped = false
    /// Long histories start with the newest five versions.
    @State private var showAllVersions = false
    @State private var versionPageLimit = 60
    @State private var dateFrom = Calendar.current.date(byAdding: .year, value: -1, to: Date()) ?? Date()
    @State private var dateThrough = Date()
    @State private var dateFilterExpanded = false
    @StateObject private var dateQuery = VersionDateQuery()
    /// Release notes by version number, from the App Store page's version history.
    @State private var releaseNotes: [String: ReleaseNote] = [:]
    /// Translations chosen in the system sheet, by version ID.
    @State private var translatedNotes: [String: String] = [:]
    @State private var translatedDescription: String?
    /// The rows on screen belong to the previous region, platform or source
    /// and are replaced as soon as the new list arrives.
    @State private var versionsStale = false
    /// The latest version-list load; an earlier, cancelled one must not end
    /// its loading state.
    @State private var versionsLoadID = UUID()
    @State private var showLogin = false
    @State private var claimingLicense = false
    @State private var claimedLicenseAccountID: String?
    @State private var reauthenticationID: String?
    @State private var showDescription = false
    @State private var collapsedDescriptionHeight: CGFloat = 0
    @State private var fullDescriptionHeight: CGFloat = 0
    @State private var reloadID = 0
    @State private var retryOfficialAfterLicense = false
    @State private var loadedVersionsKey: String?
    @State private var loadedReloadID = 0
    private var versionsKey: String {
        "\(usesApple)-\(reloadID)-\(store.settings.store.country)-\(store.settings.store.platform.rawValue)-\(apple.activeID ?? "")"
    }
    @StateObject private var headerObserver = DetailHeaderScrollObserver()
    @State private var extras: StoreService.ListingExtras?
    /// Until the store listing arrives, the preview keeps its place with
    /// placeholders so the page below doesn't jump.
    @State private var extrasLoaded = LocalResources.isPreview
    @State private var developerApps: [StoreApp] = []
    @State private var inAppPrices: [InAppPrice] = []
    @State private var copiedAppID = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var narrowHeader = false
    /// Listing artwork, else what a download, the shared index, or a ticket
    /// brought along (delisted apps have no public listing to show).
    private var iconURL: URL? { app.iconURL ?? store.localArtwork(app.id) }
    /// True when the latest Store listing targets iOS/iPadOS and requires a newer OS
    /// than the current device, signaling the user to pick an older build from Version History.
    private var requiresNewerSystem: Bool {
        let platform = store.settings.store.platform
        guard platform == .iOS || platform == .iPadOS else { return false }
        let minOS = app.minimumOS.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !minOS.isEmpty else { return false }
        return VersionOrder.isNewer(minOS, than: UIDevice.current.systemVersion)
    }
    private var storeURL: URL? { URL(string: "https://apps.apple.com/\(store.settings.store.country.lowercased())/app/id\(app.id)") }
    private var filtered: [AppVersion] {
        let source = dateQuery.range == nil ? versions : dateQuery.matches
        guard !versionSearch.isEmpty else { return source }
        _ = searchMetadataRevision
        return source.filter {
            displayVersion($0).localizedCaseInsensitiveContains(versionSearch) ||
            (versionInfo($0.id)?.bundleShortVersion?.localizedCaseInsensitiveContains(versionSearch) ?? false) ||
            $0.id.contains(versionSearch)
        }
    }
    private func versionInfo(_ id: String) -> VersionMetadata? { metadataBox.metadata[id] ?? dateQuery.values[id] }
    private func displayVersion(_ version: AppVersion) -> String {
        Self.displayVersion(version, info: versionInfo(version.id))
    }

    static func displayVersion(_ version: AppVersion, info: VersionMetadata?) -> String {
        guard let info else {
            return VersionService.sanitizedVersion(version.version, rejectingID: version.id)
        }
        let isLegacyUnseparated = info.bundleShortVersion == nil && (info.metadataSchema ?? 0) < VersionMetadata.currentSchema
        if isLegacyUnseparated && VersionService.versionPreference(version.version, rejectingID: version.id) >= 2 {
            return VersionService.preferredVersion(version.version, over: info.version, rejectingID: version.id)
        }
        return VersionService.preferredVersion(info.version, over: version.version, rejectingID: version.id)
    }

    static func isLegacyStaleFallback(_ version: String, versionID: String, schema: Int?, released: Date?,
                                      appVersion: String, in list: [AppVersion], cachedMetadata: [String: VersionMetadata],
                                      rowIndex: Int? = nil) -> Bool {
        let level = schema ?? 0
        if version == AppVersion.unknown, level < VersionMetadata.currentSchema {
            return true
        }
        return level < 2 &&
        VersionService.versionPreference(version, rejectingID: versionID) < 2 &&
        VersionService.isLikelyStaleLatestFallback(
            version, versionID: versionID, appVersion: appVersion,
            versions: list, cachedMetadata: cachedMetadata,
            rowIndex: rowIndex, rowReleased: released
        )
    }

    static func reconciledMetadataEntry(
        incoming: VersionMetadata,
        version: AppVersion,
        rowIndex: Int?,
        currentMeta: VersionMetadata?,
        appVersion: String,
        versions: [AppVersion],
        cachedMetadata: [String: VersionMetadata],
        releaseNotes: [String: ReleaseNote],
        onUpgradeNumber: ((String) -> Void)? = nil
    ) -> (metadata: VersionMetadata, resolvedVersion: String?) {
        let versionID = version.id
        let incomingStale = isLegacyStaleFallback(incoming.version, versionID: versionID, schema: incoming.metadataSchema,
                                                  released: incoming.released, appVersion: appVersion,
                                                  in: versions, cachedMetadata: cachedMetadata, rowIndex: rowIndex)
        let incomingVersion = incomingStale ? AppVersion.unknown : incoming.version
        let rawRowVersion = version.version
        let rowStale = rowIndex != nil && VersionService.versionPreference(rawRowVersion, rejectingID: versionID) < 2 &&
            VersionService.isLikelyStaleLatestFallback(rawRowVersion, versionID: versionID, appVersion: appVersion,
                                                     versions: versions, cachedMetadata: cachedMetadata, rowIndex: rowIndex)
        let rowVersion = rowStale ? AppVersion.unknown : rawRowVersion
        let currentMetaStale = currentMeta.map {
            isLegacyStaleFallback($0.version, versionID: versionID, schema: $0.metadataSchema,
                                  released: $0.released, appVersion: appVersion,
                                  in: versions, cachedMetadata: cachedMetadata, rowIndex: rowIndex)
        } ?? false
        let currentMetaVersion = currentMetaStale ? AppVersion.unknown : (currentMeta?.version ?? AppVersion.unknown)

        let incomingIsLegacyUnseparated = incoming.bundleShortVersion == nil &&
            (incoming.metadataSchema ?? 0) < VersionMetadata.currentSchema
        let incomingPref = VersionService.versionPreference(incomingVersion, rejectingID: versionID)
        let rowPref = VersionService.versionPreference(rowVersion, rejectingID: versionID)
        let incomingMatchesRawBundle = incoming.bundleShortVersion == incomingVersion && incomingVersion != rowVersion

        var resolvedVersion: String
        if rowPref >= 2 && (incomingIsLegacyUnseparated || incomingMatchesRawBundle) && incomingPref >= 2 {
            resolvedVersion = rowVersion
        } else {
            resolvedVersion = VersionService.bestVersion([incomingVersion, currentMetaVersion, rowVersion], rejectingID: versionID)
        }
        let resolvedReleased = incoming.released ?? currentMeta?.released
        var updated = incoming
        if updated.bundleShortVersion == nil {
            updated.bundleShortVersion = currentMeta?.bundleShortVersion ??
                ((incomingIsLegacyUnseparated && rowPref >= 2 && incomingPref >= 2 && incomingVersion != rowVersion) ? incomingVersion : nil)
        }
        if updated.buildVersion == nil {
            updated.buildVersion = currentMeta?.buildVersion
        }
        if resolvedVersion != AppVersion.unknown,
           !releaseNotes.isEmpty,
           VersionService.versionPreference(resolvedVersion, rejectingID: versionID) < 2,
           let upgraded = VersionService.reconcileSingleWithReleaseNotes(
               versionID: versionID, rawVersion: resolvedVersion, released: resolvedReleased,
               versions: versions, metadata: cachedMetadata, notes: Array(releaseNotes.values),
               appVersion: appVersion, rowIndex: rowIndex
           ) {
            resolvedVersion = upgraded
            onUpgradeNumber?(upgraded)
        }
        updated.version = resolvedVersion != AppVersion.unknown ? resolvedVersion : (incomingStale ? AppVersion.unknown : incoming.version)
        var nextRowVersion: String?
        if rowIndex != nil {
            if resolvedVersion != AppVersion.unknown {
                let currentScore = VersionService.versionPreference(rawRowVersion, rejectingID: versionID)
                let resolvedScore = VersionService.versionPreference(resolvedVersion, rejectingID: versionID)
                if (resolvedScore > currentScore || rowVersion == AppVersion.unknown), rawRowVersion != resolvedVersion {
                    nextRowVersion = resolvedVersion
                }
            } else if rowStale, rawRowVersion != AppVersion.unknown {
                nextRowVersion = AppVersion.unknown
            }
        }
        return (updated, nextRowVersion)
    }

    private func reconcileVersionDisplay(_ incoming: VersionMetadata, for versionID: String) {
        let rowIndex = versions.firstIndex(where: { $0.id == versionID })
        let row = rowIndex.map { versions[$0] } ?? AppVersion(id: versionID, version: AppVersion.unknown, source: "")
        let platform = store.settings.store.platform
        let appID = app.id
        let outcome = Self.reconciledMetadataEntry(
            incoming: incoming,
            version: row,
            rowIndex: rowIndex,
            currentMeta: metadataBox.metadata[versionID],
            appVersion: app.version,
            versions: versions,
            cachedMetadata: metadataBox.metadata,
            releaseNotes: releaseNotes
        ) { upgraded in
            Task {
                await store.reconcileVersionNumber(
                    platform: platform, appID: appID, versionID: versionID,
                    version: upgraded, replaceStaleDotless: true
                )
            }
        }
        if metadataBox.metadata[versionID] != outcome.metadata {
            metadataBox.metadata[versionID] = outcome.metadata
        }
        if let rowIndex, let nextRowVersion = outcome.resolvedVersion, versions[rowIndex].version != nextRowVersion {
            versions[rowIndex].version = nextRowVersion
        }
    }

    private func reconcileWithReleaseNotes(persist: Bool = true) {
        guard !versions.isEmpty, !releaseNotes.isEmpty else { return }
        let updates = VersionService.reconcileWithReleaseNotes(
            versions: versions,
            metadata: metadataBox.metadata,
            notes: Array(releaseNotes.values),
            appVersion: app.version
        )
        guard !updates.isEmpty else { return }
        let platform = store.settings.store.platform
        let appID = app.id
        for update in updates {
            if let index = versions.firstIndex(where: { $0.id == update.id }) {
                versions[index].version = update.version
            }
            if var meta = metadataBox.metadata[update.id] {
                meta.version = update.version
                metadataBox.metadata[update.id] = meta
            }
            if persist {
                Task {
                    await store.reconcileVersionNumber(
                        platform: platform, appID: appID, versionID: update.id,
                        version: update.version, replaceStaleDotless: true
                    )
                }
            }
        }
        metadataBox.versionsSnapshot = versions
    }
    /// Lists from Apple carry only version IDs; each row then reads its own
    /// number and date. Other lists use what is already known.
    /// Apple's list needs a signed-in account; otherwise the public list is shown.
    private var usesApple: Bool { apple.active != nil }
    private var readsMetadata: Bool { usesApple && versionNote == nil && !metadataStopped }
    var body: some View {
        // A scroll view of drawn cards in a single flat LazyVStack, so screenshots run edge
        // to edge and long version histories recycle without nested lazy-container glitches.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                CardSection {
                    header.onScrolledUnderBar { headerObserver.scrolledAway = $0 }
                        .cardRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
                    if showsHeaderAccountRow {
                        headerAccountRow
                            .cardRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20))
                    }
                    infoStrip.cardRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
                }
                .padding(.bottom, requiresNewerSystem ? 16 : 24)
                if requiresNewerSystem {
                    let osLabel = UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
                    CardSection {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(UX.Fonts.value)
                                .foregroundStyle(UX.Semantic.warningText)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            Text("当前最新版需 \(osLabel) \(app.minimumOS) 或更高版本（本机为 \(osLabel) \(UIDevice.current.systemVersion)），建议从下方历史版本选择兼容旧版下载。")
                                .font(UX.Fonts.note.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .padding(.bottom, 24)
                }
                versionSection
                if !app.description.isEmpty {
                    let displayed = translatedDescription ?? app.description
                    let truncated = fullDescriptionHeight - collapsedDescriptionHeight > 2
                    CardSection {
                        Text(displayed).font(UX.Fonts.value)
                            .lineLimit(showDescription ? nil : 4).textSelection(.enabled)
                            .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if abs(collapsedDescriptionHeight - height) > 0.5 {
                                    collapsedDescriptionHeight = height
                                }
                            }
                            .background {
                                Text(displayed).font(UX.Fonts.value)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .accessibilityHidden(true)
                                    .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                        if abs(fullDescriptionHeight - height) > 0.5 {
                                            fullDescriptionHeight = height
                                        }
                                    }
                            }
                        let translates = TranslateButton.offered(for: app.description, translation: translatedDescription)
                        let showMore = !showDescription && truncated
                        if showMore || translates {
                            HStack {
                                if showMore {
                                    Button("更多") { withAnimation { showDescription = true } }
                                }
                                Spacer()
                                if translates {
                                    TranslateButton(text: app.description, translation: $translatedDescription)
                                        .accessibilityIdentifier("detail.description.translate")
                                }
                            }
                            .font(UX.Fonts.value).buttonStyle(.borderless)
                        }
                    } header: { sectionTitle("简介") }
                    .compatibleOnChange(of: translatedDescription) { value in
                        if value != nil, truncated { withAnimation { showDescription = true } }
                    }
                    .padding(.bottom, 24)
                }
                if !app.isDelisted {
                    CardSection {
                        if store.isFavorite(app) { PriceHistorySection(app: app) }
                        else {
                            Text("关注后会记录价格变化，降价或限免时提醒你。").font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText)
                        }
                        if !inAppPrices.isEmpty {
                            inAppPurchasesContent
                        }
                        NavigationLink { RegionPriceView(app: app) } label: {
                            HStack {
                                Label("多地区价格对比", systemImage: "globe")
                                Spacer()
                                DisclosureChevron()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("detail.regionPrices")
                    } header: { sectionTitle("价格") }
                    .padding(.bottom, 24)
                }
                CardSection {
                    if app.isDelisted { LabeledContent("商店状态", value: AppText.text("已下架")) }
                    if let installedVersionText {
                        LabeledContent("本机已装") {
                            Text(verbatim: installedVersionText).monospacedDigit()
                        }
                    }
                    if !app.displayCategory.isEmpty { LabeledContent("类别", value: app.displayCategory) }
                    if app.size > 0 { LabeledContent("大小", value: app.size.byteLabel) }
                    if !app.minimumOS.isEmpty {
                        LabeledContent("兼容性") {
                            Text("\(store.settings.store.platform.title) \(app.minimumOS) 或更高版本")
                                .monospacedDigit()
                                .foregroundStyle(requiresNewerSystem ? UX.Semantic.warningText : .secondary)
                        }
                    }
                    LabeledContent("价格", value: app.priceLabel)
                    LabeledContent("商店地区", value: store.settings.store.country)
                    if !app.bundleID.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("Bundle ID").foregroundStyle(UX.Palette.primaryText)
                            Spacer(minLength: 8)
                            Text(app.bundleID).font(.system(size: 13, design: .monospaced)).foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(1).minimumScaleFactor(0.5).multilineTextAlignment(.trailing)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { copy(app.bundleID) }
                    }
                    if let developer = extras?.developer, !developer.isEmpty { LabeledContent("开发者", value: developer) }
                    if let storeURL {
                        Link(destination: storeURL) { Label("在 App Store 中查看", systemImage: "arrow.up.forward.square") }
                    }
                } header: { sectionTitle("信息") }
                .padding(.bottom, developerApps.isEmpty ? 0 : 24)
                if !developerApps.isEmpty {
                    CardSection {
                        DeveloperAppsStrip(apps: developerApps)
                            .cardRowInsets(EdgeInsets())
                    } header: { sectionTitle(extras?.developer.isEmpty == false ? "更多来自 \(extras!.developer)" : "同一开发者的其他应用") }
                }
            }
            .labeledContentStyle(CardLabeledContentStyle())
            .readablePageWidth(720)
            .padding(.top, 8).padding(.bottom, 24)
        }
        .compatibleScrollPhaseTracking(scrollGate)
        .dismissKeyboardOnOutsideTap()
        .toolPage()
        .compatibleOnChange(of: versionSearch) { _ in versionPageLimit = 60 }
        .compatibleOnChange(of: versionsKey) { _ in scrollGate.reset() }
        .onDisappear { scrollGate.reset() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // App Store shows the small icon in the bar once the header is gone.
            ToolbarItem(placement: .principal) {
                DetailToolbarPrincipalIcon(observer: headerObserver, url: iconURL)
            }
        }
        .navigationDestination(isPresented: $showLogin) {
            LoginView(initialAccountID: reauthenticationID, onSignedIn: {
                reauthenticationID = nil
            })
        }
        .onDisappear { dateQuery.cancel() }
        .task {
            // Getting the app needs the signing runtime; load it while the page is read.
            if apple.active != nil { store.signer.prewarm() }
            guard autoStart, !autoStarted else { return }
            autoStarted = true
            if apple.active == nil { showLogin = true }
            else {
                store.triggerAppStoreAction(
                    for: app,
                    versionID: app.externalVersionID,
                    marketingVersion: app.version,
                    onEnqueued: reloadIfLicenseWasMissing
                )
            }
        }
        .task { await store.ensureOwnedLoaded() }
        .task(id: versionsKey) {
            // Coming back to the page (e.g. from the Downloads tab) keeps the
            // loaded list; only a new key or 刷新 fetches again.
            guard versionsKey != loadedVersionsKey else { return }
            dateQuery.clear()
            metadataBox.clear()
            metadataFailures = 0; metadataStopped = false
            versionPageLimit = 60
            let forced = reloadID != loadedReloadID
            // A different region, platform or account lists different versions.
            // The old rows stay (dimmed) until the new list replaces them, so the
            // page doesn't collapse and grow again.
            if !forced { versionsStale = !versions.isEmpty }
            let loaded = await fetchVersions(force: forced)
            if loaded { loadedVersionsKey = versionsKey; loadedReloadID = reloadID }
            else if versionsStale, !Task.isCancelled { versions = [] }
            if !Task.isCancelled { versionsStale = false }
        }
        .task(id: "notes-\(app.id)-\(store.settings.store.country)-\(reloadID)") {
            guard !LocalResources.isPreview, !app.isDelisted else { return }
            // The search region's page, else the account's, then CN fallback when overseas storefronts geo-redirect.
            var countries = [store.settings.store.country.uppercased()]
            if !countries.contains(store.watchCountry) { countries.append(store.watchCountry) }
            if !countries.contains("CN") { countries.append("CN") }
            let summary = await ReleaseNotesService.pageSummary(appID: app.id, countries: countries, force: reloadID > 0)
            guard !Task.isCancelled else { return }
            try? await scrollGate.waitUntilSettled()
            guard !Task.isCancelled else { return }
            releaseNotes = summary.notes
            inAppPrices = summary.inAppPrices
            metadataBox.releaseNotesSnapshot = summary.notes
            reconcileWithReleaseNotes()
        }
        .task(id: "detail-artwork-\(app.id)-\(apple.activeID ?? "")") {
            guard !LocalResources.isPreview, iconURL == nil else { return }
            await store.fetchDelistedDetailArtwork(for: app.id)
        }
        .task(id: "extras-\(app.id)-\(store.settings.store.platform.rawValue)-\(store.settings.store.country)") {
            // Demo data stays offline.
            guard !LocalResources.isPreview else { return }
            let found = try? await StoreService.listingExtras(id: app.id, country: store.settings.store.country,
                                                            platform: store.settings.store.platform)
            guard !Task.isCancelled else { return }
            extras = found; extrasLoaded = true
            if iconURL == nil, let art = found?.iconURL {
                store.backfillRemoteArtwork(art, for: app.id)
            }
            guard let developerID = found?.developerID else { developerApps = []; return }
            let apps = (try? await StoreService.developerApps(developerID, excluding: app.id, country: store.settings.store.country,
                                                             platform: store.settings.store.platform)) ?? []
            guard !Task.isCancelled else { return }
            developerApps = apps
            let devIcons = Dictionary(apps.compactMap { item in item.iconURL.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
            store.registerSharedArtwork(devIcons)
            IconCache.prefetch(apps.prefix(8).compactMap(\.iconURL), size: 76, scope: "dev-\(app.id)")
        }
    }
    /// Versions shown before “Show all”.
    static let collapsedVersions = 3
    static let releaseDateFormat = Date.FormatStyle.dateTime.year().month().day()
    static let versionRowInsets = EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20)
    private func sectionTitle(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title3.weight(.bold)).foregroundStyle(UX.Palette.primaryText).textCase(nil)
    }

    private var canClaimLicenseOnly: Bool {
        guard let activeID = apple.active?.id else { return false }
        return app.isFree
            && !app.isDelisted
            && claimedLicenseAccountID != activeID
            && !store.isOwned(app)
    }

    private func claimFreeLicenseOnly() {
        guard !claimingLicense, let activeID = apple.active?.id else { return }
        claimingLicense = true
        UX.feedback()
        Task {
            defer { claimingLicense = false }
            do {
                let newlyClaimed = try await store.claimFreeAppLicense(app)
                claimedLicenseAccountID = activeID
                UX.success()
                store.infoMessage = newlyClaimed
                    ? AppText.text("已添加到已购项目")
                    : AppText.text("此账号已拥有该应用")
                reloadIfLicenseWasMissing()
            } catch AppleAuthError.reauthenticationRequired {
                reauthenticationID = apple.activeID
                showLogin = true
            } catch AppleLoginError.verificationRequired {
                _ = await store.performVerification(retry: { claimFreeLicenseOnly() }, invokeRetryInline: false)
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    /// App Store product header: 118pt icon on the left, 2-line tail-truncated title +
    /// single deduplicated metadata line at top, and primary action row strictly flush
    /// with the icon's bottom edge.
    private var header: some View {
        let iconSize: CGFloat = narrowHeader ? 88 : 118
        return DetailHeaderLayout(spacing: narrowHeader ? 12 : 16, minVerticalGap: 8) {
            AppIcon(url: iconURL, size: iconSize)

            VStack(alignment: .leading, spacing: 4) {
                Text(app.name.isEmpty ? app.bundleID : app.name)
                    .font(.title3.weight(.bold))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)

                if app.isDelisted {
                    HStack(alignment: .center, spacing: 6) {
                        TagBadge(text: "已下架", tint: .orange)
                        copyAppIDButton
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(app.version.isEmpty ? "版本待查询" : AppVersionLabel.of(app.version))
                            .font(UX.Fonts.note.monospacedDigit())
                            .foregroundStyle(UX.Palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)
                            .accessibilityIdentifier("app.version")
                        Text("·")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Palette.tertiaryText)
                            .accessibilityHidden(true)
                        copyAppIDButton
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            HStack(alignment: .center, spacing: narrowHeader ? 6 : 8) {
                primaryButton
                Spacer(minLength: 0)
                if canClaimLicenseOnly || claimingLicense {
                    Button(action: claimFreeLicenseOnly) {
                        Group {
                            if claimingLicense {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "bag.badge.plus")
                                    .font(.title3)
                            }
                        }
                        .frame(width: 30, height: 30, alignment: .center)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(claimingLicense)
                    .accessibilityLabel("仅添加到已购")
                    .accessibilityIdentifier("detail.claim-license")
                }
                if let storeURL {
                    ShareLink(item: storeURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title3)
                            .offset(y: -3.5)
                            .frame(width: 30, height: 30, alignment: .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("分享商店链接")
                }
                Button {
                    let following = !store.isFavorite(app)
                    store.toggleFavorite(app); UX.feedback()
                    if following { store.infoMessage = AppText.text("已关注，有新版本、降价或下架时会提醒你") }
                } label: {
                    Image(systemName: store.isFavorite(app) ? "bell.fill" : "bell")
                        .font(.title3)
                        .compatibleSymbolReplacement()
                        .compatibleSymbolBounce(value: store.isFavorite(app))
                        .frame(width: 30, height: 30, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(store.isFavorite(app) ? AppText.text("取消关注") : AppText.text("关注应用"))
            }
        }
        .compatibleOnGeometryChange(for: Bool.self) { $0.size.width > 1 && $0.size.width < 320 } action: { isNarrow in
            if narrowHeader != isNarrow { narrowHeader = isNarrow }
        }
    }

    private var copyAppIDButton: some View {
        Button { copyAppID() } label: {
            HStack(spacing: 3) {
                Text("ID \(app.id)")
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .truncationMode(.tail)
                CopyFeedbackIcon(copied: copiedAppID, font: .caption, idleColor: .secondary)
            }
            .font(UX.Fonts.note)
            .foregroundStyle(UX.Palette.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("App ID \(app.id)，点按复制")
        .accessibilityIdentifier("app.copy-id")
    }

    private var activeAccountForHeader: AppleAccount? {
        apple.active
    }

    private var showsHeaderAccountRow: Bool {
        activeAccountForHeader != nil || otherAccountOwner != nil
    }

    @ViewBuilder
    private var accountSwitcherMenuItems: some View {
        ForEach(apple.accounts) { item in
            Button {
                UX.feedback()
                if item.needsReauthentication {
                    reauthenticationID = item.id
                    showLogin = true
                } else {
                    apple.select(item.id)
                }
            } label: {
                let entry = item.switcherMenuDisplay(nameOrder: store.settings.accountNameOrder)
                let isCurrent = !item.needsReauthentication && item.id == apple.activeID
                let useRegionBadge = store.settings.accountAvatarStyle == .regionCode
                Label {
                    Text(verbatim: entry.title)
                } icon: {
                    if item.needsReauthentication {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                    } else if useRegionBadge, let code = entry.regionCode, !code.isEmpty {
                        Image(uiImage: MenuRegionBadge.image(for: code, filled: isCurrent))
                    } else {
                        Image(systemName: isCurrent ? "checkmark" : "person.crop.circle")
                    }
                }
                if let subtitle = entry.subtitle {
                    Text(verbatim: subtitle)
                }
            }
        }
    }

    private func prewarmAccountMenuBadges() {
        if store.settings.accountAvatarStyle == .regionCode {
            MenuRegionBadge.prewarm(codes: apple.accounts.compactMap { StoreService.country(forStorefront: $0.storeFront) })
        }
    }

    /// Unified full-width account & other-account ownership row between header and info strip.
    @ViewBuilder
    private var headerAccountRow: some View {
        if let otherOwner = otherAccountOwner {
            mergedOtherOwnerRow(otherOwner, activeAccount: activeAccountForHeader)
        } else if let account = activeAccountForHeader {
            if apple.accounts.count > 1 {
                Menu {
                    accountSwitcherMenuItems
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.crop.circle")
                            .font(UX.Fonts.value)
                            .foregroundStyle(UX.Palette.secondaryText)
                        Text("使用 \(account.id)")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(UX.Palette.tertiaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(AppText.text("当前账号 \(account.id)，点按切换账号"))
                .accessibilityIdentifier("detail.switch-account")
                .onAppear { prewarmAccountMenuBadges() }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle")
                        .font(UX.Fonts.value)
                        .foregroundStyle(UX.Palette.secondaryText)
                    Text("使用 \(account.id)")
                        .font(UX.Fonts.note)
                        .foregroundStyle(UX.Palette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Installed copy from the existing pairing-channel list (same
    /// judgment as the list/detail buttons; no second scan).
    private var installedApp: NativeInstaller.InstalledApp? {
        store.installedApp(for: app)
    }

    private var installedVersionText: String? {
        guard let installed = installedApp,
              let ver = installed.version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ver.isEmpty else { return nil }
        return "v\(ver)"
    }

    private var otherAccountOwner: AppleAccount? {
        guard !store.isOwned(app) else { return nil }
        return store.otherAccountOwners(of: app.id).first
    }

    @ViewBuilder
    private func mergedOtherOwnerRow(_ owner: AppleAccount, activeAccount: AppleAccount?) -> some View {
        let countryCode = StoreService.country(forStorefront: owner.storeFront)
        let regionText = countryCode.map { "\(StoreRegions.flag($0)) \(StoreRegions.name($0))" }
        let ownerName = owner.displayName(order: store.settings.accountNameOrder)
        let label = regionText.map { AppText.text("已购于 \(ownerName)（\($0)）") }
            ?? AppText.text("已购于 \(ownerName)")
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(UX.Fonts.value)
                .foregroundStyle(UX.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: label)
                    .font(UX.Fonts.note)
                    .foregroundStyle(UX.Palette.primaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let activeAccount {
                    if apple.accounts.count > 1 {
                        Menu {
                            accountSwitcherMenuItems
                        } label: {
                            HStack(spacing: 3) {
                                Text("使用 \(activeAccount.id)")
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.caption2)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(AppText.text("当前账号 \(activeAccount.id)，点按切换账号"))
                        .accessibilityIdentifier("detail.switch-account")
                        .onAppear { prewarmAccountMenuBadges() }
                    } else {
                        Text("使用 \(activeAccount.id)")
                            .font(.caption2)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            Spacer(minLength: 8)
            Button("切换账号") {
                UX.feedback()
                apple.select(owner.id)
                if let code = countryCode?.uppercased(), !code.isEmpty,
                   store.settings.store.country.uppercased() != code {
                    store.settings.store.country = code
                }
            }
            .font(UX.Fonts.capsuleSemibold)
            .buttonStyle(.borderless)
            .fixedSize()
        }
        .accessibilityIdentifier("detail.other-owner-banner")
    }

    @ViewBuilder
    private var inAppPurchasesContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("App 内购买项目")
                .font(UX.Fonts.noteSemibold)
                .foregroundStyle(UX.Palette.secondaryText)
            ForEach(Array(inAppPrices.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: item.name)
                        .font(UX.Fonts.value)
                        .foregroundStyle(UX.Palette.primaryText)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(verbatim: item.text)
                        .font(UX.Fonts.value.monospacedDigit())
                        .foregroundStyle(UX.Palette.secondaryText)
                        .fixedSize()
                }
            }
        }
        .accessibilityIdentifier("detail.iap-list")
    }

    @ViewBuilder private var primaryButton: some View {
        if apple.active == nil {
            RowCapsule(title: "登录") { showLogin = true }
        } else {
            let owned = store.isOwned(app)
            StoreDownloadActionButton(
                app: app,
                versionID: app.externalVersionID,
                marketingVersion: app.version,
                idleTitle: owned ? "下载" : "获取",
                showsInstalledState: true,
                alignment: .center,
                minSlotHeight: 30,
                onEnqueued: reloadIfLicenseWasMissing
            )
            .contentShape(.contextMenuPreview, Capsule())
            .contextMenu {
                if canClaimLicenseOnly {
                    Button(action: claimFreeLicenseOnly) {
                        Label("仅添加到已购（不下载）", systemImage: "bag.badge.plus")
                    }
                }
            }
            .accessibilityIdentifier("detail.get")
        }
    }

    /// Info strip under the header. At most four equal cells so it always
    /// fits on one line; everything else is in the 信息 section below.
    private var infoStrip: some View {
        let items = Array(stripItems.prefix(4))
        return HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                items[index]
                if index < items.count - 1 { Divider().frame(height: 40) }
            }
        }
        .padding(.horizontal, 8)
    }

    private var stripItems: [InfoStripItem] {
        let platform = store.settings.store.platform
        var items: [InfoStripItem] = []
        if !app.isFree && !app.isDelisted && !app.price.isEmpty {
            items.append(InfoStripItem(caption: "价格", value: app.priceLabel, detail: store.settings.store.country))
        }
        if app.rating > 0 {
            items.append(InfoStripItem(caption: "评分", value: String(format: "%.1f", app.rating),
                                       detail: String(repeating: "★", count: max(0, min(5, Int(app.rating.rounded()))))))
        }
        if app.size > 0 {
            let parts = app.size.byteLabel.components(separatedBy: " ")
            items.append(InfoStripItem(caption: "大小", value: parts.first ?? app.size.byteLabel, detail: parts.count > 1 ? parts.last : nil))
        }
        if !app.minimumOS.isEmpty {
            items.append(InfoStripItem(caption: "兼容性", value: app.minimumOS + "+", detail: platform.title,
                                       valueColor: requiresNewerSystem ? UX.Semantic.warningText : .secondary))
        } else {
            items.append(InfoStripItem(caption: "平台", value: platform.title, symbol: platform.symbol))
        }
        if app.isDelisted {
            items.append(InfoStripItem(caption: "状态", value: AppText.text("已下架"), symbol: "archivebox"))
        } else if !app.displayCategory.isEmpty {
            items.append(InfoStripItem(caption: "类别", value: app.displayCategory, symbol: "square.grid.2x2"))
        }
        items.append(InfoStripItem(caption: "地区", value: store.settings.store.country, detail: AppText.text("商店")))
        return items
    }

    @ViewBuilder
    private func versionCardRow<Content: View>(first: Bool = false, last: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let cornerRadius = CardSection<EmptyView, EmptyView>.cornerRadius
        VStack(spacing: 0) {
            if !first { Divider().padding(.leading, 20) }
            content()
                .padding(Self.versionRowInsets)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .background(
            UX.Palette.card,
            in: CompatibleCardShape(top: first ? cornerRadius : 0, bottom: last ? cornerRadius : 0)
        )
        .padding(.horizontal, CardSection<EmptyView, EmptyView>.pageMargin)
    }

    @ViewBuilder private var versionSection: some View {
        let installedStoreVersionID = installedApp?.storeVersionID
        let matches: [AppVersion] = {
            let all = filtered
            guard let installedStoreVersionID,
                  let index = all.firstIndex(where: { $0.id == installedStoreVersionID }),
                  index > 0 else { return all }
            var reordered = all
            let installed = reordered.remove(at: index)
            reordered.insert(installed, at: 0)
            return reordered
        }()
        // Searching and date queries are paged too, never an eager full history.
        let expanded = showAllVersions || !versionSearch.isEmpty || dateQuery.range != nil
        let limit = expanded ? versionPageLimit : Self.collapsedVersions
        let showsEmptyState = !versions.isEmpty && matches.isEmpty && !dateQuery.running
        let showsLoadMore = expanded && matches.count > limit
        let showsExpandToggle = versionSearch.isEmpty && dateQuery.range == nil && matches.count > Self.collapsedVersions
        let showsNoHistory = versions.isEmpty && !versionsLoading && versionError == nil
        let platform = store.settings.store.platform
        let isVisualPreview = store.isVisualPreview
        let appID = app.id
        let allowMetadata = readsMetadata

        HStack(alignment: .firstTextBaseline) {
            sectionTitle("版本历史")
            Spacer()
            RefreshButton(busy: versionsLoading) { reloadID += 1 }
                .accessibilityIdentifier("detail.versions.refresh")
        }
        .padding(.horizontal, CardSection<EmptyView, EmptyView>.pageMargin + 20)
        .padding(.bottom, 10)

        if let versionError {
            versionCardRow(first: true) { InlineIssue(message: versionError) { reloadID += 1 } }
        }
        if let versionNote {
            versionCardRow(first: versionError == nil) {
                Label(versionNote, systemImage: "info.circle").font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
            }
        }
        if versions.count > 6 {
            versionCardRow(first: versionError == nil && versionNote == nil) { SearchInput(text: $versionSearch, placeholder: "筛选版本号或版本 ID") }
        }
        versionCardRow(first: versionError == nil && versionNote == nil && versions.count <= 6) { dateRangeControls }
        if versions.isEmpty && versionsLoading {
            // Placeholders where the rows will be, instead of a spinner row
            // that appears and disappears.
            ForEach(0..<3, id: \.self) { _ in
                versionCardRow { VersionRowSkeleton() }
            }
        }
        let visibleMatches = Array(matches.prefix(limit))
        let downloadedVersionIDs: Set<String> = Set(
            store.downloads.jobs.compactMap { job -> String? in
                guard job.status == .completed, job.app.id == app.id else { return nil }
                return job.app.externalVersionID
            }
        )
        let hasVersionFooter = showsLoadMore || showsExpandToggle || showsEmptyState || showsNoHistory
        ForEach(Array(visibleMatches.enumerated()), id: \.element.id) { index, version in
            let effectiveInfo = metadataBox.metadata[version.id] ?? dateQuery.values[version.id]
            let initialName = Self.displayVersion(version, info: effectiveInfo)
            let note = initialName != AppVersion.unknown ? releaseNotes[initialName] : nil
            versionCardRow(last: !hasVersionFooter && index == visibleMatches.count - 1) {
                VersionRowView(
                    store: store,
                    app: app,
                    version: version,
                    initialMetadata: effectiveInfo,
                    resolvedNote: note,
                    isInstalledVersion: installedStoreVersionID == version.id,
                    isDownloadedVersion: downloadedVersionIDs.contains(version.id),
                    cacheKey: VersionMetadataStore.key(platform: platform, appID: appID, versionID: version.id),
                    isVisualPreview: isVisualPreview,
                    translatedNote: translatedNotes[version.id],
                    readsMetadata: allowMetadata,
                    versionsKey: versionsKey,
                    versionsStale: versionsStale,
                    scrollGate: scrollGate,
                    metadataBox: metadataBox,
                    onTranslateNote: { translatedNotes[version.id] = $0 },
                    onCopy: { copy($0) },
                    onEnqueued: reloadIfLicenseWasMissing,
                    onVersionResolved: {
                        if !versionSearch.isEmpty { searchMetadataRevision &+= 1 }
                    },
                    onAuthFailure: { metadataStopped = true },
                    onFailure: {
                        metadataFailures += 1
                        if metadataFailures >= 5 { metadataStopped = true }
                    },
                    onSuccess: { metadataFailures = 0 }
                )
                .opacity(versionsStale ? 0.4 : 1)
                .disabled(versionsStale)
            }
        }
        if showsEmptyState {
            versionCardRow(last: !showsLoadMore && !showsExpandToggle) {
                Text(dateQuery.range != nil && dateQuery.incomplete ? LocalizedStringKey("尚未找到匹配版本，结果不完整。") : LocalizedStringKey("没有匹配的版本。"))
                    .font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText)
            }
        }
        if showsLoadMore {
            versionCardRow(last: !showsExpandToggle) {
                Button("加载更多版本") { versionPageLimit += 60 }
                    .accessibilityIdentifier("detail.versions.more")
                    .task(id: limit) {
                        // Lazy footer prefetches the next batch once scrolling settles.
                        do {
                            try await Task.sleep(nanoseconds: 80_000_000)
                            try await scrollGate.waitUntilSettled()
                        } catch { return }
                        if !Task.isCancelled && versionPageLimit == limit { versionPageLimit += 60 }
                    }
            }
        }
        if showsExpandToggle {
            versionCardRow(last: true) {
                Button {
                    withAnimation(.compatibleSnappy) { showAllVersions.toggle(); versionPageLimit = 60 }
                } label: {
                    HStack {
                        Text(showAllVersions ? LocalizedStringKey("收起") : LocalizedStringKey("展开版本列表（\(matches.count) 个版本）"))
                        Spacer()
                        Image(systemName: "chevron.right").rotationEffect(.degrees(showAllVersions ? 90 : 0))
                    }
                    .font(UX.Fonts.valueMedium)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("detail.versions.toggle")
            }
        }
        if showsNoHistory {
            versionCardRow(last: true) { Text("暂无历史版本").font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText) }
        }
        Color.clear.frame(height: 24)
    }

    /// One compact block: the filter, its action row and the live status stay
    /// visually grouped instead of becoming several separate card rows.
    @ViewBuilder private var dateRangeControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup(isExpanded: $dateFilterExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(spacing: 0) {
                        dateField("开始日期", selection: $dateFrom, id: "detail.versions.date.from")
                        Divider()
                        dateField("结束日期", selection: $dateThrough, id: "detail.versions.date.through")
                    }
                    dateActionRow
                    Text("首次查询需逐个读取版本日期，可取消；只为显示的结果加载图标。包内日期可能与商店发布日期不同。")
                        .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 10)
            } label: {
                Text("按日期范围筛选").font(UX.Fonts.valueMedium)
            }
            if let range = dateQuery.range { dateStatus(range) }
        }
    }

    private var canStartDateQuery: Bool {
        !versionsLoading && !versionsStale && !versions.isEmpty &&
            VersionDateRange(from: dateFrom, through: dateThrough) != nil
    }

    /// Label on the left, the system's compact date field on the right, so both
    /// fields line up whatever the language or text size.
    private func dateField(_ title: LocalizedStringKey, selection: Binding<Date>, id: String) -> some View {
        let picker = DatePicker("", selection: selection, displayedComponents: .date)
            .labelsHidden()
            .datePickerStyle(.compact)
            .accessibilityIdentifier(id)
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                // A wide date beside a large label would otherwise be clipped.
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(UX.Fonts.value)
                    picker
                }
            } else {
                HStack(spacing: 12) {
                    Text(title).font(UX.Fonts.value)
                    Spacer(minLength: 8)
                    picker
                }
            }
        }
        .frame(minHeight: 38)
    }

    private var dateActionRow: some View {
        let search = Button { startDateQuery() } label: {
            Text("查询")
                .font(UX.Fonts.valueSemibold)
                .foregroundStyle(UX.tint)
                .padding(.horizontal, 18)
                .frame(minHeight: 32)
                .background(Color(.tertiarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canStartDateQuery)
        .opacity(canStartDateQuery ? 1 : 0.4)
        .accessibilityIdentifier("detail.versions.date.search")
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    search
                    dateSecondaryActions
                }
            } else {
                HStack(spacing: 16) {
                    search
                    Spacer(minLength: 0)
                    dateSecondaryActions
                }
            }
        }
    }

    @ViewBuilder private var dateSecondaryActions: some View {
        if dateQuery.running {
            Button("取消查询") { dateQuery.cancel() }
                .font(UX.Fonts.value)
                .accessibilityIdentifier("detail.versions.date.cancel")
        }
        if dateQuery.range != nil {
            Button("清除筛选") { dateQuery.clear(); versionPageLimit = 60 }
                .font(UX.Fonts.value)
                .accessibilityIdentifier("detail.versions.date.clear")
        }
    }

    /// Range, progress and any caveat share one panel so an incomplete scan
    /// reads as one state instead of a stack of unrelated lines.
    private func dateStatus(_ range: VersionDateRange) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("查询范围：\(range.start.formatted(date: .abbreviated, time: .omitted)) — \(range.endExclusive.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted))")
                    .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if dateQuery.running { ProgressView().controlSize(.small) }
            }
            Text("已检查 \(dateQuery.checked) / \(dateQuery.total) 个版本，找到 \(dateQuery.matches.count) 个")
                .font(.footnote.monospacedDigit().weight(.medium))
                .accessibilityIdentifier("detail.versions.date.progress")
            if dateQuery.incomplete {
                Label("结果尚不完整：\(dateQuery.unknown) 个日期未知，\(dateQuery.total - dateQuery.checked) 个尚未检查。",
                      systemImage: "exclamationmark.circle")
                    .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if dateQuery.stoppedForAccount {
                Label("账号验证失效，查询已停止。请重新登录后重试。",
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemFill).opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func startDateQuery() {
        guard let range = VersionDateRange(from: dateFrom, through: dateThrough) else { return }
        versionPageLimit = 60
        var cached = dateQuery.values.merging(metadataBox.metadata) { _, row in row }
        for version in versions {
            if !readsMetadata, cached[version.id] == nil {
                cached[version.id] = VersionMetadata(version: version.version, released: nil)
            } else if var existing = cached[version.id] {
                let better = VersionService.preferredVersion(version.version, over: existing.version, rejectingID: version.id)
                if better != existing.version {
                    existing.version = better
                    cached[version.id] = existing
                }
            }
        }
        dateQuery.start(versions: versions, range: range, cached: cached,
                        notes: releaseNotes.compactMapValues(\.date)) { version in
            guard readsMetadata else { throw RemoteZip.Failure.notFound }
            return try await store.versionMetadata(app: app, versionID: version.id,
                                                   includingIcon: false,
                                                   knownVersion: version.version,
                                                   knownVersions: versions)
        }
    }

    private func copy(_ text: String) { UIPasteboard.general.string = text; store.infoMessage = AppText.text("已复制到剪贴板"); UX.feedback() }

    private func copyAppID() {
        UIPasteboard.general.string = app.id
        UX.feedback()
        copyResetTask?.cancel()
        withAnimation(UX.Motion.interactive(reduceMotion)) { copiedAppID = true }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            withAnimation(UX.Motion.interactive(reduceMotion)) { copiedAppID = false }
        }
    }
    /// Returns whether the list was loaded. The previous list stays visible
    /// until the new one arrives.
    @discardableResult
    private func fetchVersions(force: Bool) async -> Bool {
        // An earlier error stays until this attempt settles, instead of
        // disappearing and coming back.
        let loadID = UUID(); versionsLoadID = loadID
        versionsLoading = true
        defer { if versionsLoadID == loadID { versionsLoading = false } }
        do {
            var result: [AppVersion]
            do {
                let hadLicenseRetry = retryOfficialAfterLicense
                retryOfficialAfterLicense = false
                do {
                    result = try await store.loadVersions(for: app, force: force || hadLicenseRetry, official: usesApple)
                } catch is AppleLicenseError where hadLicenseRetry && usesApple {
                    // Entitlement propagation can briefly lag behind free-app acquisition; retry once.
                    try await Task.sleep(nanoseconds: 1_200_000_000)
                    try Task.checkCancellation()
                    result = try await store.loadVersions(for: app, force: true, official: usesApple)
                }
                versionNote = nil
            } catch let licenseError as AppleLicenseError {
                // Not got by this account yet: show public versions if available,
                // otherwise surface the real license error instead of a misleading
                // third-party "turn on Apple version list" message.
                if let publicVersions = try? await store.loadVersions(for: app, force: force, official: false),
                   !publicVersions.isEmpty {
                    result = publicVersions
                    versionNote = AppText.text("此账号还没有获取这个应用，下面是公开的版本资料。获取后可查看完整列表。")
                } else {
                    throw licenseError
                }
            } catch {
                if usesApple, let publicVersions = try? await store.loadVersions(for: app, force: force, official: false), !publicVersions.isEmpty {
                    result = publicVersions
                    versionNote = AppText.text("Apple 版本服务暂时未返回，已为你显示公开版本列表。可稍后点击刷新重试。")
                } else {
                    throw error
                }
            }
            try Task.checkCancellation()
            var sanitizedResult = result
            if versionsStale { showAllVersions = false }
            if force { metadataStopped = false; metadataFailures = 0 }
            let cached = await store.cachedVersionMetadata(app: app, versionIDs: sanitizedResult.map(\.id))
            try Task.checkCancellation()
            let platform = store.settings.store.platform
            if iconURL == nil {
                let iconReadyIDs = sanitizedResult.map(\.id).filter { cached[$0]?.iconAvailable == true }
                if !iconReadyIDs.isEmpty {
                    store.promoteCachedVersionIconIfNeeded(appID: app.id, platform: platform, versionIDs: iconReadyIDs)
                }
            }
            let currentApp = self.app
            for index in sanitizedResult.indices {
                let rowID = sanitizedResult[index].id
                let rawVersion = sanitizedResult[index].version
                if VersionService.versionPreference(rawVersion, rejectingID: rowID) < 2,
                   VersionService.isLikelyStaleLatestFallback(
                       rawVersion, versionID: rowID, appVersion: currentApp.version,
                       versions: sanitizedResult, cachedMetadata: cached, rowIndex: index
                   ) {
                    sanitizedResult[index].version = AppVersion.unknown
                    Task {
                        await store.reconcileVersionNumber(
                            platform: platform, appID: currentApp.id, versionID: rowID,
                            version: AppVersion.unknown, replaceStaleDotless: true
                        )
                    }
                }
            }
            versions = sanitizedResult; versionError = nil
            metadataBox.replaceAll([:])
            metadataBox.versionsSnapshot = sanitizedResult
            metadataBox.releaseNotesSnapshot = releaseNotes
            let rowVersions = Dictionary(sanitizedResult.map { ($0.id, $0.version) }, uniquingKeysWith: { first, _ in first })
            let rowIndices = Dictionary(sanitizedResult.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (id, entry) in cached {
                let rowIndex = rowIndices[id]
                if Self.isLegacyStaleFallback(entry.version, versionID: id, schema: entry.metadataSchema,
                                              released: entry.released, appVersion: currentApp.version,
                                              in: sanitizedResult, cachedMetadata: cached,
                                              rowIndex: rowIndex) {
                    continue
                }
                reconcileVersionDisplay(entry, for: id)
                if let rowVersion = rowVersions[id],
                   VersionService.versionPreference(rowVersion, rejectingID: id) >
                   VersionService.versionPreference(entry.version, rejectingID: id) {
                    Task { await store.reconcileVersionNumber(platform: platform, appID: currentApp.id, versionID: id, version: rowVersion) }
                }
            }
            reconcileWithReleaseNotes()
            metadataBox.versionsSnapshot = versions
            return true
        } catch is CancellationError { }
        catch AppleAuthError.reauthenticationRequired {
            if !Task.isCancelled {
                reauthenticationID = apple.activeID
                showLogin = true
            }
        }
        catch AppleLoginError.verificationRequired {
            if !Task.isCancelled {
                let silentlyVerified = await store.performVerification(
                    retry: { reloadID += 1 },
                    invokeRetryInline: false
                )
                if silentlyVerified, !Task.isCancelled {
                    reloadID += 1
                }
            }
        }
        catch {
            if !Task.isCancelled {
                let message = error.localizedDescription
                if error is VersionListUnavailableError || error is AppleLicenseError {
                    versionError = message
                } else if let tool = error as? ToolError, case .message(let text) = tool {
                    versionError = text
                } else {
                    versionError = AppErrorMessage.forSearch(error)
                }
            }
        }
        return false
    }
    /// A download claims a free app's license, so a list that failed for
    /// lack of one can load now.
    private func reloadIfLicenseWasMissing() {
        if versionNote != nil || versionError == AppleLicenseError.notOwned.errorDescription {
            store.invalidateOfficialVersionCache(for: app.id)
            retryOfficialAfterLicense = true
            reloadID += 1
        }
    }

}

/// Where a version row will be while the list loads.
private struct VersionRowSkeleton: View {
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(width: 110, height: 15)
                RoundedRectangle(cornerRadius: 4).fill(Color(.quaternarySystemFill)).frame(width: 170, height: 11)
            }
            Spacer(minLength: 8)
            Capsule().fill(Color(.tertiarySystemFill)).frame(width: 74, height: 30)
        }
        .monochromeShimmer()
        .padding(.vertical, 2)
        .accessibilityHidden(true)
    }
}

/// A titled group of rows on a rounded card, like an inset grouped list
/// section, or (plain) content straight on the page.
struct CardSection<Content: View, Header: View>: View {
    static var pageMargin: CGFloat { 16 }
    static var cornerRadius: CGFloat {
        if #available(iOS 26, *) { return 26 }
        return 10
    }
    var plain = false
    @ViewBuilder var content: Content
    @ViewBuilder var header: Header
    init(plain: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
        self.plain = plain; self.content = content(); self.header = header()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header.padding(.horizontal, Self.pageMargin + 20)
            if plain { content } else {
                _VariadicView.Tree(CardRows()) { content }
                    .labeledContentStyle(CardLabeledContentStyle())
                    .background(UX.Palette.card,
                                in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                    .padding(.horizontal, Self.pageMargin)
            }
        }
    }
}
extension CardSection where Header == EmptyView {
    init(plain: Bool = false, @ViewBuilder content: () -> Content) {
        self.init(plain: plain, content: content) { EmptyView() }
    }
}

private struct CardRowInsetsKey: _ViewTraitKey {
    static var defaultValue: EdgeInsets? { nil }
}
extension View {
    /// Padding of this row inside a card (default: as in a list row).
    func cardRowInsets(_ insets: EdgeInsets) -> some View { _trait(CardRowInsetsKey.self, insets) }
}

/// Rows of a card with hairlines between them.
private struct CardRows: _VariadicView_UnaryViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                child
                    .padding(child[CardRowInsetsKey.self] ?? EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                if child.id != last { Divider().padding(.leading, 20) }
            }
        }
    }
}

/// Label on the left, value on the right, as in a list.
private struct CardLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label.foregroundStyle(UX.Palette.primaryText)
            Spacer(minLength: 12)
            configuration.content.foregroundStyle(UX.Palette.secondaryText).multilineTextAlignment(.trailing)
        }
    }
}

/// Small cards for the developer's other apps, opening their own pages.
private struct DeveloperAppsStrip: View {
    let apps: [StoreApp]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(apps) { app in
                    NavigationLink { AppDetailView(app: app) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            AppIcon(url: app.iconURL, size: 76)
                            Text(app.name).font(UX.Fonts.capsuleMedium).foregroundStyle(UX.Palette.primaryText)
                                .lineLimit(2).multilineTextAlignment(.leading)
                            if !app.displayCategory.isEmpty {
                                Text(app.displayCategory).font(.caption2).foregroundStyle(UX.Palette.secondaryText).lineLimit(1)
                            }
                        }
                        .frame(width: 84, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .compatibleScrollTargetLayout()
            .legacyHorizontalPadding(20)
            .padding(.vertical, 16)
        }
        .compatibleHorizontalScrollMargins(20)
        .compatibleViewAlignedScrolling()
        .clipShape(RoundedRectangle(cornerRadius: CardSection<EmptyView, EmptyView>.cornerRadius, style: .continuous))
        .accessibilityIdentifier("detail.developer-apps")
    }
}

@MainActor
private final class DetailHeaderScrollObserver: ObservableObject {
    @Published var scrolledAway = false
}

private struct DetailToolbarPrincipalIcon: View {
    @ObservedObject var observer: DetailHeaderScrollObserver
    let url: URL?

    var body: some View {
        AppIcon(url: url, size: 30)
            .opacity(observer.scrolledAway ? 1 : 0)
            .animation(.easeInOut(duration: 0.18), value: observer.scrolledAway)
            .accessibilityHidden(true)
    }
}

@MainActor
private final class VersionMetadataBox: ObservableObject {
    var metadata: [String: VersionMetadata] = [:]
    var versionsSnapshot: [AppVersion] = []
    var releaseNotesSnapshot: [String: ReleaseNote] = [:]

    func clear() {
        metadata.removeAll()
        versionsSnapshot.removeAll()
    }

    func replaceAll(_ values: [String: VersionMetadata]) {
        metadata = values
    }
}

@MainActor
private final class VersionScrollGate: ObservableObject {
    private var activeScroll = false
    private var settleTask: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    var isScrolling: Bool { activeScroll || settleTask != nil }

    func setScrolling(_ active: Bool) {
        if active {
            activeScroll = true
            settleTask?.cancel()
            settleTask = nil
        } else {
            activeScroll = false
            settleTask?.cancel()
            settleTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                self?.releaseWaiters()
            }
        }
    }

    func reset() {
        activeScroll = false
        settleTask?.cancel()
        releaseWaiters()
    }

    func waitUntilSettled() async throws {
        try Task.checkCancellation()
        guard isScrolling else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isScrolling {
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id)
            }
        }
    }

    private func releaseWaiters() {
        settleTask = nil
        guard !activeScroll else { return }
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume() }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }
}

private extension View {
    @ViewBuilder
    func compatibleScrollPhaseTracking(_ gate: VersionScrollGate) -> some View {
        if #available(iOS 18, *) {
            onScrollPhaseChange { _, phase in
                gate.setScrolling(phase == .interacting || phase == .tracking || phase == .decelerating)
            }
        } else {
            self
        }
    }
}

/// Isolates loading spinner, metadata state, and thumbnail state to a single row so
/// loading uncached version entries never invalidates `AppDetailView` or sibling rows.
private struct VersionRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let store: ToolStore
    let app: StoreApp
    let version: AppVersion
    let initialMetadata: VersionMetadata?
    let resolvedNote: ReleaseNote?
    let isInstalledVersion: Bool
    let isDownloadedVersion: Bool
    let cacheKey: String
    let isVisualPreview: Bool
    let translatedNote: String?
    let readsMetadata: Bool
    let versionsKey: String
    let versionsStale: Bool
    let scrollGate: VersionScrollGate
    let metadataBox: VersionMetadataBox
    let onTranslateNote: (String?) -> Void
    let onCopy: (String) -> Void
    let onEnqueued: () -> Void
    let onVersionResolved: () -> Void
    let onAuthFailure: () -> Void
    let onFailure: () -> Void
    let onSuccess: () -> Void

    @State private var liveMetadata: VersionMetadata?
    @State private var isLoading = false
    @State private var loadedContext = ""

    var body: some View {
        let info = (loadedContext == versionsKey ? liveMetadata : nil) ?? initialMetadata
        let name = AppDetailView.displayVersion(version, info: info)
        let known = name != AppVersion.unknown
        let reading = !known && isLoading
        let note = known ? (resolvedNote ?? metadataBox.releaseNotesSnapshot[name]) : nil
        let date = (info?.released ?? note?.date)?.formatted(AppDetailView.releaseDateFormat)
        let size = info?.packageSize.map { $0.byteLabel }
        let readingSize = size == nil && isLoading

        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { headerContent(name: name, known: known, reading: reading) }
                } else {
                    // Use .center alignment instead of .firstTextBaseline: aligning a morphing
                    // capsule/ring button by text baseline inside a LazyVStack forces baseline
                    // resolution through the action button's internal layout and trips iOS 27.2 beta.
                    HStack(alignment: .center, spacing: 12) { headerContent(name: name, known: known, reading: reading) }
                }
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) { factsContent(date: date, size: size, readingSize: readingSize) }
                        .font(.caption.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText)
                    VStack(alignment: .leading, spacing: 4) { idNotesContent() }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 12) { factsContent(date: date, size: size, readingSize: readingSize) }
                        .font(.caption.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText)
                    HStack(alignment: .firstTextBaseline, spacing: 8) { idNotesContent() }
                }
                if let note, !note.text.isEmpty {
                    Text(translatedNote ?? note.text).font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if TranslateButton.offered(for: note.text, translation: translatedNote) {
                        TranslateButton(text: note.text, translation: Binding(
                            get: { translatedNote }, set: { onTranslateNote($0) }))
                            .font(UX.Fonts.capsuleMedium).buttonStyle(.borderless)
                            .accessibilityIdentifier("detail.version.translate." + version.id)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .transaction { $0.animation = nil }
        .contextMenu {
            if known {
                Button("复制版本号", systemImage: "number") { onCopy(name) }
                    .accessibilityIdentifier("detail.version.copy-number." + version.id)
            }
            Button("复制版本 ID", systemImage: "doc.on.doc") { onCopy(version.id) }
                .accessibilityIdentifier("detail.version.copy-id." + version.id)
        }
        .task(id: "\(version.id)-\(versionsKey)-\(readsMetadata)-\(versionsStale)") {
            await loadMetadataIfNeeded()
        }
    }

    @ViewBuilder
    private func headerContent(name: String, known: Bool, reading: Bool) -> some View {
        HStack(spacing: 6) {
            Text(known ? AppVersionLabel.of(name) : reading ? "v0.0.0" : "未知版本")
                .font(UX.Fonts.bodySemibold)
                .redacted(reason: reading ? .placeholder : [])
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
            if isInstalledVersion {
                TagBadge(text: "本机已装", tint: UX.tint, flexibleWidth: true)
                    .layoutPriority(1)
            } else if isDownloadedVersion {
                TagBadge(text: "已下载", tint: .green, flexibleWidth: true)
                    .layoutPriority(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("detail.version.number." + version.id)
        StoreDownloadActionButton(
            app: app,
            versionID: version.id,
            marketingVersion: known ? name : nil,
            idleTitle: "下载",
            showsInstalledState: true,
            isVersionRow: true,
            alignment: .center,
            idleAccessibilityLabel: known ? AppText.text("下载版本 \(name)") : AppText.text("下载版本 ID \(version.id)"),
            onEnqueued: onEnqueued
        )
        .layoutPriority(1)
    }

    @ViewBuilder
    private func factsContent(date: String?, size: String?, readingSize: Bool) -> some View {
        if let date {
            Text(LocalizedStringKey("\(date)"))
                .accessibilityIdentifier("detail.version.date." + version.id)
        }
        Text(verbatim: size ?? (readingSize ? "000 MB" : "—"))
            .redacted(reason: readingSize ? .placeholder : [])
            .accessibilityLabel(Text("安装包大小") + Text(verbatim: " " + (size ?? "—")))
            .accessibilityIdentifier("detail.version.size." + version.id)
    }

    @ViewBuilder
    private func idNotesContent() -> some View {
        Text("版本 ID \(version.id)")
            .font(.caption.monospacedDigit()).foregroundStyle(UX.Palette.tertiaryText)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1.0 : 0.85)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("detail.version.id." + version.id)
    }

    private static func needsMetadataLoad(
        version: AppVersion,
        info: VersionMetadata?
    ) -> Bool {
        guard let info else { return true }
        if info.packageSize == nil { return true }
        let pref = VersionService.versionPreference(info.version, rejectingID: version.id)
        return pref < 2 && info.ticketChecked != true
    }

    private func applyResolved(_ incoming: VersionMetadata, notifySearch: Bool) {
        let versions = metadataBox.versionsSnapshot
        let rowIndex = versions.firstIndex(where: { $0.id == version.id })
        let platform = store.settings.store.platform
        let appID = app.id
        let outcome = AppDetailView.reconciledMetadataEntry(
            incoming: incoming,
            version: version,
            rowIndex: rowIndex,
            currentMeta: metadataBox.metadata[version.id],
            appVersion: app.version,
            versions: versions,
            cachedMetadata: metadataBox.metadata,
            releaseNotes: metadataBox.releaseNotesSnapshot
        ) { upgraded in
            Task {
                await store.reconcileVersionNumber(
                    platform: platform, appID: appID, versionID: version.id,
                    version: upgraded, replaceStaleDotless: true
                )
            }
        }
        metadataBox.metadata[version.id] = outcome.metadata
        if liveMetadata != outcome.metadata {
            liveMetadata = outcome.metadata
        }
        if notifySearch { onVersionResolved() }
    }

    private func loadMetadataIfNeeded() async {
        if loadedContext != versionsKey {
            liveMetadata = nil
            isLoading = false
            loadedContext = versionsKey
        }
        guard readsMetadata, !versionsStale else { return }
        let currentInfo = liveMetadata ?? metadataBox.metadata[version.id] ?? initialMetadata
        guard Self.needsMetadataLoad(
            version: version, info: currentInfo
        ) else {
            if liveMetadata == nil, let currentInfo { liveMetadata = currentInfo }
            return
        }
        // Let fast-scrolled rows pass untouched and wait until active scrolling stops.
        do {
            try await Task.sleep(nanoseconds: 180_000_000)
            try await scrollGate.waitUntilSettled()
        } catch {
            return
        }
        guard !Task.isCancelled, !versionsStale else { return }
        if let satisfied = await store.cachedSatisfiedVersionMetadata(
            app: app, versionID: version.id, requiringIcon: false
        ) {
            guard !Task.isCancelled else { return }
            applyResolved(satisfied, notifySearch: false)
            return
        }
        let latestInfo = liveMetadata ?? metadataBox.metadata[version.id] ?? initialMetadata
        guard !Task.isCancelled,
              Self.needsMetadataLoad(
                  version: version, info: latestInfo
              ) else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let value = try await store.versionMetadata(
                app: app,
                versionID: version.id,
                includingIcon: false,
                knownVersion: version.version,
                knownVersions: metadataBox.versionsSnapshot
            ) { partial in
                guard !Task.isCancelled else { return }
                applyResolved(partial, notifySearch: false)
            }
            guard !Task.isCancelled else { return }
            applyResolved(value, notifySearch: true)
            onSuccess()
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            if error is AppleAuthError || error is AppleLoginError {
                onAuthFailure()
                return
            }
            onFailure()
        }
    }
}
