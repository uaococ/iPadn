import Foundation
import Combine
import SwiftUI
import UIKit
import UserNotifications

struct SearchHistoryItem: Codable, Identifiable {
    var id: String { term }
    var term: String
    var count: Int
    var lastUsed: Date
}

/// Settings, followed apps, and full portable Apple account sessions (including cookies,
/// tokens, passwords, device GUID, and StoreProof records) in one file,
/// to carry over before changing signing certificates or switching devices.
struct AppBackup: Codable {
    static let currentFormat = 3
    var format = AppBackup.currentFormat
    var app = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    var created = Date()
    var settings: ToolSettings
    var favorites: [StoreApp]
    var watch: [String: WatchRecord]
    var keptVersions: [String: String]
    var searchHistory: [SearchHistoryItem]
    /// v3 full portable Apple account entries including cookies, tokens, DSIDs, and passwords.
    var accountSessions: [AccountSessionEntry]? = nil
    var preferredActiveAccountID: String? = nil
    var deviceGUID: String? = nil
    var storeProofRecords: [String: StoreProofRecord]? = nil
    /// Optional custom account avatars (normalized account ID -> base64 PNG/JPEG).
    var accountAvatars: [String: String]? = nil

    var effectiveAccountEntries: [AccountSessionEntry] {
        accountSessions ?? []
    }

    var includesSensitiveCredentials: Bool {
        effectiveAccountEntries.contains(where: \.hasAnyCredential)
            || deviceGUID != nil
            || !(storeProofRecords?.isEmpty ?? true)
    }

    private enum CodingKeys: String, CodingKey {
        case format, app, created, settings, favorites, watch, keptVersions, searchHistory
        case accountSessions, preferredActiveAccountID, deviceGUID, storeProofRecords, accountAvatars
    }

    init(
        format: Int = AppBackup.currentFormat,
        app: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        created: Date = Date(),
        settings: ToolSettings,
        favorites: [StoreApp],
        watch: [String: WatchRecord],
        keptVersions: [String: String],
        searchHistory: [SearchHistoryItem],
        accountSessions: [AccountSessionEntry]? = nil,
        preferredActiveAccountID: String? = nil,
        deviceGUID: String? = nil,
        storeProofRecords: [String: StoreProofRecord]? = nil,
        accountAvatars: [String: String]? = nil
    ) {
        self.format = format
        self.app = app
        self.created = created
        self.settings = settings
        self.favorites = favorites
        self.watch = watch
        self.keptVersions = keptVersions
        self.searchHistory = searchHistory
        self.accountSessions = accountSessions
        self.preferredActiveAccountID = preferredActiveAccountID
        self.deviceGUID = deviceGUID
        self.storeProofRecords = storeProofRecords
        self.accountAvatars = accountAvatars
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.format = try container.decode(Int.self, forKey: .format)
        self.app = try container.decodeIfPresent(String.self, forKey: .app) ?? ""
        self.created = try container.decodeIfPresent(Date.self, forKey: .created) ?? Date.distantPast
        self.settings = try container.decode(ToolSettings.self, forKey: .settings)
        self.favorites = try container.decodeIfPresent([StoreApp].self, forKey: .favorites) ?? []
        self.watch = try container.decodeIfPresent([String: WatchRecord].self, forKey: .watch) ?? [:]
        self.keptVersions = try container.decodeIfPresent([String: String].self, forKey: .keptVersions) ?? [:]
        self.searchHistory = try container.decodeIfPresent([SearchHistoryItem].self, forKey: .searchHistory) ?? []
        self.accountSessions = try container.decodeIfPresent([AccountSessionEntry].self, forKey: .accountSessions)
        self.preferredActiveAccountID = try container.decodeIfPresent(String.self, forKey: .preferredActiveAccountID)
        self.deviceGUID = try container.decodeIfPresent(String.self, forKey: .deviceGUID)
        self.storeProofRecords = try container.decodeIfPresent([String: StoreProofRecord].self, forKey: .storeProofRecords)
        self.accountAvatars = try container.decodeIfPresent([String: String].self, forKey: .accountAvatars)
    }

    static func decode(_ rawData: Data) throws -> AppBackup {
        let data = AccountProfileBackup.stripUTF8BOM(from: rawData)
        guard data.count <= AccountProfileBackup.maxImportBytes else {
            throw ToolError.message(AppText.text("备份文件过大，请确认它是有效的 iPadn 备份文件。"))
        }
        if EncryptedBackupEnvelope.isEncryptedEnvelope(data) {
            throw AccountBackupError.encryptedPasswordRequired
        }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let kind = object["kind"] as? String, ["encrypted", "vault", "secrets"].contains(kind.lowercased()) {
                throw AccountBackupError.encryptedUnsupported
            }
            if object["sealedBox"] != nil || object["cipher"] != nil {
                throw AccountBackupError.encryptedUnsupported
            }
            if let rawFormat = object["format"] as? Int, rawFormat > currentFormat {
                throw ToolError.message(AppText.text("这个备份来自更新版本的 iPadn，请先更新 iPadn。"))
            }
        }
        let decoder = AccountProfileBackup.makeFlexibleJSONDecoder()
        var backup: AppBackup
        do {
            backup = try decoder.decode(AppBackup.self, from: data)
        } catch let backupError as AccountBackupError {
            throw backupError
        } catch {
            throw ToolError.message(AppText.text("这不是有效的 iPadn 备份文件。"))
        }
        guard backup.format >= 1 else {
            throw ToolError.message(AppText.text("这不是有效的 iPadn 备份文件。"))
        }
        guard backup.format <= currentFormat else {
            throw ToolError.message(AppText.text("这个备份来自更新版本的 iPadn，请先更新 iPadn。"))
        }
        if let rawSessions = backup.accountSessions {
            let cleanSessions = try AccountBackupService.deduplicatedSessions(from: rawSessions)
            backup.accountSessions = cleanSessions.isEmpty ? nil : cleanSessions
        }
        let trimmedActive = backup.preferredActiveAccountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        backup.preferredActiveAccountID = trimmedActive?.isEmpty == true ? nil : trimmedActive
        backup.deviceGUID = AccountBackupService.normalizedDeviceGUID(backup.deviceGUID)
        backup.storeProofRecords = AccountBackupService.sanitizedStoreProofRecords(backup.storeProofRecords)
        return backup
    }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
    /// The backup's followed apps first, then the ones only this install has.
    static func merged(_ imported: [StoreApp], with existing: [StoreApp]) -> [StoreApp] {
        let ids = Set(imported.map(\.id))
        var seen = Set<String>()
        return (imported + existing.filter { !ids.contains($0.id) }).filter { seen.insert($0.id).inserted }
    }
}

struct UnifiedBackupPreview: Equatable {
    enum Source: Equatable {
        case unified
        case legacyAccountsOnly
    }

    let data: Data
    let source: Source
    let created: Date
    let favoritesCount: Int
    let accountEntries: [AccountSessionEntry]
    let newAccountEntries: [AccountSessionEntry]
    let existingAccountEntries: [AccountSessionEntry]
    let deviceGUID: String?
    let hasStoreProofs: Bool
    let wasEncrypted: Bool

    var includesSettingsAndFollowed: Bool { source == .unified }
    var duplicateAccountCount: Int { existingAccountEntries.count }
    var includesSensitiveCredentials: Bool {
        accountEntries.contains(where: \.hasAnyCredential) || deviceGUID != nil || hasStoreProofs
    }
    var credentialReadyCount: Int { accountEntries.filter(\.hasValidSession).count }
}

enum BackupInspectResult: Equatable {
    case ready(UnifiedBackupPreview)
    case needsPassword(Data)
}

struct UndoNotice: Identifiable {
    /// How long the undo stays offered.
    static let duration: TimeInterval = 5
    var id = UUID()
    var revision = 1
    var created = Date()
    let message: String
    let restore: (UndoNotice) -> Void
}

/// Stable identity of a bottom-bar page. `TabView` and `NavigationSplitView`
/// bind directly to `TabID`, while `selection` stays derived from the active
/// `tabOrder` for vector-icon indexing and legacy integer callers.
enum TabID: String, CaseIterable, Hashable, Sendable {
    case search, downloads, packages, purchased, accounts
}

enum AccountRoute: Hashable, Codable {
    case login
    case reauthenticate(String)
    case settings(SettingsView.Page)
    case installation
    case credentials
    case versionSource(UUID)
}

struct ExternalDownloadPrompt: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var displayURL: String {
        let raw = url.absoluteString
        return raw.count > 160 ? String(raw.prefix(157)) + "…" : raw
    }
}

@MainActor
final class AccountNavigation: ObservableObject {
    @Published var path = NavigationPath() {
        didSet {
            if path.isEmpty {
                routes.removeAll()
            } else if path.count < routes.count {
                routes = Array(routes.prefix(path.count))
            }
        }
    }
    private(set) var routes: [AccountRoute] = []

    func push(_ route: AccountRoute) {
        routes.append(route)
        path.append(route)
    }

    func setRoutes(_ newRoutes: [AccountRoute]) {
        var next = NavigationPath()
        for route in newRoutes { next.append(route) }
        routes = newRoutes
        path = next
    }

    func reset() {
        routes.removeAll()
        if !path.isEmpty { path = NavigationPath() }
    }

    func notePresented(_ route: AccountRoute) {
        guard path.count > 0 else { return }
        if routes.count == path.count {
            routes[routes.count - 1] = route
        } else if routes.count < path.count {
            routes.append(route)
        }
    }

    func removeRoutes(where predicate: (AccountRoute) -> Bool) {
        guard routes.contains(where: predicate) else { return }
        let kept = routes.filter { !predicate($0) }
        setRoutes(kept)
    }
}

@MainActor
final class TabState: ObservableObject {
    struct State: Equatable {
        var selection: Int = 0
        var id: TabID = .search
    }

    @Published private(set) var current = State()
    var selection: Int { current.selection }
    var id: TabID { current.id }

    /// User or code selected a tab: resolve against the live tab order so `id`
    /// and `selection` update atomically in a single `objectWillChange` broadcast.
    func select(_ target: TabID, in order: [TabID]) {
        let fallback: TabID = order.contains(.downloads) ? .downloads : (order.first ?? .search)
        let resolved = order.contains(target) ? target : fallback
        let nextIndex = order.firstIndex(of: resolved) ?? 0
        let next = State(selection: nextIndex, id: resolved)
        if current != next { current = next }
    }

    /// Legacy integer setter: maps a valid index in `order` to its `TabID`.
    func selectIndex(_ index: Int, in order: [TabID]) {
        guard order.indices.contains(index) else { return }
        select(order[index], in: order)
    }

    /// The tab order changed: keep the same page when possible.
    func reconcile(with order: [TabID]) {
        select(id, in: order)
    }
}

@MainActor
final class NoticeCenter: ObservableObject {
    @Published var infoMessage: String?
    @Published var undoNotice: UndoNotice?
}

/// Isolated search state so keystrokes and search results only re-render `SearchView`
/// instead of broadcasting `ToolStore.objectWillChange` to all observing views.
/// `searchHeaderRefreshing` (item 126) lives here too: the header spinner after
/// the region label is search-page state, set only by tap/account-triggered
/// search, never by pull-to-refresh.
@MainActor
final class SearchState: ObservableObject {
    @Published var searchText = ""
    @Published var searchError: String?
    @Published var lastSearchTerm = ""
    @Published var results: [StoreApp] = []
    @Published var localResults: [StoreApp] = []
    @Published var searching = false
    @Published var searchHeaderRefreshing = false
    @Published var hasSearched = false
    @Published var searchHistory: [SearchHistoryItem] = []
}

/// Isolated purchased-library state with an O(1) `ownedIDSet` lookup table so
/// `owned` artwork batches and history sync ticks only invalidate `PurchasedView`
/// and `AppDetailView`. Tina's purchased-row state lives here too:
/// `purchasedTapRefreshing` (item 125 header spinner) and `ownedListings`
/// (item 134 store version/size for purchased rows).
@MainActor
final class OwnedState: ObservableObject {
    var applyingArtworkOnly = false
    @Published var owned: [OwnedApp] = [] {
        didSet {
            ownedIDSet = Set(owned.map(\.id))
            if applyingArtworkOnly {
                ownedArtworkVersion &+= 1
            } else {
                ownedStructureVersion &+= 1
            }
        }
    }
    private(set) var ownedIDSet = Set<String>()
    private(set) var ownedStructureVersion = 0
    private(set) var ownedArtworkVersion = 0
    private(set) var ownedListedVersion = 0
    @Published var ownedRevision = UUID()
    @Published var ownedError: String?
    @Published var ownedLoading = false
    @Published var ownedListed: [String: Bool] = [:] {
        didSet { ownedListedVersion &+= 1 }
    }
    @Published var checkingListings = false
    @Published var purchasedTapRefreshing = false
    @Published var ownedListings: [String: StoreApp] = [:]
}

/// Isolated download-preparation state so tapping Download only invalidates
/// `StoreDownloadActionButton` instances instead of the entire app tree.
/// The installed-apps index (item 109, list buttons = detail-page standard)
/// lives here too: it drives those same buttons, and a refresh must not
/// broadcast through `ToolStore` to every page.
@MainActor
final class DownloadPrepState: ObservableObject {
    @Published var preparingDownloads: Set<ToolStore.DownloadTargetKey> = []
    @Published var resolvedLatestVersionIDs: [String: String] = [:]
    @Published var installedAppsByBundleID: [String: NativeInstaller.InstalledApp] = [:]
    @Published var installedAppsUpdatedAt: Date?
    /// Authoritative latest externalVersionIDs verified for the button
    /// judgment (2.4.6 item 1), keyed "country|platform|appID".
    @Published var verifiedLatestVersionIDs: [String: String] = [:]
}

/// Minimal chrome & root-presentation state observed by `iPadnApp` and `RootView`,
/// decoupling the root `TabView` hierarchy from high-frequency store/download/search state.
/// Only settings Tina kept are mirrored (`iPadNavigationStyle`); the deleted
/// Settings/presentation state Tina deleted is not revived here.
/// `installingJobIsUpdate` (item 122) and `navResetRevision` (item 123,
/// account switch pops every tab to its root) are root-presentation state.
@MainActor
final class AppChromeState: ObservableObject {
    @Published var iPadNavigationStyle: IPadNavigationStyle = .topAndSidebar
    @Published var externalDownloadPrompt: ExternalDownloadPrompt?
    @Published var verificationRequest: ToolStore.VerificationRequest?
    @Published var installingJob: DownloadJob?
    @Published var installingJobIsUpdate = false
    @Published var loginPrompt: ToolStore.LoginPrompt?
    @Published var navResetRevision = 0
    @Published var errorMessage: String? {
        didSet {
            if errorMessage == nil { errorAction = nil }
        }
    }
    @Published var errorAction: ToolStore.ErrorAction?

    func sync(from settings: ToolSettings) {
        if iPadNavigationStyle != settings.iPadNavigationStyle { iPadNavigationStyle = settings.iPadNavigationStyle }
    }
}

/// Deduplicated active-downloads badge counter so `RootView` only invalidates when
/// the integer badge count actually changes (not on every job mutation).
@MainActor
final class DownloadsBadgeState: ObservableObject {
    @Published private(set) var count: Int = 0
    private var cancellables = Set<AnyCancellable>()

    init(downloads: DownloadManager) {
        downloads.$jobs
            .map { jobs in jobs.filter { DownloadFilter.active.includes($0.status) }.count }
            .removeDuplicates()
            .sink { [weak self] next in
                guard let self, self.count != next else { return }
                self.count = next
            }
            .store(in: &cancellables)
    }
}

@MainActor
final class ToolStore: ObservableObject {
    let signer = SAPSigner()
    let versions = VersionService()
    let metadataStore = VersionMetadataStore()
    let downloads: DownloadManager
    let downloadsBadge: DownloadsBadgeState
    let searchState = SearchState()
    let ownedState = OwnedState()
    let downloadPrep = DownloadPrepState()
    let chrome = AppChromeState()
    let installation = InstallationService()
    lazy var apple = AppleService(signer: signer)
    @Published var settings: ToolSettings {
        didSet {
            chrome.sync(from: settings)
            let snapshot = settings
            cacheWrites.async { [weak self] in
                do {
                    let encoded = try JSONEncoder().encode(snapshot)
                    LocalResources.defaults.set(encoded, forKey: LocalResources.settings)
                } catch {
                    let message = AppText.text("设置保存失败：\(error.localizedDescription)")
                    Task { @MainActor [weak self] in self?.errorMessage = message }
                }
            }
            downloads.configure(settings)
            AccountAvatarStore.shared.defaultStyle = settings.accountAvatarStyle
            let validSourceIDs = Set(settings.versionSources.map(\.id))
            accountNav.removeRoutes { route in
                if case .versionSource(let id) = route { return !validSourceIDs.contains(id) }
                return false
            }
            // Region or platform changed: refresh the results here, so it also
            // happens when the search page is not on screen (iPad sidebar).
            if oldValue.store != settings.store, hasSearched { search() }
            else if oldValue.prioritizeDelistedSearchResults != settings.prioritizeDelistedSearchResults,
                    hasSearched, !searching {
                reapplySearchOrdering()
            }
        }
    }
    /// The selected tab lives in its own object: only the tab bar observes
    /// it, so switching tabs doesn't make every page that watches the store
    /// rebuild (issue #41).
    let tabs = TabState()
    let accountNav = AccountNavigation()
    /// Home grossing-chart state lives here, not in the view, so
    /// switching tabs or returning from a detail page never
    /// reloads it (item 88).
    let chart = GrossingChartState()
    /// Whether the home root page itself is on screen — not a pushed
    /// detail page, not another tab. Re-tapping 搜索 refreshes the
    /// chart only then; every way of returning home does not
    /// (item 89). Plain stored value: read only from tap callbacks,
    /// never observed, so toggling it rebuilds nothing.
    var searchRootVisible = false
    /// Same gate for the purchased root page (item 124): re-tapping
    /// 已购 refreshes the purchased list only while its root page
    /// itself is on screen.
    var purchasedRootVisible = false
    /// Item 123: bumped whenever the signed-in account switches, so
    /// every tab except 设置 pops back to its root page. Detail pages
    /// belong to the previous account's storefront.
    private(set) var navResetRevision: Int {
        get { chrome.navResetRevision }
        set { chrome.navResetRevision = newValue }
    }
    var tabOrder: [TabID] {
        [.search, .downloads, .packages, .purchased, .accounts]
    }
    func selectTab(_ id: TabID) {
        tabs.select(id, in: tabOrder)
    }
    /// Re-tapping 搜索 while on the home root page refreshes the
    /// grossing chart (items 88-89); switching to it, or tapping it
    /// from a detail page to return home, does not.
    func refreshGrossingChart(showHeaderSpinner: Bool = false) {
        chart.refresh(country: settings.store.country, platform: settings.store.platform,
                      showHeaderSpinner: showHeaderSpinner)
    }
    /// Item 125: tab-tap refresh of 已购 shows a small spinner after
    /// the region label; pull-to-refresh shows only the system one.
    private(set) var purchasedTapRefreshing: Bool {
        get { ownedState.purchasedTapRefreshing }
        set { ownedState.purchasedTapRefreshing = newValue }
    }
    func refreshOwnedFromTabTap() async {
        purchasedTapRefreshing = true
        defer { purchasedTapRefreshing = false }
        await refreshOwned()
    }
    var tab: Int {
        get { tabs.selection }
        set {
            tabs.selectIndex(newValue, in: tabOrder)
        }
    }
    var searchText: String {
        get { searchState.searchText }
        set { searchState.searchText = newValue }
    }
    private(set) var searchError: String? {
        get { searchState.searchError }
        set { searchState.searchError = newValue }
    }
    private(set) var lastSearchTerm: String {
        get { searchState.lastSearchTerm }
        set { searchState.lastSearchTerm = newValue }
    }
    @Published private(set) var favorites: [StoreApp] = []
    private var favoritesStorageError: String?
    private var ownedStorageError: String?
    private(set) var ownedRevision: UUID {
        get { ownedState.ownedRevision }
        set { ownedState.ownedRevision = newValue }
    }
    private(set) var ownedError: String? {
        get { ownedState.ownedError }
        set { ownedState.ownedError = newValue }
    }
    private(set) var results: [StoreApp] {
        get { searchState.results }
        set { searchState.results = newValue }
    }
    private(set) var localResults: [StoreApp] {
        get { searchState.localResults }
        set { searchState.localResults = newValue }
    }
    private var appCatalog: [String: [StoreApp]] = [:]
    private var nameCatalog: [AppNameEntry] = []
    @Published private(set) var cacheLoading = true
    let notices = NoticeCenter()
    var undoNotice: UndoNotice? {
        get { notices.undoNotice }
        set { notices.undoNotice = newValue }
    }
    private var cacheLoadTask: Task<Void, Never>?
    private let cacheWrites = DispatchQueue(label: "iPadn.catalog-writes", qos: .utility)
    private var resultsContext: StoreContext?
    private var favoriteTask: Task<Void, Never>?
    @Published private(set) var accountRemoving: String?
    var externalDownloadPrompt: ExternalDownloadPrompt? {
        get { chrome.externalDownloadPrompt }
        set { chrome.externalDownloadPrompt = newValue }
    }
    @Published var pairingFileRevision = 0
    private var inFlightInboxPaths = Set<String>()
    private var lastExternalURL: (path: String, time: TimeInterval)?
    private var isImportingBackup = false

    private func saveCache<T: Encodable>(_ value: T, filename: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            cacheWrites.async {
                do { try LocalResources.save(value, filename: filename); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private var catalogRequested = false
    private var ownedAutoAttempted = Set<String>()
    private(set) var searching: Bool {
        get { searchState.searching }
        set { searchState.searching = newValue }
    }
    /// Item 126: header spinner for tap/account-triggered search;
    /// pull-to-refresh shows only the system spinner.
    private(set) var searchHeaderRefreshing: Bool {
        get { searchState.searchHeaderRefreshing }
        set { searchState.searchHeaderRefreshing = newValue }
    }
    private(set) var hasSearched: Bool {
        get { searchState.hasSearched }
        set { searchState.hasSearched = newValue }
    }
    private(set) var searchHistory: [SearchHistoryItem] {
        get { searchState.searchHistory }
        set { searchState.searchHistory = newValue }
    }
    private(set) var owned: [OwnedApp] {
        get { ownedState.owned }
        set { ownedState.owned = newValue }
    }
    var ownedStructureVersion: Int { ownedState.ownedStructureVersion }
    var ownedArtworkVersion: Int { ownedState.ownedArtworkVersion }
    var ownedListedVersion: Int { ownedState.ownedListedVersion }
    private var fallbackArtworkEpoch = 0
    private var promotingArtworkIDs = Set<String>()
    private var failedArtworkVersionKeys = Set<String>()
    private var ownedArtworkToken = UUID()
    /// Shared cross-screen remote `https://` artwork index persisted to `Caches/app-artwork-index.json`.
    /// Kept non-`@Published` so background index fills never trigger whole-tree SwiftUI redraws.
    private var sharedRemoteArtwork: [String: URL] = [:]
    private var sharedArtworkPersistTask: Task<Void, Never>?
    private var detailDelistedArtworkInFlight = Set<String>()
    private func setOwnedArtworkOnly(_ updated: [OwnedApp]) {
        ownedState.applyingArtworkOnly = true
        defer { ownedState.applyingArtworkOnly = false }
        ownedState.owned = updated
    }
    @Published private(set) var fallbackArtwork: [String: URL] = [:]
    private(set) var ownedLoading: Bool {
        get { ownedState.ownedLoading }
        set { ownedState.ownedLoading = newValue }
    }
    private var ownedHistoryState: [String: OwnedHistorySyncState] = [:]
    struct ErrorAction {
        let title: String
        let perform: @MainActor () -> Void
    }

    var errorMessage: String? {
        get { chrome.errorMessage }
        set { chrome.errorMessage = newValue }
    }
    var errorAction: ErrorAction? {
        get { chrome.errorAction }
        set { chrome.errorAction = newValue }
    }

    func clearError() {
        errorAction = nil
        errorMessage = nil
    }
    /// Newer store versions of downloaded apps, by `DownloadJob.updateKey`.
    @Published private(set) var availableUpdates: [String: StoreApp] = [:]
    private var updatesChecked: (date: Date, keys: Set<String>, newest: [String: String])?
    /// Apps kept at a downloaded version: no update reminders. Keyed by
    /// `DownloadJob.updateKey`, valued by the kept version.
    @Published private(set) var keptVersions: [String: String] =
        LocalResources.defaults.dictionary(forKey: "storage_keptVersions") as? [String: String] ?? [:]
    /// What the latest checks saw of followed apps, by `WatchRecord.key`.
    @Published private(set) var watch: [String: WatchRecord] = [:]
    @Published private(set) var watchChecking = false
    private var watchChecked: (date: Date, keys: Set<String>)?
    private var watchRecheck = false
    private var officialVersionCache: [String: (date: Date, versions: [AppVersion])] = [:]
    var infoMessage: String? {
        get { notices.infoMessage }
        set { notices.infoMessage = newValue }
    }
    /// Apple wants the active account verified before an action can go on.
    /// RootView shows the code page; `retry` runs once it is verified.
    struct VerificationRequest: Identifiable {
        let id = UUID()
        let accountID: String
        var codeAlreadySent: Bool = false
        var initialIssue: String? = nil
        let retry: (@MainActor () -> Void)?
    }
    var verificationRequest: VerificationRequest? {
        get { chrome.verificationRequest }
        set { chrome.verificationRequest = newValue }
    }
    private var lastSilentVerificationByAccount: [String: Date] = [:]
    private var silentVerificationTask: Task<Bool, Never>?

    /// Silently attempts background verification first; only presents the
    /// two-factor sheet when Apple actually requires a 6-digit code.
    func requestVerification(retry: (@MainActor () -> Void)? = nil) {
        Task { @MainActor in
            _ = await performVerification(retry: retry, invokeRetryInline: true)
        }
    }

    /// Runs a silent password sign-in in the background before showing any UI.
    /// Returns `true` when Apple verified the session silently without a code.
    /// When `invokeRetryInline` is `true`, calls `retry` immediately on silent success.
    @discardableResult
    func performVerification(
        retry: (@MainActor () -> Void)? = nil,
        invokeRetryInline: Bool = true
    ) async -> Bool {
        guard let id = apple.activeID else {
            errorMessage = AppText.text("请先在「账号」中登录 Apple 账号")
            return false
        }
        guard verificationRequest == nil else { return false }
        if let existing = silentVerificationTask {
            let ok = await existing.value
            if ok, invokeRetryInline { retry?() }
            return ok
        }
        // If a silent sign-in succeeded < 60s ago and Apple still requires
        // verification, stop looping silently and ask for a 6-digit code directly.
        if let last = lastSilentVerificationByAccount[id], Date().timeIntervalSince(last) < 60 {
            lastSilentVerificationByAccount.removeValue(forKey: id)
            verificationRequest = VerificationRequest(
                accountID: id,
                codeAlreadySent: true,
                initialIssue: AppText.text("Apple 仍要求验证此账号。请在登录了该账户的设备上打开「设置 › [你的姓名] › 登录与安全 › 获取验证码」，输入显示的验证码。"),
                retry: retry
            )
            return false
        }
        let task = Task<Bool, Never> { @MainActor in
            do {
                let needsCode = try await apple.requestVerificationCode(expectedID: id, useCache: true)
                guard apple.activeID == id else { return false }
                if needsCode {
                    // Apple already pushed a 6-digit code to trusted devices; open
                    // the sheet in ready-to-type mode without sending a second code.
                    verificationRequest = VerificationRequest(
                        accountID: id,
                        codeAlreadySent: true,
                        initialIssue: nil,
                        retry: retry
                    )
                    return false
                }
                lastSilentVerificationByAccount[id] = Date()
                UX.success()
                return true
            } catch AppleAuthError.reauthenticationRequired {
                guard apple.activeID == id else { return false }
                loginPrompt = LoginPrompt(accountID: id, retry: retry)
                return false
            } catch is CancellationError {
                return false
            } catch {
                guard apple.activeID == id else { return false }
                verificationRequest = VerificationRequest(
                    accountID: id,
                    codeAlreadySent: true,
                    initialIssue: error.localizedDescription,
                    retry: retry
                )
                return false
            }
        }
        silentVerificationTask = task
        let verifiedSilently = await task.value
        silentVerificationTask = nil
        if verifiedSilently, invokeRetryInline {
            retry?()
        }
        return verifiedSilently
    }
    struct DownloadTargetKey: Hashable {
        let appID: String
        let platform: AppPlatform
        let versionID: String?

        init(appID: String, platform: AppPlatform, versionID: String? = nil) {
            self.appID = appID
            self.platform = platform
            let trimmed = versionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.versionID = trimmed.isEmpty ? nil : trimmed
        }
    }
    struct LoginPrompt: Identifiable {
        let id = UUID()
        let accountID: String?
        let retry: (@MainActor () -> Void)?
    }
    private(set) var preparingDownloads: Set<DownloadTargetKey> {
        get { downloadPrep.preparingDownloads }
        set { downloadPrep.preparingDownloads = newValue }
    }
    private(set) var resolvedLatestVersionIDs: [String: String] {
        get { downloadPrep.resolvedLatestVersionIDs }
        set { downloadPrep.resolvedLatestVersionIDs = newValue }
    }
    var installingJob: DownloadJob? {
        get { chrome.installingJob }
        set { chrome.installingJob = newValue }
    }
    /// The sheet about to open came from an 更新 button, so its
    /// title and main button read 更新 instead of 安装 (item 122).
    var installingJobIsUpdate: Bool {
        get { chrome.installingJobIsUpdate }
        set { chrome.installingJobIsUpdate = newValue }
    }
    /// Downloads started by tapping 更新/获取/下载 on a list row
    /// or the detail primary button (item 122): when one finishes,
    /// its install sheet opens by itself instead of waiting for a
    /// second tap. In tap order, with the 更新 flag for the sheet.
    private var pendingUpdateInstallJobs: [(id: UUID, isUpdate: Bool)] = []
    var loginPrompt: LoginPrompt? {
        get { chrome.loginPrompt }
        set { chrome.loginPrompt = newValue }
    }
    /// Apps installed on this device, by bundle ID, from the pairing
    /// channel (item 109). Cached on disk with its timestamp; a failed
    /// query (VPN off, no pairing file) silently keeps the cache.
    private(set) var installedAppsByBundleID: [String: NativeInstaller.InstalledApp] {
        get { downloadPrep.installedAppsByBundleID }
        set { downloadPrep.installedAppsByBundleID = newValue }
    }
    private(set) var installedAppsUpdatedAt: Date? {
        get { downloadPrep.installedAppsUpdatedAt }
        set { downloadPrep.installedAppsUpdatedAt = newValue }
    }
    private var installedRefreshTask: Task<Void, Never>?
    private var installedRefreshToken: UUID?
    /// Button version-ID verification (2.4.6 item 1): candidates whose
    /// listing lacks an externalVersionID wait here briefly so a whole
    /// list verifies in one batch lookup instead of one request per row.
    private var versionIDVerifyQueue: [String: (appID: String, country: String, platform: AppPlatform)] = [:]
    private var versionIDVerifyInFlight: Set<String> = []
    private var versionIDVerifyFailedAt: [String: Date] = [:]
    private var versionIDVerifyFlushTask: Task<Void, Never>?
    private var prepareTasks: [DownloadTargetKey: Task<Void, Never>] = [:]
    private var prepareTokens: [DownloadTargetKey: UUID] = [:]
    private var ownedRefreshTask: Task<Void, Never>?
    private var ownedRefreshToken = UUID()
    #if DEBUG
    private var visualPreview = false
    #endif
    private var searchTask: Task<Void, Never>?
    private var localSearchTask: Task<Void, Never>?
    private var delistedVerifyTask: Task<Void, Never>?
    private var localSearchID = UUID()
    private var searchID = UUID()
    private var lastRemoteResults: [StoreApp] = []
    private var lastLocalCandidates: [StoreApp] = []
    private var lastLocalAliases: [String: [String]] = [:]
    private var delistedStatusCache: [String: (date: Date, delisted: Bool)] = [:]
    private var ownedByAccount: [String: [OwnedApp]] = [:] {
        didSet {
            var nextIndex: [String: Set<String>] = [:]
            nextIndex.reserveCapacity(ownedByAccount.count)
            for (acctID, items) in ownedByAccount {
                nextIndex[acctID] = Set(items.map(\.id))
            }
            ownedIDSetByAccount = nextIndex
        }
    }
    private var ownedIDSetByAccount: [String: Set<String>] = [:]
    private var subscriptions = Set<AnyCancellable>()
    private var lastAccountID: String?
    private var accountSyncTask: Task<Void, Never>?
    private var ownedArtworkAttempted = Set<String>()
    private var ownedFastTierExhausted = Set<String>()
    private var visiblePublicLookupBuffer = Set<String>()
    private var visiblePublicLookupTask: Task<Void, Never>?
    private var delistedArtworkAttempted = Set<String>()
    private var visibleMissingOwnedArtwork = Set<String>()
    private var delistedArtworkQueue: [String] = []
    private var delistedArtworkQueued = Set<String>()
    private var delistedArtworkTask: Task<Void, Never>?
    private var delistedArtworkBudgetUsed = 0
    private static let delistedArtworkSessionBudget = 40

    init(downloadManager: DownloadManager? = nil) {
        let resolvedDownloads = downloadManager ?? DownloadManager()
        downloads = resolvedDownloads
        downloadsBadge = DownloadsBadgeState(downloads: resolvedDownloads)
        if let data = LocalResources.defaults.data(forKey: LocalResources.settings),
           let saved = try? JSONDecoder().decode(ToolSettings.self, from: data) { settings = saved }
        else { settings = ToolSettings() }
        if let data = LocalResources.defaults.data(forKey: LocalResources.searchHistory) {
            searchHistory = (try? JSONDecoder().decode([SearchHistoryItem].self, from: data)) ?? []
        }
        if ["https://api.scripting.fun/ipa-plist", "https://xiaobai.app/install"].contains(settings.plistServer) { settings.plistServer = "" }
        downloads.configure(settings)
        AccountAvatarStore.shared.defaultStyle = settings.accountAvatarStyle
        // Offload decryption-log restore and FairPlay staging cleanup (which probes
        // Mach-O entitlements & App Group writability) off the cold-launch main thread.
        // The log still restores once per process; runs that did not survive
        // the last launch are re-labelled "interrupted" there.
        Task(priority: .utility) {
            await DecryptRecordStore.shared.loadAsync()
            await Task.detached(priority: .utility) {
                FairPlayDecryptor.cleanupStaleStaging()
            }.value
        }
        apple.$activeID.dropFirst().removeDuplicates().sink { [weak self] id in
            guard let self else { return }
            self.navResetRevision += 1
            self.ownedRevision = UUID()
            self.ownedError = nil
            self.owned = id.flatMap { self.ownedByAccount[$0] } ?? []
            self.ownedListed = [:]
            self.resetDelistedArtworkQueue()
            self.updateLocalResults()
            Task { @MainActor in self.accountChanged(to: id) }
        }.store(in: &subscriptions)
        // A switch, sign-in or sign-out (not the restored account at launch).
        lastAccountID = apple.activeID
        // Region and platform are auto-detected now (no manual selection):
        // the region follows the signed-in account's storefront, the
        // platform follows this device. The account-switch handler keeps
        // the region in sync afterwards; the device never changes.
        if let country = apple.active.flatMap({ StoreService.country(forStorefront: $0.storeFront) }) {
            settings.store.country = country
        }
        settings.store.platform = UIDevice.current.userInterfaceIdiom == .pad ? .iPadOS : .iOS
        // didSet does not run for assignments inside init, so mirror the
        // final settings into chrome explicitly, after the region/platform
        // auto-detection above.
        chrome.sync(from: settings)
        cacheLoadTask = Task { await loadCachedState() }
        if let cache = LocalResources.load(InstalledAppsCache.self, filename: Self.installedAppsCacheFilename) {
            indexInstalledApps(cache.apps)
            installedAppsUpdatedAt = cache.date
        }
        downloads.$jobs.sink { [weak self] jobs in
            guard let self, !self.pendingUpdateInstallJobs.isEmpty else { return }
            self.presentPendingUpdateInstallSheet(jobs: jobs)
        }.store(in: &subscriptions)
        chrome.$installingJob.sink { [weak self] job in
            guard job == nil else { return }
            // @Published sends before the value changes.
            DispatchQueue.main.async { self?.presentPendingUpdateInstallSheet() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .iPadnInstallCompleted)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.refreshInstalledApps() }
            }
            .store(in: &subscriptions)
    }

    private struct InstalledAppsCache: Codable {
        let date: Date
        let apps: [NativeInstaller.InstalledApp]
    }
    private static let installedAppsCacheFilename = "installed-apps.json"

    /// Re-queries the full installed list through the pairing channel.
    /// Silent on failure: the previous cache (if any) stays in effect,
    /// and with no cache every app simply reads as not installed.
    /// Concurrent calls share one query.
    func refreshInstalledApps() async {
        // Wait out a query already running, then run a fresh one: a
        // caller after an install must not settle for the pre-install
        // result. The token keeps an older task's cleanup from
        // clearing a newer task's slot.
        while let existing = installedRefreshTask {
            await existing.value
            if installedRefreshTask == nil { break }
        }
        guard !LocalResources.isPreview, NativeInstaller.listingIsAvailable,
              NativeInstaller.isSystemVersionSupported, NativeInstaller.hasPairingFile else { return }
        let token = UUID()
        installedRefreshToken = token
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.installedRefreshToken == token { self?.installedRefreshTask = nil }
            }
            guard let apps = try? await NativeInstaller.installedApps() else { return }
            guard let self else { return }
            let installed = apps.filter { $0.installed && $0.placeholder != true }
            // An empty result over a non-empty index is a broken
            // tunnel reply, not an empty device (item 120): keep the
            // previous list and cache instead of overwriting both.
            guard Self.shouldApplyInstalledResult(newCount: installed.count,
                                                  currentCount: installedAppsByBundleID.count) else { return }
            indexInstalledApps(installed)
            installedAppsUpdatedAt = Date()
            let cache = InstalledAppsCache(date: installedAppsUpdatedAt ?? Date(), apps: installed)
            cacheWrites.async { try? LocalResources.save(cache, filename: Self.installedAppsCacheFilename) }
        }
        installedRefreshTask = task
        await task.value
    }

    /// Empty-over-nonempty guard (item 120), pure for tests.
    nonisolated static func shouldApplyInstalledResult(newCount: Int, currentCount: Int) -> Bool {
        newCount > 0 || currentCount == 0
    }

    /// Bundle ID comparison key (item 121): case-insensitive, with
    /// surrounding whitespace, quotes and punctuation stripped from
    /// both ends, so a stray trailing period or quote in either the
    /// listing or the device inventory never breaks the match.
    /// Interior dots are part of the bundle ID and stay.
    nonisolated static func installedKey(_ value: String?) -> String {
        var key = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'‘’“”.,;:!?()[]{}<>"))
        while let first = key.unicodeScalars.first, junk.contains(first) {
            key.removeFirst()
        }
        while let last = key.unicodeScalars.last, junk.contains(last) {
            key.removeLast()
        }
        return key.lowercased()
    }

    private func indexInstalledApps(_ apps: [NativeInstaller.InstalledApp]) {
        installedAppsByBundleID = Dictionary(
            apps.compactMap { app in
                let key = Self.installedKey(app.bundleID)
                return key.isEmpty ? nil : (key, app)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Step 1 of the button judgment (item 121): the installed copy
    /// of a store app, matched by bundle ID only — row bundleID
    /// against the device inventory, both cleaned by installedKey.
    /// No store-ID, prefix, name or download-record matching.
    /// Purchased rows with an empty bundle ID cannot match here and
    /// fall through to the downloaded check.
    func installedApp(for app: StoreApp) -> NativeInstaller.InstalledApp? {
        Self.installedApp(bundleID: app.bundleID, byBundleID: installedAppsByBundleID)
    }

    nonisolated static func installedApp(
        bundleID: String,
        byBundleID: [String: NativeInstaller.InstalledApp]
    ) -> NativeInstaller.InstalledApp? {
        let key = installedKey(bundleID)
        return key.isEmpty ? nil : byBundleID[key]
    }

    /// Re-query when a list page appears and the last successful
    /// query is stale, so connecting the VPN after launch still
    /// fills the states in without a pull-to-refresh (item 114).
    func refreshInstalledAppsIfStale() {
        if let updated = installedAppsUpdatedAt, Date().timeIntervalSince(updated) < 60 { return }
        Task { await refreshInstalledApps() }
    }

    /// The newest finished download of this app that can install here.
    func newestCompletedJob(for app: StoreApp, platform: AppPlatform) -> DownloadJob? {
        downloads.jobs
            .filter { job in
                job.status == .completed && job.canInstallOnCurrentDevice
                    && jobMatchesPlatform(job, platform: platform)
                    && (job.app.id == app.id
                        || (!Self.installedKey(app.bundleID).isEmpty
                        && Self.installedKey(job.app.bundleID) == Self.installedKey(app.bundleID)))
            }
            .max { lhs, rhs in
                if VersionOrder.isNewer(lhs.storeVersion, than: rhs.storeVersion) { return false }
                if VersionOrder.isNewer(rhs.storeVersion, than: lhs.storeVersion) { return true }
                return lhs.createdAt < rhs.createdAt
            }
    }

    /// The four button states (item 109): 获取 when neither installed
    /// nor downloaded, 安装 with the downloaded package, 更新 when a
    /// newer package than the installed copy is downloaded, and a
    /// greyed 已安装 otherwise (including installed-but-never-downloaded
    /// here and installed-newer-than-the-store). Incomparable versions
    /// fall back to 已安装.
    enum InstalledButtonState: Equatable {
        case get
        case install(jobID: UUID)
        /// A newer version exists. With a job ID the newer package is
        /// already downloaded and installs directly; without one,
        /// tapping downloads the store's newer version first.
        case update(jobID: UUID?)
        case installed
    }

    func installedButtonState(for app: StoreApp, platform: AppPlatform) -> InstalledButtonState {
        // Item 121 order: bundle ID match, then version compare,
        // then whether this version is downloaded.
        let installed = installedApp(for: app)
        let downloaded = newestCompletedJob(for: app, platform: platform)
        // 2.4.6 item 1: a version-string "update" is verified against
        // the authoritative externalVersionID before it is shown, so
        // apps whose CFBundleShortVersionString differs from the store
        // version (ICBC 3.1.60 vs 11.1.1.1.0) do not read as 更新 when
        // the installed copy already is the store's latest. While the
        // batch lookup runs the button reads 已安装; a failed lookup
        // falls back to the version compare (and retries later).
        var storeExternalVersionID = Self.validVersionID(app.externalVersionID)
        var verificationPending = false
        if let installed,
           Self.validVersionID(installed.storeVersionID) != nil,
           storeExternalVersionID == nil,
           Self.versionStringSuggestsUpdate(storeVersion: app.version,
                                           installedVersion: installed.version) {
            let country = settings.store.country
            let key = Self.versionIDVerifyKey(country: country, platform: platform, appID: app.id)
            if let verified = downloadPrep.verifiedLatestVersionIDs[key] {
                storeExternalVersionID = verified
            } else if UInt64(app.id).map({ $0 > 0 }) == true {
                verificationPending = scheduleVersionIDVerification(
                    key: key, appID: app.id, country: country, platform: platform)
            }
        }
        return Self.installedButtonState(
            installedVersion: installed?.version,
            isInstalled: installed != nil,
            storeVersion: app.version,
            downloadedVersion: downloaded?.storeVersion,
            downloadedJobID: downloaded?.id,
            installedStoreVersionID: installed?.storeVersionID,
            storeExternalVersionID: storeExternalVersionID,
            downloadedExternalVersionID: downloaded?.app.externalVersionID,
            verificationPending: verificationPending)
    }

    /// A usable externalVersionID: numeric, positive, and not the
    /// update-blocking sentinel written into the installed copy.
    nonisolated static func validVersionID(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              let number = UInt64(value), number > 0,
              number != UInt64(NativeInstaller.blockedVersionID) else { return nil }
        return value
    }

    /// The plain version-string judgment, with the official prefix
    /// exemption: a store version that only adds a build number to the
    /// installed one ("10.0.10" against "10.0.10.105") is the same
    /// release, not an update.
    nonisolated static func versionStringSuggestsUpdate(storeVersion: String?,
                                                        installedVersion: String?) -> Bool {
        guard let storeVersion, !storeVersion.isEmpty,
              let installedVersion, !installedVersion.isEmpty else { return false }
        if storeVersion.hasPrefix(installedVersion + ".") { return false }
        return VersionOrder.isNewer(storeVersion, than: installedVersion)
    }

    nonisolated static func versionIDVerifyKey(country: String, platform: AppPlatform,
                                               appID: String) -> String {
        "\(country.uppercased())|\(platform.rawValue)|\(appID)"
    }

    /// Queues one candidate for the batch lookup. Returns true while
    /// verification is pending (the button reads 已安装 meanwhile);
    /// false during the retry cooldown after a failed lookup, when
    /// the version compare decides as before.
    private func scheduleVersionIDVerification(key: String, appID: String,
                                               country: String, platform: AppPlatform) -> Bool {
        if versionIDVerifyInFlight.contains(key) || versionIDVerifyQueue[key] != nil {
            return true
        }
        if let failedAt = versionIDVerifyFailedAt[key],
           Date().timeIntervalSince(failedAt) < 600 {
            return false
        }
        versionIDVerifyQueue[key] = (appID: appID, country: country, platform: platform)
        if versionIDVerifyFlushTask == nil {
            versionIDVerifyFlushTask = Task { @MainActor [weak self] in
                // Let the rest of the visible list queue up first.
                try? await Task.sleep(for: .milliseconds(300))
                await self?.flushVersionIDVerifications()
            }
        }
        return true
    }

    private func flushVersionIDVerifications() async {
        versionIDVerifyFlushTask = nil
        let queued = versionIDVerifyQueue
        versionIDVerifyQueue = [:]
        guard !queued.isEmpty else { return }
        versionIDVerifyInFlight.formUnion(queued.keys)
        var groups: [String: (country: String, platform: AppPlatform, keys: [String: String])] = [:]
        for (key, candidate) in queued {
            let groupKey = "\(candidate.country.uppercased())|\(candidate.platform.rawValue)"
            var group = groups[groupKey] ?? (country: candidate.country,
                                             platform: candidate.platform, keys: [:])
            group.keys[candidate.appID] = key
            groups[groupKey] = group
        }
        for group in groups.values {
            let found = await StoreService.latestExternalVersionIDs(
                ids: Array(group.keys.keys), country: group.country, platform: group.platform)
            for (appID, key) in group.keys {
                versionIDVerifyInFlight.remove(key)
                if let versionID = Self.validVersionID(found[appID]) {
                    downloadPrep.verifiedLatestVersionIDs[key] = versionID
                    versionIDVerifyFailedAt.removeValue(forKey: key)
                } else {
                    versionIDVerifyFailedAt[key] = Date()
                }
            }
        }
        // Candidates queued while this batch ran get their own flush.
        if !versionIDVerifyQueue.isEmpty, versionIDVerifyFlushTask == nil {
            versionIDVerifyFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                await self?.flushVersionIDVerifications()
            }
        }
    }

    nonisolated static func installedButtonState(
        installedVersion: String?, isInstalled: Bool,
        storeVersion: String? = nil,
        downloadedVersion: String?, downloadedJobID: UUID?,
        installedStoreVersionID: String? = nil,
        storeExternalVersionID: String? = nil,
        downloadedExternalVersionID: String? = nil,
        verificationPending: Bool = false
    ) -> InstalledButtonState {
        // Step 2: matched installed -> compare versions. Store
        // latest newer than installed -> 更新; otherwise 已安装.
        // The downloaded package only decides the tap action: if a
        // package newer than the installed copy is already here,
        // tapping installs it; otherwise tapping downloads.
        if isInstalled {
            // 2.4.6 item 1: the same authoritative version ID on both
            // sides is the same release, whatever the version strings
            // say; while the ID lookup runs, read 已安装, not 更新.
            if let installedID = validVersionID(installedStoreVersionID),
               let storeID = validVersionID(storeExternalVersionID),
               installedID == storeID {
                return .installed
            }
            guard versionStringSuggestsUpdate(storeVersion: storeVersion,
                                              installedVersion: installedVersion)
            else { return .installed }
            if verificationPending { return .installed }
            if let downloadedVersion, let downloadedJobID,
               versionStringSuggestsUpdate(storeVersion: downloadedVersion,
                                           installedVersion: installedVersion),
               !(validVersionID(installedStoreVersionID) != nil
                 && validVersionID(installedStoreVersionID) == validVersionID(downloadedExternalVersionID)) {
                return .update(jobID: downloadedJobID)
            }
            return .update(jobID: nil)
        }
        // Step 3: not installed -> downloaded shows 安装, else 获取.
        return downloadedJobID.map { .install(jobID: $0) } ?? .get
    }

    /// Download-page row state for one finished package.
    func installedButtonState(for job: DownloadJob) -> InstalledButtonState {
        guard let installed = installedApp(for: job.app) else {
            return .install(jobID: job.id)
        }
        // 2.4.6 item 1: the downloaded package is the installed
        // release itself when both carry the same version ID.
        if let installedID = Self.validVersionID(installed.storeVersionID),
           let jobID = Self.validVersionID(job.app.externalVersionID),
           installedID == jobID {
            return .installed
        }
        if Self.versionStringSuggestsUpdate(storeVersion: job.storeVersion,
                                            installedVersion: installed.version) {
            return .update(jobID: job.id)
        }
        return .installed
    }

    private func loadCachedState() async {
        struct Snapshot {
            var favorites: [StoreApp] = []
            var watch: [String: WatchRecord] = [:]
            var owned: [String: [OwnedApp]] = [:]
            var ownedHistoryState: [String: OwnedHistorySyncState] = [:]
            var fallbackArtwork: [String: URL] = [:]
            var sharedRemoteArtwork: [String: URL] = [:]
            var catalog: [String: [StoreApp]] = [:]
            var names: [AppNameEntry] = []
            var favoritesError: String?
            var ownedError: String?
        }
        let snapshot = await Task.detached(priority: .userInitiated) {
            var snapshot = Snapshot()
            do { snapshot.favorites = try LocalResources.loadChecked([StoreApp].self, filename: "favorites.json") ?? [] }
            catch { snapshot.favoritesError = AppText.text("关注列表读取失败；已保留原文件。") }
            do { snapshot.owned = try LocalResources.loadChecked([String: [OwnedApp]].self, filename: LocalResources.ownedFilename) ?? [:] }
            catch { snapshot.ownedError = AppText.text("已购缓存读取失败；已保留原文件，不能覆盖其他账号记录。") }
            snapshot.ownedHistoryState = LocalResources.load([String: OwnedHistorySyncState].self, filename: LocalResources.ownedHistoryStateFilename) ?? [:]
            snapshot.fallbackArtwork = Self.loadFallbackArtworkMap()
            snapshot.sharedRemoteArtwork = Self.loadSharedRemoteArtworkIndex()
            snapshot.watch = LocalResources.load([String: WatchRecord].self, filename: "watch.json") ?? [:]
            snapshot.catalog = LocalResources.load([String: [StoreApp]].self, filename: "app-catalog.json") ?? [:]
            // Seed shared artwork index from all cached catalogs, favorites, and cross-account purchases.
            for apps in snapshot.catalog.values {
                for app in apps where !app.id.isEmpty {
                    if let url = app.iconURL, Self.isSafeRemoteArtworkURL(url), snapshot.sharedRemoteArtwork[app.id] == nil {
                        snapshot.sharedRemoteArtwork[app.id] = url
                    }
                }
            }
            for fav in snapshot.favorites where !fav.id.isEmpty {
                if let url = fav.iconURL, Self.isSafeRemoteArtworkURL(url), snapshot.sharedRemoteArtwork[fav.id] == nil {
                    snapshot.sharedRemoteArtwork[fav.id] = url
                }
            }
            for list in snapshot.owned.values {
                for item in list where !item.id.isEmpty {
                    if let url = item.iconURL, Self.isSafeRemoteArtworkURL(url), snapshot.sharedRemoteArtwork[item.id] == nil {
                        snapshot.sharedRemoteArtwork[item.id] = url
                    }
                }
            }
            snapshot.names = Self.mergeNameEntries((LocalResources.load([AppNameEntry].self, filename: AppNameCatalog.cacheFile) ?? []) + AppNameCatalog.bundled())
            return snapshot
        }.value
        #if DEBUG
        if visualPreview {
            nameCatalog = snapshot.names; cacheLoading = false
            updateLocalResults(); return
        }
        #endif
        favorites = snapshot.favorites; watch = snapshot.watch; ownedByAccount = snapshot.owned
        ownedHistoryState = snapshot.ownedHistoryState
        fallbackArtwork = snapshot.fallbackArtwork.merging(fallbackArtwork) { _, live in live }
        sharedRemoteArtwork = snapshot.sharedRemoteArtwork.merging(sharedRemoteArtwork) { _, live in live }
        appCatalog = snapshot.catalog; nameCatalog = snapshot.names
        favoritesStorageError = snapshot.favoritesError; ownedStorageError = snapshot.ownedError
        if let issue = snapshot.favoritesError ?? snapshot.ownedError { errorMessage = issue }
        owned = apple.activeID.flatMap { ownedByAccount[$0] } ?? []
        cacheLoading = false
        updateLocalResults()
        // Pre-warm favorites + first-screen owned icons in the background so switching tabs is instant.
        let warmURLs = favorites.compactMap(\.iconURL) + owned.prefix(14).compactMap {
            $0.iconURL ?? localArtwork($0.id)
        }
        if !warmURLs.isEmpty {
            IconCache.prefetch(warmURLs, size: 64, scope: "launch-warm")
        }
    }

    func search(_ text: String? = nil, showHeaderSpinner: Bool = true) {
        if let text = text { searchText = text }
        let input = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { clearSearch(); return }
        searchTask?.cancel()
        delistedVerifyTask?.cancel()
        if cacheLoading {
            searching = true
            searchTask = Task {
                await cacheLoadTask?.value
                guard !Task.isCancelled else { return }
                search(input, showHeaderSpinner: showHeaderSpinner)
            }
            return
        }
        let id = UUID(); searchID = id
        let context = settings.store
        let limit = 50
        // Item 126: previous results stay in place while a new
        // search runs (header spinner only); they are replaced
        // when the new results arrive.
        if input != lastSearchTerm || resultsContext != context {
            lastLocalCandidates = []
            lastLocalAliases = [:]
        }
        resultsContext = context
        localResults = []
        searching = true; searchHeaderRefreshing = showHeaderSpinner && !results.isEmpty; hasSearched = true; searchError = nil; lastSearchTerm = input
        updateLocalResults(for: input)
        searchTask = Task {
            defer { if self.searchID == id { self.searching = false; self.searchHeaderRefreshing = false } }
            do {
                let query = try SearchQuery.parse(input)
                // Public search must never trigger purchase or download authorization.
                // Searching an App ID should work even if saved Apple credentials expired.
                let accountCountry = StoreService.country(forStorefront: apple.active?.storeFront ?? "")
                let prioritizeDelisted = settings.prioritizeDelistedSearchResults
                var apps = try await StoreService.search(query, store: context, limit: limit, accountCountry: accountCountry)
                if case .appID(let appID, _) = query, apps.isEmpty {
                    // Delisted or region-limited apps have no public listing;
                    // the account may still own them, so keep the ID usable.
                    var fallback = knownApp(appID) ?? StoreApp(id: appID, name: "App \(appID)", price: "")
                    fallback.delisted = true
                    apps = [fallback]
                }
                if case .appID(_, let versionID) = query, let versionID {
                    apps = apps.map {
                        var result = $0
                        result.externalVersionID = versionID
                        return result
                    }
                }
                let remoteListedIDs = apps.filter { $0.delisted != true }.map(\.id)
                let now = Date()
                for appID in remoteListedIDs { delistedStatusCache[appID] = (now, false) }
                apps = apps.map { item in
                    var copy = item
                    if copy.delisted != true { copy.delisted = false }
                    return copy
                }
                try Task.checkCancellation()
                guard searchID == id else { return }
                let catalogPlatformKey = context.platform.rawValue
                // Cache real listings only, without long descriptions or pinned historical externalVersionIDs.
                let listed = apps.filter { $0.delisted != true }.map { app -> StoreApp in
                    var app = app
                    app.description = ""
                    if case .appID(_, let versionID) = query, versionID != nil {
                        app.externalVersionID = nil
                    }
                    return app
                }
                appCatalog[catalogPlatformKey] = Array(AppSearchIndex.unique(listed + (appCatalog[catalogPlatformKey] ?? [])).prefix(1000))
                let snapshot = appCatalog
                cacheWrites.async { try? LocalResources.save(snapshot, filename: "app-catalog.json") }
                remember(input)
                if case .keyword(let term) = query {
                    let knownAfterSearch = owned.map(\.storeApp) + favorites + downloads.jobs.map(\.app) + (appCatalog[catalogPlatformKey] ?? [])
                    let refreshed = Self.findLocalMatches(term: term, platform: context.platform, known: knownAfterSearch, directory: nameCatalog)
                    let enriched = applyCachedDelistedStatuses(to: refreshed.candidates)
                    localSearchTask?.cancel()
                    lastRemoteResults = apps
                    lastLocalCandidates = enriched
                    lastLocalAliases = refreshed.aliases
                    applySearchArrangement(for: term)
                    if prioritizeDelisted {
                        startDelistedVerificationIfNeeded(for: term, context: context, accountCountry: accountCountry, queryID: id)
                    }
                } else {
                    let uniqueApps = AppSearchRanking.deduplicatePreservingOrder(apps)
                    lastRemoteResults = uniqueApps
                    lastLocalCandidates = []
                    lastLocalAliases = [:]
                    publishSearchResults(primary: uniqueApps, secondary: localResults)
                }
                // The results are in: register & prefetch visible icons right away, then stream missing artwork.
                searching = false
                let immediateMap = Dictionary(
                    (results + localResults).compactMap { app in app.iconURL.map { (app.id, $0) } },
                    uniquingKeysWith: { first, _ in first }
                )
                registerSharedArtwork(immediateMap)
                let immediatePrefetch = (results.prefix(14) + localResults.prefix(4)).compactMap(\.iconURL)
                if !immediatePrefetch.isEmpty {
                    IconCache.prefetch(immediatePrefetch, size: 64, scope: "search")
                }
                await fillMissingArtwork(searchID: id, store: context, accountCountry: accountCountry)
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled, searchID == id {
                    searchError = AppErrorMessage.forSearch(error)
                }
            }
        }
    }
    private func knownApp(_ id: String) -> StoreApp? {
        let known = owned.map(\.storeApp) + favorites + downloads.jobs.map(\.app)
            + appCatalog.values.flatMap { $0 } + nameCatalog.map(\.app)
        guard var app = known.first(where: { $0.id == id }) else { return nil }
        if app.iconURL == nil { app.iconURL = localArtwork(id) ?? known.first { $0.id == id && $0.iconURL != nil }?.iconURL }
        return app
    }

    /// Artwork we already hold for an App ID from a download, the shared
    /// cross-screen index, or promoted from version history / authenticated
    /// tickets. Delisted apps have no public listing, so this lets headers
    /// and purchased rows show real icons without downloading the full IPA.
    func localArtwork(_ id: String) -> URL? {
        for job in downloads.jobs where job.app.id == id {
            if let icon = job.displayApp(packageIcon: downloads.packageIconURL(job)).iconURL { return icon }
        }
        if let local = fallbackArtwork[id] { return local }
        if let shared = sharedRemoteArtwork[id] { return shared }
        return nil
    }

    /// Single-pass lookup table for large lists so rendering does not scan
    /// `downloads.jobs` per row.
    func localArtworkMap() -> [String: URL] {
        var map = sharedRemoteArtwork
        for (id, url) in fallbackArtwork { map[id] = url }
        var seenFromJobs = Set<String>()
        for job in downloads.jobs where !seenFromJobs.contains(job.app.id) {
            if let icon = job.displayApp(packageIcon: downloads.packageIconURL(job)).iconURL {
                map[job.app.id] = icon
                seenFromJobs.insert(job.app.id)
            }
        }
        return map
    }

    private nonisolated static var sharedArtworkIndexFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("app-artwork-index.json")
    }

    private nonisolated static func isSafeRemoteArtworkURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              !DownloadManager.isLoopbackHost(host),
              url.user == nil, url.password == nil else { return false }
        return true
    }

    private nonisolated static func loadSharedRemoteArtworkIndex() -> [String: URL] {
        guard let data = try? Data(contentsOf: sharedArtworkIndexFileURL),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        var map: [String: URL] = [:]
        map.reserveCapacity(raw.count)
        for (id, value) in raw {
            guard let safeID = sanitizedArtworkID(id),
                  let url = URL(string: value),
                  isSafeRemoteArtworkURL(url) else { continue }
            map[safeID] = url
        }
        return map
    }

    func registerSharedArtwork(_ map: [String: URL]) {
        guard !map.isEmpty else { return }
        var changed = false
        for (rawID, url) in map {
            guard let safeID = Self.sanitizedArtworkID(rawID),
                  Self.isSafeRemoteArtworkURL(url) else { continue }
            let normalized = StoreService.sharpArtwork(url)
            if sharedRemoteArtwork[safeID] != normalized {
                sharedRemoteArtwork[safeID] = normalized
                changed = true
            }
        }
        guard changed else { return }
        if sharedRemoteArtwork.count > 5_000 {
            let overflow = sharedRemoteArtwork.count - 4_500
            for key in Array(sharedRemoteArtwork.keys.prefix(overflow)) {
                sharedRemoteArtwork.removeValue(forKey: key)
            }
        }
        scheduleSharedArtworkPersist()
    }

    private func scheduleSharedArtworkPersist() {
        sharedArtworkPersistTask?.cancel()
        sharedArtworkPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }
            let raw = self.sharedRemoteArtwork.mapValues(\.absoluteString)
            let dest = Self.sharedArtworkIndexFileURL
            self.cacheWrites.async {
                if let data = try? JSONEncoder().encode(raw) {
                    try? data.write(to: dest, options: .atomic)
                }
            }
        }
    }

    private nonisolated static var fallbackArtworkDirectory: URL {
        LocalResources.support.appendingPathComponent("AppArtwork", isDirectory: true)
    }

    private nonisolated static func sanitizedArtworkID(_ appID: String) -> String? {
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func loadFallbackArtworkMap() -> [String: URL] {
        let dir = fallbackArtworkDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [String: URL] = [:]
        for url in urls where url.pathExtension.lowercased() == "png" {
            let id = url.deletingPathExtension().lastPathComponent
            if !id.isEmpty { map[id] = url }
        }
        return map
    }

    /// Promotes the newest already-cached `VersionIcons` PNG for an app whose
    /// listing lacks artwork (healing apps viewed before `AppArtwork` existed
    /// and promoting newly fetched version-history icons).
    func promoteCachedVersionIconIfNeeded(appID: String, platform: AppPlatform, versionIDs: [String]) {
        guard !versionIDs.isEmpty, let safeID = Self.sanitizedArtworkID(appID) else { return }
        // Do not overwrite an existing sharp remote `https://` ticket icon or local PNG.
        guard fallbackArtwork[safeID] == nil, !promotingArtworkIDs.contains(safeID) else { return }
        let storeKeys = versionIDs
            .map { VersionMetadataStore.key(platform: platform, appID: safeID, versionID: $0) }
            .filter { !failedArtworkVersionKeys.contains($0) }
        guard !storeKeys.isEmpty else { return }
        let candidateURLs = storeKeys.map(VersionMetadataStore.iconURL)
        let dest = Self.fallbackArtworkDirectory.appendingPathComponent(safeID + ".png")
        let queue = cacheWrites
        let epoch = fallbackArtworkEpoch
        promotingArtworkIDs.insert(safeID)
        Task { @MainActor [weak self] in
            let promoted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                queue.async {
                    let fm = FileManager()
                    if fm.fileExists(atPath: dest.path) {
                        continuation.resume(returning: true)
                        return
                    }
                    for source in candidateURLs {
                        guard let data = try? Data(contentsOf: source), !data.isEmpty else { continue }
                        do {
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try data.write(to: dest, options: .atomic)
                            continuation.resume(returning: true)
                            return
                        } catch {
                            continuation.resume(returning: false)
                            return
                        }
                    }
                    continuation.resume(returning: false)
                }
            }
            guard let self else { return }
            self.promotingArtworkIDs.remove(safeID)
            guard self.fallbackArtworkEpoch == epoch else { return }
            if promoted {
                if self.fallbackArtwork[safeID] == nil, self.fallbackArtwork[safeID] != dest {
                    self.fallbackArtwork[safeID] = dest
                }
            } else {
                self.failedArtworkVersionKeys.formUnion(storeKeys)
            }
        }
    }

    /// Backfills a remote `https://` artwork URL returned by an authenticated
    /// Apple download ticket for a delisted app (never persists `file://` paths).
    func backfillRemoteArtwork(_ url: URL, for appID: String) {
        guard Self.isSafeRemoteArtworkURL(url),
              let safeID = Self.sanitizedArtworkID(appID) else { return }
        let normalized = StoreService.sharpArtwork(url)
        registerSharedArtwork([safeID: normalized])
        if fallbackArtwork[safeID] == nil {
            fallbackArtwork[safeID] = normalized
        }
        var changedActive = false
        if owned.contains(where: { $0.id == safeID && $0.iconURL == nil }) {
            var updated = owned
            for index in updated.indices where updated[index].id == safeID && updated[index].iconURL == nil {
                updated[index].iconURL = normalized
                changedActive = true
            }
            if changedActive { setOwnedArtworkOnly(updated) }
        }
        var changedStore = false
        for (acct, list) in ownedByAccount {
            guard list.contains(where: { $0.id == safeID && $0.iconURL == nil }) else { continue }
            var copy = list
            for index in copy.indices where copy[index].id == safeID && copy[index].iconURL == nil {
                copy[index].iconURL = normalized
                changedStore = true
            }
            ownedByAccount[acct] = copy
        }
        if changedStore, ownedStorageError == nil, accountRemoving == nil {
            let snapshot = ownedByAccount
            Task { @MainActor [weak self] in
                guard let self, self.accountRemoving == nil else { return }
                try? await self.saveCache(snapshot, filename: LocalResources.ownedFilename)
            }
        }
    }

    /// High-priority direct ticket artwork lookup when the user opens a delisted,
    /// owned app's detail page without waiting for the list queue or RemoteZip.
    func fetchDelistedDetailArtwork(for appID: String) async {
        #if DEBUG
        if visualPreview { return }
        #endif
        guard let safeID = Self.sanitizedArtworkID(appID),
              safeID.allSatisfy({ $0.isASCII && $0.isNumber }),
              localArtwork(safeID) == nil,
              let accountID = apple.activeID,
              owned.contains(where: { $0.id == safeID }) else { return }
        let key = "\(accountID)|\(safeID)"
        guard !detailDelistedArtworkInFlight.contains(key) else { return }
        detailDelistedArtworkInFlight.insert(key)
        defer { detailDelistedArtworkInFlight.remove(key) }
        if let iconURL = await apple.ticketArtworkURL(appID: safeID, useCache: true) {
            guard !Task.isCancelled, apple.activeID == accountID else { return }
            backfillRemoteArtwork(iconURL, for: safeID)
            IconCache.prefetch([iconURL], size: 118, scope: "detail-\(safeID)")
        }
    }

    /// Results from local records or other regions can lack artwork; look it
    /// up across storefronts with tiered concurrency and incremental UI streaming
    /// so a single delisted app never stalls healthy icons behind 14 serial lookups.
    private func fillMissingArtwork(searchID id: UUID, store context: StoreContext, accountCountry: String?) async {
        func local(_ apps: [StoreApp]) -> [StoreApp] {
            apps.map { app in
                var app = app
                if app.iconURL == nil { app.iconURL = localArtwork(app.id) }
                return app
            }
        }
        publishSearchResults(primary: local(results), secondary: local(localResults))
        let missing = Array(Set((results + localResults)
            .filter { $0.iconURL == nil && !$0.id.isEmpty && $0.id.allSatisfy({ $0.isASCII && $0.isNumber }) }
            .map(\.id))).prefix(50)
        guard !missing.isEmpty else { return }
        _ = try? await StoreService.artworkStreaming(
            Array(missing),
            store: context,
            accountCountry: accountCountry,
            onBatch: { [weak self] delta in
                await MainActor.run {
                    guard let self, self.searchID == id, !delta.isEmpty else { return }
                    self.registerSharedArtwork(delta)
                    func filled(_ apps: [StoreApp]) -> [StoreApp] {
                        apps.map { app in
                            var app = app
                            if app.iconURL == nil { app.iconURL = delta[app.id] }
                            return app
                        }
                    }
                    self.publishSearchResults(primary: filled(self.results), secondary: filled(self.localResults))
                    self.lastRemoteResults = filled(self.lastRemoteResults)
                    self.lastLocalCandidates = filled(self.lastLocalCandidates)
                    IconCache.prefetch(Array(delta.values), size: 64, scope: "search-delta")
                }
            }
        )
    }

    nonisolated private static func mergeNameEntries(_ entries: [AppNameEntry]) -> [AppNameEntry] {
        var merged: [AppNameEntry] = []
        var indices: [String: Int] = [:]
        for entry in entries {
            let trimmedID = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }
            let key = "\(entry.platform.rawValue)|\(trimmedID)"
            if let index = indices[key] {
                let existing = merged[index]
                var combinedAliases = existing.aliases
                for candidate in [entry.name] + entry.aliases {
                    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && trimmed != existing.name && !combinedAliases.contains(trimmed) {
                        combinedAliases.append(trimmed)
                    }
                }
                merged[index] = AppNameEntry(id: existing.id, name: existing.name, aliases: combinedAliases,
                                             platform: existing.platform, source: existing.source)
            } else {
                indices[key] = merged.count
                merged.append(entry)
            }
        }
        return merged
    }

    private func publishSearchResults(primary: [StoreApp], secondary: [StoreApp], updatePrimary: Bool = true) {
        let cleanPrimary = AppSearchRanking.deduplicatePreservingOrder(primary)
        let primaryIDs = Set(cleanPrimary.map(\.id))
        let primaryBundles = Set(cleanPrimary.compactMap { app -> String? in
            let key = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return key.isEmpty ? nil : key
        })
        let cleanSecondary = AppSearchRanking.deduplicatePreservingOrder(secondary).filter { app in
            guard !primaryIDs.contains(app.id) else { return false }
            let bundleKey = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return bundleKey.isEmpty || !primaryBundles.contains(bundleKey)
        }
        if updatePrimary {
            results = cleanPrimary
        }
        localResults = cleanSecondary
    }

    nonisolated private static func findLocalMatches(
        term: String,
        platform: AppPlatform,
        known: [StoreApp],
        directory: [AppNameEntry]
    ) -> (candidates: [StoreApp], aliases: [String: [String]]) {
        let saved = AppSearchIndex.search(term, apps: known)
        let named = AppNameCatalog.searchWithAliases(term, platform: platform, entries: directory)
        let aliases = Dictionary(named.map { ($0.app.id, $0.aliases) }, uniquingKeysWith: { first, _ in first })
        let candidates = AppSearchRanking.mergeUnique(saved + named.map(\.app))
        return (candidates, aliases)
    }

    private func freshDelistedCache(for appID: String) -> Bool? {
        guard let cached = delistedStatusCache[appID],
              Date().timeIntervalSince(cached.date) < 600 else { return nil }
        return cached.delisted
    }

    private func applyCachedDelistedStatuses(to candidates: [StoreApp]) -> [StoreApp] {
        candidates.map { candidate in
            var item = candidate
            if !item.isDelisted, freshDelistedCache(for: item.id) == true {
                item.delisted = true
            }
            return item
        }
    }

    private func applyVerifiedDelistedStatuses(
        _ statuses: [String: StoreService.DelistedVerification],
        to candidates: [StoreApp],
        excludingIDs: Set<String>
    ) -> [StoreApp] {
        let now = Date()
        for (appID, status) in statuses where !excludingIDs.contains(appID) {
            switch status {
            case .delisted: delistedStatusCache[appID] = (now, true)
            case .listed: delistedStatusCache[appID] = (now, false)
            case .inconclusive: break
            }
        }
        return applyCachedDelistedStatuses(to: candidates)
    }

    private func applySearchArrangement(for term: String) {
        let enriched = applyCachedDelistedStatuses(to: lastLocalCandidates)
        lastLocalCandidates = enriched
        let arranged = AppSearchRanking.arrange(
            remote: lastRemoteResults,
            local: enriched,
            aliasesByID: lastLocalAliases,
            query: term,
            prioritizeDelisted: settings.prioritizeDelistedSearchResults
        )
        publishSearchResults(primary: arranged.results, secondary: arranged.localResults)
    }

    private func startDelistedVerificationIfNeeded(
        for term: String,
        context: StoreContext,
        accountCountry: String?,
        queryID: UUID
    ) {
        delistedVerifyTask?.cancel()
        delistedVerifyTask = nil
        guard term.count >= 2 else { return }
        let remoteListedSet = Set(lastRemoteResults.filter { $0.delisted != true }.map(\.id))
        let probeIDs = lastLocalCandidates.enumerated()
            .compactMap { offset, candidate -> (id: String, tier: Int, sparse: Bool, offset: Int)? in
                guard !remoteListedSet.contains(candidate.id),
                      !candidate.isDelisted,
                      freshDelistedCache(for: candidate.id) == nil else { return nil }
                let tier = AppSearchRanking.relevanceTier(
                    for: candidate, query: term, aliases: lastLocalAliases[candidate.id] ?? []
                )
                guard tier >= 2 else { return nil }
                return (candidate.id, tier, candidate.version.isEmpty && candidate.category.isEmpty, offset)
            }
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
                if lhs.sparse != rhs.sparse { return lhs.sparse && !rhs.sparse }
                return lhs.offset < rhs.offset
            }
            .prefix(15)
            .map(\.id)
        guard !probeIDs.isEmpty else { return }
        delistedVerifyTask = Task { @MainActor [weak self] in
            let verified = await StoreService.verifyDelistedStatuses(
                ids: probeIDs,
                store: context,
                accountCountry: accountCountry
            )
            guard !Task.isCancelled, let self,
                  self.searchID == queryID,
                  self.settings.store == context,
                  self.settings.prioritizeDelistedSearchResults,
                  case .keyword(let currentTerm)? = try? SearchQuery.parse(self.lastSearchTerm),
                  currentTerm == term else { return }
            let previouslyDelisted = Set(self.results.filter(\.isDelisted).map(\.id))
            _ = self.applyVerifiedDelistedStatuses(verified, to: [], excludingIDs: remoteListedSet)
            let hasNewPromotion = verified.contains { appID, status in
                status == .delisted && !remoteListedSet.contains(appID) && !previouslyDelisted.contains(appID)
            }
            if hasNewPromotion {
                self.applySearchArrangement(for: currentTerm)
            }
        }
    }

    private func reapplySearchOrdering() {
        guard case .keyword(let term)? = try? SearchQuery.parse(lastSearchTerm) else { return }
        applySearchArrangement(for: term)
        if settings.prioritizeDelistedSearchResults {
            let accountCountry = StoreService.country(forStorefront: apple.active?.storeFront ?? "")
            startDelistedVerificationIfNeeded(
                for: term,
                context: settings.store,
                accountCountry: accountCountry,
                queryID: searchID
            )
        } else {
            delistedVerifyTask?.cancel()
            delistedVerifyTask = nil
        }
    }

    private func updateLocalResults(for input: String? = nil) {
        localSearchTask?.cancel()
        let request = UUID(); localSearchID = request
        guard case .keyword(let term)? = try? SearchQuery.parse(input ?? lastSearchTerm) else { return }
        let context = settings.store, queryID = searchID, directory = nameCatalog
        let known = owned.map(\.storeApp) + favorites + downloads.jobs.map(\.app) + (appCatalog[settings.store.platform.rawValue] ?? [])
        let prioritize = settings.prioritizeDelistedSearchResults
        localSearchTask = Task {
            let match = await Task.detached(priority: .userInitiated) {
                Self.findLocalMatches(term: term, platform: context.platform, known: known, directory: directory)
            }.value
            guard !Task.isCancelled, localSearchID == request, searchID == queryID, settings.store == context else { return }
            let existingIcons = Dictionary(
                (results + localResults + lastLocalCandidates).compactMap { app in app.iconURL.map { (app.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            let enriched = applyCachedDelistedStatuses(to: match.candidates).map { item -> StoreApp in
                var copy = item
                if copy.iconURL == nil { copy.iconURL = existingIcons[copy.id] ?? localArtwork(copy.id) }
                return copy
            }
            lastLocalCandidates = enriched
            lastLocalAliases = match.aliases
            let currentRemote = lastRemoteResults.isEmpty ? results : lastRemoteResults
            let arranged = AppSearchRanking.arrange(remote: currentRemote,
                                                    local: enriched, aliasesByID: match.aliases,
                                                    query: term, prioritizeDelisted: prioritize)
            if !searching && !lastRemoteResults.isEmpty {
                // Background catalogs or late delisted probes can promote local matches;
                // update `results` together when promotions change so items never vanish.
                let shouldUpdatePrimary = results.map(\.id) != arranged.results.map(\.id)
                    || results.map(\.isDelisted) != arranged.results.map(\.isDelisted)
                publishSearchResults(
                    primary: shouldUpdatePrimary ? arranged.results : results,
                    secondary: arranged.localResults,
                    updatePrimary: shouldUpdatePrimary
                )
            } else {
                // Keep skeletons clear while remote search is in flight (or offline/preview)
                // without losing promoted local candidates into an unassigned `results` array.
                publishSearchResults(
                    primary: results,
                    secondary: arranged.results + arranged.localResults,
                    updatePrimary: false
                )
            }
        }
    }

    func loadNameCatalog() async {
        await cacheLoadTask?.value
        guard !catalogRequested else { return }
        catalogRequested = true
        #if DEBUG
        if visualPreview { return }
        #endif
        do {
            let entries = try await AppNameCatalog.updated()
            try Task.checkCancellation()
            nameCatalog = Self.mergeNameEntries(entries + AppNameCatalog.bundled())
            cacheWrites.async { try? LocalResources.save(entries, filename: AppNameCatalog.cacheFile) }
            updateLocalResults()
        } catch { } // Bundled and cached names remain searchable without a connection.
    }

    /// Follow the new account: confirm the change, show its own storefront
    /// (the region can still be changed by hand afterwards) and sync its
    /// purchases in the background.
    private func accountChanged(to id: String?) {
        // Re-login and token refresh select the same account again: not a switch.
        guard id != lastAccountID else { return }
        accountSyncTask?.cancel()
        accountSyncTask = nil
        ownedRefreshTask?.cancel()
        ownedRefreshTask = nil
        for task in prepareTasks.values { task.cancel() }
        prepareTasks.removeAll()
        prepareTokens.removeAll()
        preparingDownloads.removeAll()
        let previous = lastAccountID
        lastAccountID = id
        if isImportingBackup {
            // Backup import restores its own storefront settings and displays its own summary banner.
            return
        }
        guard let id, let account = apple.accounts.first(where: { $0.id == id }) else {
            // Removing the signed-in account reports its own confirmation.
            if let previous, apple.accounts.contains(where: { $0.id == previous }) { infoMessage = AppText.text("已退出登录") }
            return
        }
        infoMessage = AppText.text("已切换到 \(account.displayName(order: settings.accountNameOrder))")
        let switchedID = id
        let storefrontCountry = StoreService.country(forStorefront: account.storeFront)
        let debounce = tabs.id == .accounts
        // Debounce rapid account taps on the Accounts page so switching through several accounts
        // does not contend with the floating notice animation or fire redundant network requests.
        accountSyncTask = Task { @MainActor [weak self] in
            if debounce {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled, let self, self.lastAccountID == switchedID else { return }
            if let country = storefrontCountry, self.settings.store.country != country {
                // Changing the region re-runs the search (see settings).
                self.settings.store.country = country
            } else if self.hasSearched {
                self.search()
            }
            // Item 124: switching accounts also auto-refreshes the
            // home chart (search page) — the purchased list is
            // refreshed by refreshOwned() below. Both pages have
            // already popped back to their roots (item 123).
            self.refreshGrossingChart(showHeaderSpinner: true)
            #if DEBUG
            if self.visualPreview { return }
            #endif
            self.purchasedTapRefreshing = true
            await self.refreshOwned()
            self.purchasedTapRefreshing = false
        }
    }

    func ensureOwnedLoaded() async {
        await cacheLoadTask?.value
        #if DEBUG
        if visualPreview { return }
        #endif
        guard let id = apple.activeID, ownedByAccount[id] == nil, !ownedLoading,
              ownedAutoAttempted.insert(id).inserted else { return }
        await refreshOwned()
    }

    func cancelSearch() { searchTask?.cancel(); localSearchTask?.cancel(); delistedVerifyTask?.cancel(); delistedVerifyTask = nil; searchID = UUID(); searching = false; hasSearched = !results.isEmpty || !localResults.isEmpty; searchError = nil }
    func clearSearch() {
        cancelSearch(); searchText = ""; results = []; localResults = []; hasSearched = false; lastSearchTerm = ""
        lastRemoteResults = []; lastLocalCandidates = []; lastLocalAliases = [:]; resultsContext = nil
    }
    func isFavorite(_ app: StoreApp) -> Bool { favorites.contains { $0.id == app.id } }
    func toggleFavorite(_ app: StoreApp) {
        let previous = favoriteTask
        favoriteTask = Task {
            await previous?.value
            await changeFavorite(app)
        }
    }
    private func changeFavorite(_ app: StoreApp) async {
        guard !cacheLoading else { infoMessage = AppText.text("正在载入本地记录，请稍后重试"); return }
        guard favoritesStorageError == nil else { errorMessage = favoritesStorageError; return }
        var next = favorites
        let following = !next.contains(where: { $0.id == app.id })
        let previousIndex = next.firstIndex { $0.id == app.id } ?? 0
        if following { next.insert(app, at: 0) } else { next.removeAll { $0.id == app.id } }
        do { try await saveCache(next, filename: "favorites.json"); favorites = next; updateLocalResults() }
        catch { errorMessage = AppText.text("关注保存失败：\(error.localizedDescription)"); return }
        if following {
            // Start the record now, so price changes count from this moment.
            Task { await checkWatched(force: true) }
            if settings.watchNotifications {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        } else {
            let previousRecords = watch.filter { $0.value.id == app.id }
            watch = watch.filter { $0.value.id != app.id }
            persistWatch()
            undoNotice = UndoNotice(message: AppText.text("已取消关注 \(app.name)")) { [weak self] notice in
                guard let self, !self.isFavorite(app) else { return }
                let previous = self.favoriteTask
                self.favoriteTask = Task {
                    await previous?.value
                    guard !self.isFavorite(app) else { return }
                    var restored = self.favorites
                    restored.insert(app, at: min(previousIndex, restored.count))
                    do {
                        try await self.saveCache(restored, filename: "favorites.json")
                        self.favorites = restored
                        self.watch.merge(previousRecords) { current, _ in current }
                        self.persistWatch(); self.updateLocalResults()
                    }
                    catch {
                        self.errorMessage = error.localizedDescription
                        self.rearmUndoNotice(notice)
                    }
                }
            }
        }
    }

    /// The storefront followed apps are checked in: the signed-in account's,
    /// else the search region.
    var watchCountry: String {
        (apple.active.flatMap { StoreService.country(forStorefront: $0.storeFront) } ?? settings.store.country).uppercased()
    }
    func watchRecord(_ id: String) -> WatchRecord? { watch[WatchRecord.key(id: id, country: watchCountry)] }

    typealias WatchEvent = (app: StoreApp, change: WatchChange, currency: String, country: String)

    /// Looks up every followed app and records version, price and removal
    /// changes in the account's storefront, and prices in the comparison
    /// storefronts. Runs at most every three hours unless forced or the list
    /// changed. Returns the changes worth a notification.
    @discardableResult
    func checkWatched(force: Bool = false) async -> [WatchEvent] {
        await cacheLoadTask?.value
        #if DEBUG
        if visualPreview { return [] }
        #endif
        let apps = favorites
        let ids = Set(apps.map(\.id))
        let primary = watchCountry
        var countries = [primary]
        for country in settings.priceRegions.map({ $0.uppercased() }) where !countries.contains(country) { countries.append(country) }
        let keys = ids.union(countries.map { "@" + $0 })
        guard !apps.isEmpty else { return [] }
        if watchChecking {
            // An app followed during a check gets its own check right after.
            if force { watchRecheck = true }
            return []
        }
        if !force, let checked = watchChecked, checked.keys == keys, Date().timeIntervalSince(checked.date) < 3 * 3600 { return [] }
        watchChecking = true
        defer { watchChecking = false }
        var listings: [String: [String: StoreApp]] = [:]
        await withTaskGroup(of: (String, [String: StoreApp]?).self) { group in
            for country in countries {
                group.addTask { (country, try? await StoreService.lookup(ids: Array(ids), country: country)) }
            }
            // A failed request says nothing about the apps: that storefront's records stay as they are.
            for await (country, found) in group { if let found { listings[country] = found } }
        }
        guard var found = listings[primary] else { return [] }
        // The list lookup can leave out an app now and then: ask once more,
        // together, for apps that just went missing before treating them as
        // removed from sale. Apps already known to be removed aren't asked again.
        let missing = apps.map(\.id).filter { id in
            guard found[id] == nil, let record = watch[WatchRecord.key(id: id, country: primary)] else { return false }
            return record.listed && !record.delisted
        }
        var unsure = Set<String>()
        if !missing.isEmpty {
            if let again = try? await StoreService.lookup(ids: missing, country: primary) {
                found.merge(again) { first, _ in first }
            } else {
                // No answer: those records stay as they are this time.
                unsure = Set(missing)
            }
        }
        listings[primary] = found
        guard !Task.isCancelled, primary == watchCountry else { return [] }
        var records = watch
        var events: [WatchEvent] = []
        var refreshed = favorites
        // Skip apps unfollowed while the lookups were running.
        for app in apps where refreshed.contains(where: { $0.id == app.id }) {
            for (country, found) in listings where !(country == primary && unsure.contains(app.id)) {
                let key = WatchRecord.key(id: app.id, country: country)
                let listing = found[app.id]
                let result = WatchService.update(records[key], id: app.id, country: country, listing: listing)
                records[key] = result.record
                // Other storefronts only matter for their prices.
                let changes = country == primary ? result.changes : result.changes.filter {
                    if case .priceDrop = $0 { return true }; if case .free = $0 { return true }; return false
                }
                events += changes.filter { WatchService.notifies($0, target: settings.targetPrices ? result.record.target : nil) }
                    .map { (app: listing ?? app, change: $0, currency: result.record.currency, country: country) }
            }
            // Keep the list's version and price current.
            if let listing = found[app.id], let index = refreshed.firstIndex(where: { $0.id == app.id }) {
                var updated = refreshed[index]
                if !listing.version.isEmpty { updated.version = listing.version }
                updated.price = listing.price; updated.priceValue = listing.priceValue; updated.currency = listing.currency
                if updated.iconURL == nil { updated.iconURL = listing.iconURL }
                refreshed[index] = updated
            }
        }
        let followed = Set(favorites.map(\.id))
        watch = records.filter { followed.contains($0.value.id) }
        watchChecked = (Date(), keys)
        persistWatch()
        if refreshed != favorites {
            let metadata = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let previous = favoriteTask
            favoriteTask = Task {
                await previous?.value
                let next = self.favorites.map { metadata[$0.id] ?? $0 }
                do { try await self.saveCache(next, filename: "favorites.json"); self.favorites = next }
                catch { self.errorMessage = AppText.text("关注保存失败：\(error.localizedDescription)") }
            }
        }
        if watchRecheck {
            watchRecheck = false
            Task { await self.checkWatched(force: true) }
        }
        return events
    }

    /// Sets or clears the price at which a followed app's drop is announced.
    func setWatchTarget(_ target: Double?, id: String, country: String) {
        let key = WatchRecord.key(id: id, country: country)
        guard watch[key] != nil else { return }
        watch[key]?.target = target.flatMap { $0 > 0 ? $0 : nil }
        persistWatch()
    }

    private func persistWatch() {
        let snapshot = watch
        cacheWrites.async { try? LocalResources.save(snapshot, filename: "watch.json") }
    }

    /// One notification for the changes a background check found.
    func notifyWatchChanges(_ events: [WatchEvent]) {
        let primary = watchCountry
        let lines = events.compactMap { event in
            WatchService.message(event.change, currency: event.currency).map { message in
                event.country == primary
                    ? AppText.text("\(event.app.name)：\(message)")
                    : AppText.text("\(event.app.name)（\(StoreRegions.name(event.country))）：\(message)")
            }
        }
        guard !lines.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = lines.count == 1 ? AppText.text("关注的应用有变化") : AppText.text("\(lines.count) 条关注应用变化")
        let shown = lines.prefix(4).joined(separator: "\n")
        content.body = lines.count > 4 ? shown + "\n" + AppText.text("等") : shown
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "watch-" + UUID().uuidString, content: content, trigger: nil))
    }

    private func remember(_ term: String) {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = searchHistory.firstIndex(where: { $0.term == term }) {
            var item = searchHistory.remove(at: index); item.count += 1; item.lastUsed = Date(); searchHistory.insert(item, at: 0)
        } else { searchHistory.insert(SearchHistoryItem(term: term, count: 1, lastUsed: Date()), at: 0) }
        searchHistory = Array(searchHistory.prefix(50)); persistHistory()
    }
    func removeHistory(_ term: String) {
        searchHistory.removeAll { $0.term == term }
        persistHistory()
    }
    func clearHistory() {
        searchHistory.removeAll()
        persistHistory()
    }


    func removeDownloadsBatchImmediately(jobIDs: Set<UUID>) async throws {
        guard !jobIDs.isEmpty else { return }
        let removed = try await downloads.removeBatch(jobIDs)
        if removed > 0 {
            FairPlayPresentation.shared.markFilesChanged()
        }
    }

    func undoLastAction() {
        let notice = undoNotice; undoNotice = nil
        guard let notice, Date().timeIntervalSince(notice.created) < UndoNotice.duration else { return }
        notice.restore(notice)
    }
    private func rearmUndoNotice(_ notice: UndoNotice) {
        guard undoNotice == nil, Date().timeIntervalSince(notice.created) < UndoNotice.duration else { return }
        undoNotice = notice
    }
    private func persistHistory() {
        let snapshot = searchHistory
        cacheWrites.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                LocalResources.defaults.set(data, forKey: LocalResources.searchHistory)
            }
        }
    }

    func loadVersions(for app: StoreApp, force: Bool = false, official: Bool = false) async throws -> [AppVersion] {
        #if DEBUG
        if visualPreview {
            var list = [AppVersion(id: "123456789", version: "3.2.1", source: "版本资料"),
                        AppVersion(id: "123456788", version: "3.1.0", source: "版本资料")]
            if ProcessInfo.processInfo.arguments.contains("--version-dates-preview") {
                list.append(AppVersion(id: "123456787", version: "2.0.0", source: "版本资料"))
            }
            return list
        }
        #endif
        let context = settings.store
        if official, let account = apple.activeID {
            // Apple's list costs a signed request: reuse it for a while, so
            // opening the same app again does not ask Apple again.
            let key = "\(account)|\(context.platform.rawValue)|\(context.country)|\(app.id)"
            if !force, let hit = officialVersionCache[key], Date().timeIntervalSince(hit.date) < 30 * 60 {
                let cachedNames = context.platform == .iOS ? await versions.cachedVersionMap(appID: app.id, sources: settings.versionSources) : [:]
                let reconciled = await reconcileVersionEntries(hit.versions, for: app, platform: context.platform, extraNames: cachedNames)
                if reconciled != hit.versions { officialVersionCache[key] = (hit.date, reconciled) }
                return reconciled
            }
            let list = try await appleVersions(for: app, context: context, force: force)
            officialVersionCache[key] = (Date(), list)
            return list
        }
        if context.platform == .tvOS {
            guard let listing = try await StoreService.platformApp(app.id, store: context),
                  let id = listing.externalVersionID, !id.isEmpty else { return [] }
            return [AppVersion(id: id, version: listing.version.isEmpty ? AppVersion.unknown : listing.version, source: "Apple TV")]
        }
        var list = try await versions.thirdParty(app.id, sources: settings.versionSources, force: force)
        list = await reconcileVersionEntries(list, for: app, platform: context.platform, extraNames: [:])
        if let account = apple.activeID {
            let key = "\(account)|\(context.platform.rawValue)|\(context.country)|\(app.id)"
            if let hit = officialVersionCache[key] {
                var names: [String: String] = [:]
                for item in list {
                    names[item.id] = VersionService.preferredVersion(item.version, over: names[item.id] ?? AppVersion.unknown, rejectingID: item.id)
                }
                let reconciled = await reconcileVersionEntries(hit.versions, for: app, platform: context.platform, extraNames: names)
                if reconciled != hit.versions { officialVersionCache[key] = (hit.date, reconciled) }
            }
        }
        return list
    }

    private func cachedOfficialVersions(platform: AppPlatform, appID: String) -> [AppVersion] {
        let countryKey = "|\(platform.rawValue)|\(settings.store.country)|\(appID)"
        if let direct = officialVersionCache.first(where: { $0.key.hasSuffix(countryKey) })?.value.versions {
            return direct
        }
        return officialVersionCache.first(where: {
            $0.key.contains("|\(platform.rawValue)|") && $0.key.hasSuffix("|\(appID)")
        })?.value.versions ?? []
    }

    private func reconcileVersionEntries(
        _ entries: [AppVersion],
        for app: StoreApp,
        platform: AppPlatform,
        extraNames: [String: String]
    ) async -> [AppVersion] {
        guard !entries.isEmpty else { return entries }
        let cachedMeta = await metadataStore.cached(entries.map {
            VersionMetadataStore.key(platform: platform, appID: app.id, versionID: $0.id)
        })
        let storeVersion = VersionService.sanitizedVersion(app.version, rejectingID: app.externalVersionID)
        return entries.enumerated().map { index, entry in
            var updated = entry
            let key = VersionMetadataStore.key(platform: platform, appID: app.id, versionID: entry.id)
            let storeCandidate = entry.id == app.externalVersionID ? storeVersion : AppVersion.unknown
            let meta = cachedMeta[key]
            let cachedCandidate: String = {
                guard let meta else { return "" }
                if (meta.metadataSchema ?? 0) < 2,
                   VersionService.versionPreference(meta.version, rejectingID: entry.id) < 2,
                   VersionService.isLikelyStaleLatestFallback(
                       meta.version, versionID: entry.id, appVersion: app.version,
                       versions: entries, cachedMetadata: cachedMeta,
                       rowIndex: index, rowReleased: meta.released
                   ) {
                    return ""
                }
                if meta.version == AppVersion.unknown, (meta.metadataSchema ?? 0) < VersionMetadata.currentSchema {
                    return ""
                }
                return meta.version
            }()
            let extraRaw = extraNames[entry.id] ?? ""
            let extraCandidate = (VersionService.versionPreference(extraRaw, rejectingID: entry.id) < 2 &&
                VersionService.isLikelyStaleLatestFallback(
                    extraRaw, versionID: entry.id, appVersion: app.version,
                    versions: entries, cachedMetadata: cachedMeta, rowIndex: index
                )) ? "" : extraRaw
            let entryCandidate = (VersionService.versionPreference(entry.version, rejectingID: entry.id) < 2 &&
                VersionService.isLikelyStaleLatestFallback(
                    entry.version, versionID: entry.id, appVersion: app.version,
                    versions: entries, cachedMetadata: cachedMeta, rowIndex: index
                )) ? "" : entry.version
            let metaIsLegacyUnseparated = meta != nil && meta?.bundleShortVersion == nil &&
                (meta?.metadataSchema ?? 0) < VersionMetadata.currentSchema
            updated.version = VersionService.bestVersion(
                metaIsLegacyUnseparated
                    ? [storeCandidate, extraCandidate, entryCandidate, cachedCandidate]
                    : [storeCandidate, cachedCandidate, extraCandidate, entryCandidate],
                rejectingID: entry.id
            )
            return updated
        }
    }

    /// Claims a free app's license into the active account's Purchased history without starting
    /// a download. Returns `true` when newly added, or `false` if already owned.
    func claimFreeAppLicense(_ app: StoreApp) async throws -> Bool {
        guard app.isFree else {
            throw ToolError.message(AppText.text("仅免费应用支持直接添加到已购项目"))
        }
        let newlyClaimed = try await apple.claimFreeLicense(
            appID: app.id,
            store: settings.store,
            useCache: true
        )
        invalidateOfficialVersionCache(for: app.id)
        if let accountID = apple.activeID, !owned.contains(where: { $0.id == app.id }) {
            let entry = OwnedApp(
                id: app.id,
                bundleID: app.bundleID,
                name: app.name,
                version: app.version,
                purchaseDate: Date(),
                iconURL: app.iconURL
            )
            owned.insert(entry, at: 0)
            // Only persist back to `ownedByAccount` when this account has already loaded its
            // full purchase history; otherwise keep `nil` so the Purchased tab still runs its
            // initial full sync.
            if ownedByAccount[accountID] != nil {
                ownedByAccount[accountID] = owned
                let snapshot = ownedByAccount
                Task { try? await self.saveCache(snapshot, filename: LocalResources.ownedFilename) }
            }
        }
        return newlyClaimed
    }

    func invalidateOfficialVersionCache(for appID: String) {
        let suffix = "|\(appID)"
        officialVersionCache = officialVersionCache.filter { !$0.key.hasSuffix(suffix) }
    }

    /// Every version Apple lists for the active account. Never claims a license.
    private func appleVersions(for app: StoreApp, context: StoreContext, force: Bool) async throws -> [AppVersion] {
        var seen = Set<String>()
        let asset = try await apple.asset(appID: app.id, versionID: nil, store: context,
                                          useCache: true, allowLicenseAcquisition: false)
        if let ticketIcon = asset.app.iconURL {
            backfillRemoteArtwork(ticketIcon, for: app.id)
        }
        let third = context.platform == .iOS ? (try? await versions.thirdParty(app.id, sources: settings.versionSources, force: force)) ?? [] : []
        var names: [String: String] = [:]
        for item in third {
            names[item.id] = VersionService.preferredVersion(item.version, over: names[item.id] ?? AppVersion.unknown, rejectingID: item.id)
        }
        let appleIDs = asset.externalVersionIDs.isEmpty ? [asset.app.externalVersionID ?? ""] : Array(asset.externalVersionIDs.reversed())
        let mergedEntries = Self.mergeOfficialAndThirdPartyVersions(appleIDs: appleIDs, thirdParty: third)
        let cachedMeta = await metadataStore.cached(mergedEntries.map {
            VersionMetadataStore.key(platform: context.platform, appID: app.id, versionID: $0.id)
        })
        return mergedEntries.map { entry in
            let id = entry.id
            let metaKey = VersionMetadataStore.key(platform: context.platform, appID: app.id, versionID: id)
            let meta = cachedMeta[metaKey]
            let metaIsLegacyUnseparated = meta != nil && meta?.bundleShortVersion == nil &&
                (meta?.metadataSchema ?? 0) < VersionMetadata.currentSchema
            let ticketVersion = id == asset.app.externalVersionID ? asset.app.version : ""
            let storeVersion = id == app.externalVersionID ? app.version : ""
            let thirdPartyVersion = names[id] ?? ""
            let cachedVersion = meta?.version ?? ""
            let known = VersionService.bestVersion(
                metaIsLegacyUnseparated
                    ? [storeVersion, thirdPartyVersion, cachedVersion, ticketVersion]
                    : [storeVersion, cachedVersion, thirdPartyVersion, ticketVersion],
                rejectingID: id
            )
            return AppVersion(id: id, version: known, source: entry.source)
        }
    }

    /// Merges Apple's official version ID list with third-party historical IDs so
    /// re-listed apps whose `softwareVersionExternalIdentifiers` were truncated by
    /// Apple still expose pre-delisting versions to owned accounts.
    nonisolated static func mergeOfficialAndThirdPartyVersions(
        appleIDs: [String],
        thirdParty: [AppVersion]
    ) -> [(id: String, source: String)] {
        var seen = Set<String>()
        var official: [(id: String, source: String)] = []
        official.reserveCapacity(appleIDs.count)
        for raw in appleIDs {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            official.append((id: id, source: "Apple"))
        }
        var extra: [(id: String, source: String)] = []
        for item in thirdParty {
            let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let src = item.source.trimmingCharacters(in: .whitespacesAndNewlines)
            extra.append((id: id, source: src.isEmpty ? "Apple" : src))
        }
        guard !extra.isEmpty else { return official }
        var indexed = (official + extra).enumerated().map { ($0.offset, $0.element) }
        indexed.sort { lhs, rhs in
            let lNum = UInt64(lhs.1.id)
            let rNum = UInt64(rhs.1.id)
            if let lNum, let rNum, lNum != rNum { return lNum > rNum }
            return lhs.0 < rhs.0
        }
        return indexed.map(\.1)
    }

    func cachedVersionMetadata(app: StoreApp, versionIDs: [String]) async -> [String: VersionMetadata] {
        #if DEBUG
        if visualPreview {
            var result: [String: VersionMetadata] = [:]
            for id in versionIDs { result[id] = try? await versionMetadata(app: app, versionID: id, includingIcon: false) }
            return result
        }
        #endif
        let platform = settings.store.platform
        let keys = Dictionary(versionIDs.map { (VersionMetadataStore.key(platform: platform, appID: app.id, versionID: $0), $0) },
                              uniquingKeysWith: { first, _ in first })
        let found = await metadataStore.cached(Array(keys.keys))
        return Dictionary(found.compactMap { key, value in keys[key].map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
    }

    /// Reconciles any cached version list entries when higher-preference metadata arrives.
    func reconcileVersionNumber(platform: AppPlatform, appID: String, versionID: String, version: String, replaceStaleDotless: Bool = false) async {
        let normalized = VersionService.sanitizedVersion(version, rejectingID: versionID)
        let incomingScore = VersionService.versionPreference(normalized, rejectingID: versionID)
        if !replaceStaleDotless && normalized == AppVersion.unknown { return }
        for (cacheKey, var cached) in officialVersionCache where cacheKey.hasSuffix("|\(platform.rawValue)|\(settings.store.country)|\(appID)") || cacheKey.contains("|\(platform.rawValue)|") && cacheKey.hasSuffix("|\(appID)") {
            var changed = false
            for index in cached.versions.indices where cached.versions[index].id == versionID {
                let current = cached.versions[index].version
                let currentScore = VersionService.versionPreference(current, rejectingID: versionID)
                let next: String
                if replaceStaleDotless && currentScore <= 1 && (incomingScore >= currentScore || normalized == AppVersion.unknown) {
                    next = normalized
                } else if normalized != AppVersion.unknown {
                    next = VersionService.preferredVersion(normalized, over: current, rejectingID: versionID)
                } else {
                    continue
                }
                if next != current {
                    cached.versions[index].version = next
                    changed = true
                }
            }
            if changed { officialVersionCache[cacheKey] = cached }
        }
        await versions.reconcile(appID: appID, versionID: versionID, version: normalized, replaceDotless: replaceStaleDotless)
        let metaKey = VersionMetadataStore.key(platform: platform, appID: appID, versionID: versionID)
        await metadataStore.upgradeCachedVersion(metaKey, version: normalized, replaceDotless: replaceStaleDotless)
    }

    /// The version number and date of one version, read from Apple. Lookups
    /// are cached and run one at a time.
    func versionMetadata(app: StoreApp, versionID: String, includingIcon: Bool = true,
                         knownVersion: String? = nil,
                         knownVersions: [AppVersion] = [],
                         onMetadata: (@MainActor @Sendable (VersionMetadata) -> Void)? = nil) async throws -> VersionMetadata {
        #if DEBUG
        if visualPreview {
            let newest = versionID == "123456789"
            let datesPreview = ProcessInfo.processInfo.arguments.contains("--version-dates-preview")
            let age = versionID == "123456787" ? 800 : newest ? 2 : 10
            return VersionMetadata(version: versionID == "123456787" ? "2.0.0" : newest ? "3.2.1" : "3.1.0",
                                   released: datesPreview ? Calendar.current.date(byAdding: .day, value: -age, to: Date()) : Date(timeIntervalSince1970: 1_714_694_400),
                                   packageSize: newest ? 128_000_000 : 96_000_000,
                                   iconAvailable: includingIcon && ProcessInfo.processInfo.arguments.contains("--version-icons-preview") &&
                                       !(ProcessInfo.processInfo.arguments.contains("--version-icon-missing-preview") && !newest))
        }
        #endif
        let platform = settings.store.platform
        let useCache = true
        let metadataStore = self.metadataStore
        let key = VersionMetadataStore.key(platform: platform, appID: app.id, versionID: versionID)
        let effectiveVersions = knownVersions.isEmpty ? cachedOfficialVersions(platform: platform, appID: app.id) : knownVersions
        let sanitizedKnown = knownVersion.map { VersionService.sanitizedVersion($0, rejectingID: versionID) } ?? AppVersion.unknown
        let knownWasStaleFallback = VersionService.versionPreference(sanitizedKnown, rejectingID: versionID) < 2 &&
            VersionService.isLikelyStaleLatestFallback(
                sanitizedKnown, versionID: versionID, appVersion: app.version, versions: effectiveVersions
            )
        let safeKnown = knownWasStaleFallback ? AppVersion.unknown : sanitizedKnown
        let baselineKnown = VersionService.bestVersion([
            safeKnown,
            versionID == app.externalVersionID ? app.version : ""
        ], rejectingID: versionID)
        let appVersionSnapshot = app.version
        let allowCachedMeta: @Sendable (VersionMetadata) -> Bool = { candidate in
            let schema = candidate.metadataSchema ?? 0
            if candidate.version == AppVersion.unknown, schema < VersionMetadata.currentSchema {
                return false
            }
            if schema < 2,
               VersionService.versionPreference(candidate.version, rejectingID: versionID) < 2,
               VersionService.isLikelyStaleLatestFallback(
                   candidate.version, versionID: versionID, appVersion: appVersionSnapshot,
                   versions: effectiveVersions, rowReleased: candidate.released
               ) {
                return false
            }
            return true
        }
        let previousCached = await metadataStore.cached(key)
        let previousWasStale = previousCached.map { !allowCachedMeta($0) } ?? false
        let loaded = try await metadataStore.load(
            key,
            requiringPackageSize: true,
            requiringIcon: includingIcon,
            knownVersion: baselineKnown == AppVersion.unknown ? nil : baselineKnown,
            allowCached: allowCachedMeta
        ) { [apple] in
            try await Self.fetchVersionMetadata(
                apple: apple,
                app: app,
                platform: platform,
                versionID: versionID,
                useCache: useCache,
                includingIcon: includingIcon,
                baselineKnown: baselineKnown,
                appVersionSnapshot: appVersionSnapshot,
                effectiveVersions: effectiveVersions,
                key: key,
                metadataStore: metadataStore,
                onMetadata: onMetadata
            )
        }
        await reconcileVersionNumber(platform: platform, appID: app.id, versionID: versionID,
                                     version: loaded.version, replaceStaleDotless: previousWasStale || knownWasStaleFallback)
        if app.iconURL == nil, loaded.iconAvailable == true {
            failedArtworkVersionKeys.remove(key)
            promoteCachedVersionIconIfNeeded(appID: app.id, platform: platform, versionIDs: [versionID])
        }
        return loaded
    }

    /// Runs remote ZIP inspection and PNG normalization off `@MainActor` so scrolling never
    /// competes with main-thread layout or rendering.
    private nonisolated static func fetchVersionMetadata(
        apple: AppleService,
        app: StoreApp,
        platform: AppPlatform,
        versionID: String,
        useCache: Bool,
        includingIcon: Bool,
        baselineKnown: String,
        appVersionSnapshot: String,
        effectiveVersions: [AppVersion],
        key: String,
        metadataStore: VersionMetadataStore,
        onMetadata: (@MainActor @Sendable (VersionMetadata) -> Void)?
    ) async throws -> VersionMetadata {
        let ticket = try await apple.versionTicketDetails(appID: app.id, versionID: versionID, useCache: useCache)
        var ticketVersion = ticket.displayVersion
        if VersionService.isLikelyStaleLatestFallback(
               ticketVersion, versionID: versionID, appVersion: appVersionSnapshot, versions: effectiveVersions
           ) {
            let buildCandidate = VersionService.sanitizedVersion(ticket.buildVersion, rejectingID: versionID)
            if buildCandidate != AppVersion.unknown,
               !VersionService.isLikelyStaleLatestFallback(
                   buildCandidate, versionID: versionID, appVersion: appVersionSnapshot, versions: effectiveVersions
               ) {
                ticketVersion = buildCandidate
            } else {
                ticketVersion = ""
            }
        }
        let baselinePref = VersionService.versionPreference(baselineKnown, rejectingID: versionID)
        let ticketPref = VersionService.versionPreference(ticketVersion, rejectingID: versionID)
        let trustedMarketing = baselinePref >= 2 ? baselineKnown : nil
        let preferredForRemoteZip = trustedMarketing ?? ((ticketPref >= baselinePref && !ticketVersion.isEmpty && baselinePref == 0) ? nil : (baselineKnown == AppVersion.unknown ? nil : baselineKnown))
        let previewVersion = trustedMarketing ?? ((ticketPref >= baselinePref && !ticketVersion.isEmpty) ? ticketVersion : baselineKnown)
        if previewVersion != AppVersion.unknown || ticket.fileSize != nil {
            await onMetadata?(VersionMetadata(version: previewVersion, released: nil,
                                              packageSize: ticket.fileSize, ticketChecked: true,
                                              metadataSchema: VersionMetadata.currentSchema))
        }
        do {
            let forwardMetadata: (@Sendable (VersionMetadata) async -> Void)? = onMetadata.map { handler in
                { @Sendable value in await handler(value) }
            }
            let resources = try await RemoteZip.versionResources(
                HTTPRangeReader(url: ticket.url),
                includingIcon: includingIcon,
                preferredVersion: preferredForRemoteZip,
                onMetadata: forwardMetadata
            )
            var metadata = resources.metadata
            if let trustedMarketing {
                metadata.version = trustedMarketing
            } else if metadata.version == AppVersion.unknown && !ticketVersion.isEmpty {
                metadata.version = ticketVersion
            }
            metadata.ticketChecked = true
            metadata.metadataSchema = VersionMetadata.currentSchema
            if metadata.packageSize == nil { metadata.packageSize = ticket.fileSize }
            if let icon = resources.icon {
                do { try await metadataStore.saveIcon(icon, key: key) }
                catch { metadata.iconAvailable = nil }
            }
            return metadata
        } catch RemoteZip.Failure.notFound where previewVersion != AppVersion.unknown || ticket.fileSize != nil,
                RemoteZip.Failure.unreadable where previewVersion != AppVersion.unknown || ticket.fileSize != nil {
            // Never permanently mark iconAvailable = false when Info.plist itself could not be read;
            // transient range/ZIP failures stay retryable instead of poisoning the icon cache.
            return VersionMetadata(version: previewVersion, released: nil,
                                   packageSize: ticket.fileSize, iconAvailable: nil,
                                   ticketChecked: true, metadataSchema: VersionMetadata.currentSchema)
        }
    }

    func versionMetadataKey(app: StoreApp, versionID: String) -> String {
        VersionMetadataStore.key(platform: settings.store.platform, appID: app.id, versionID: versionID)
    }

    var isVisualPreview: Bool {
        #if DEBUG
        return visualPreview
        #else
        return false
        #endif
    }

    func cachedSatisfiedVersionMetadata(app: StoreApp, versionID: String, requiringIcon: Bool) async -> VersionMetadata? {
        #if DEBUG
        if visualPreview { return nil }
        #endif
        let platform = settings.store.platform
        let result = await metadataStore.satisfiedCached(
            VersionMetadataStore.key(platform: platform, appID: app.id, versionID: versionID),
            requiringPackageSize: true,
            requiringIcon: requiringIcon
        )
        if app.iconURL == nil, result?.iconAvailable == true {
            promoteCachedVersionIconIfNeeded(appID: app.id, platform: platform, versionIDs: [versionID])
        }
        return result
    }

    func cachedVersionIcon(app: StoreApp, versionID: String) async -> Data? {
        #if DEBUG
        if visualPreview {
            guard ProcessInfo.processInfo.arguments.contains("--version-icons-preview"),
                  !(ProcessInfo.processInfo.arguments.contains("--version-icon-missing-preview") && versionID != "123456789") else { return nil }
            // Explicit preview-only samples, not claimed to be historical store artwork.
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120), format: format).pngData { context in
                (versionID == "123456789" ? UIColor.systemOrange : UIColor.systemBlue).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
                ("示例" as NSString).draw(at: CGPoint(x: 22, y: 42), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 36, weight: .bold), .foregroundColor: UIColor.white])
            }
        }
        #endif
        return await metadataStore.icon(VersionMetadataStore.key(
            platform: settings.store.platform, appID: app.id, versionID: versionID))
    }

    func resolvedLatestVersionID(appID: String, platform: AppPlatform) -> String? {
        resolvedLatestVersionIDs["\(platform.rawValue)|\(appID)"]
    }

    func isPreparingDownload(appID: String, platform: AppPlatform, versionID: String? = nil) -> Bool {
        let direct = DownloadTargetKey(appID: appID, platform: platform, versionID: versionID)
        if preparingDownloads.contains(direct) { return true }
        if direct.versionID == nil, let latest = resolvedLatestVersionID(appID: appID, platform: platform) {
            return preparingDownloads.contains(DownloadTargetKey(appID: appID, platform: platform, versionID: latest))
        }
        if let versionID = direct.versionID, versionID == resolvedLatestVersionID(appID: appID, platform: platform) {
            return preparingDownloads.contains(DownloadTargetKey(appID: appID, platform: platform, versionID: nil))
        }
        return false
    }

    func cancelDownloadPreparation(appID: String, platform: AppPlatform, versionID: String? = nil) {
        let direct = DownloadTargetKey(appID: appID, platform: platform, versionID: versionID)
        var keys = [direct]
        if direct.versionID == nil, let latest = resolvedLatestVersionID(appID: appID, platform: platform) {
            keys.append(DownloadTargetKey(appID: appID, platform: platform, versionID: latest))
        } else if let versionID = direct.versionID, versionID == resolvedLatestVersionID(appID: appID, platform: platform) {
            keys.append(DownloadTargetKey(appID: appID, platform: platform, versionID: nil))
        }
        for key in keys {
            prepareTasks.removeValue(forKey: key)?.cancel()
            prepareTokens.removeValue(forKey: key)
            preparingDownloads.remove(key)
        }
    }

    private func jobMatchesPlatform(_ job: DownloadJob, platform: AppPlatform) -> Bool {
        guard job.rawFormat == nil else { return false }
        return (job.updatePlatform ?? .iOS) == platform
    }

    private static func jobPriorityRank(_ status: DownloadStatus) -> Int {
        switch status {
        case .running, .queued, .pausing, .processing, .paused: return 3
        case .completed: return 2
        case .failed: return 1
        }
    }

    func matchingDownloadJob(
        for app: StoreApp,
        platform: AppPlatform,
        versionID: String? = nil,
        treatOutdatedCompletedAsIdle: Bool = true
    ) -> DownloadJob? {
        let candidates = downloads.jobs.filter { $0.app.id == app.id && jobMatchesPlatform($0, platform: platform) }
        guard !candidates.isEmpty else { return nil }
        let explicitExt = versionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetExt = (explicitExt?.isEmpty == false ? explicitExt : nil)
            ?? (app.externalVersionID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? resolvedLatestVersionID(appID: app.id, platform: platform)

        let matched: [DownloadJob]
        if let targetExt {
            matched = candidates.filter { $0.resolvedExternalVersionID == targetExt }
        } else {
            let storeVersion = app.version.trimmingCharacters(in: .whitespacesAndNewlines)
            if !storeVersion.isEmpty && storeVersion != AppVersion.unknown {
                matched = candidates.filter {
                    let jobVersion = $0.userFacingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
                    return jobVersion == storeVersion || ($0.app.externalVersionID == nil && $0.status != .completed)
                }
            } else {
                matched = candidates
            }
        }
        guard let best = matched.max(by: { lhs, rhs in
            Self.jobPriorityRank(lhs.status) < Self.jobPriorityRank(rhs.status)
        }) else {
            return nil
        }
        if treatOutdatedCompletedAsIdle, best.status == .completed,
           explicitExt?.isEmpty != false,
           let key = best.updateKey, availableUpdates[key] != nil {
            return nil
        }
        return best
    }

    /// Whether this app is in the current account's purchased list.
    /// Used to label the detail-page action button "下载" instead of "获取"
    /// for apps the account already owns.
    func isOwned(_ app: StoreApp) -> Bool {
        ownedState.ownedIDSet.contains(app.id)
    }

    /// Returns other signed-in Apple accounts whose local Purchased cache contains `appID`.
    /// O(accounts.count) pure in-memory hash lookup — zero disk I/O.
    func otherAccountOwners(of appID: String) -> [AppleAccount] {
        guard !appID.isEmpty else { return [] }
        let activeID = apple.activeID
        return apple.accounts.filter { account in
            account.id != activeID
                && !account.needsReauthentication
                && (ownedIDSetByAccount[account.id]?.contains(appID) == true)
        }
    }

    /// Item 122: single entry for every install tap （安装/更新 in
    /// lists, detail and the downloads list). With 免确认安装 on,
    /// no confirmation sheet: install directly. Off: open the sheet.
    func requestInstall(job: DownloadJob, isUpdate: Bool) {
        // Item 123: an IPA with no bound account of its own cannot be
        // installed; no entry point may open the sheet for it.
        guard let file = downloads.fileURL(job),
              PackageService.boundAccount(of: file) != nil else { return }
        if settings.autoInstall {
            downloads.installWithoutConfirmation(job.id)
        } else {
            installingJobIsUpdate = isUpdate
            installingJob = job
        }
    }

    /// Item 122: an 更新/获取/下载 tap that starts (or resumes) a
    /// download registers the job here; on completion the install
    /// sheet opens automatically. This only presents the sheet, it
    /// does not start installing (unlike Install When Downloaded).
    func presentInstallSheetWhenDownloaded(jobID: UUID, isUpdate: Bool) {
        // 免确认安装 installs on completion with no iPadn sheet
        // at all; do not present one over it.
        guard !settings.autoInstall else { return }
        if !pendingUpdateInstallJobs.contains(where: { $0.id == jobID }) {
            pendingUpdateInstallJobs.append((id: jobID, isUpdate: isUpdate))
        }
        presentPendingUpdateInstallSheet()
    }

    private func presentPendingUpdateInstallSheet(jobs: [DownloadJob]? = nil) {
        let jobs = jobs ?? downloads.jobs
        // Jobs deleted before finishing drop out of the queue.
        pendingUpdateInstallJobs.removeAll { entry in !jobs.contains { $0.id == entry.id } }
        guard installingJob == nil,
              let index = pendingUpdateInstallJobs.firstIndex(where: { entry in
                  jobs.first { $0.id == entry.id }?.status == .completed
              }),
              let job = jobs.first(where: { $0.id == pendingUpdateInstallJobs[index].id })
        else { return }
        let isUpdate = pendingUpdateInstallJobs[index].isUpdate
        pendingUpdateInstallJobs.remove(at: index)
        if job.canInstallOnCurrentDevice, job.rawFormat == nil,
           let file = downloads.fileURL(job),
           PackageService.boundAccount(of: file) != nil {
            installingJobIsUpdate = isUpdate
            installingJob = job
        }
    }

    func triggerAppStoreAction(
        for app: StoreApp,
        platform: AppPlatform? = nil,
        versionID: String? = nil,
        marketingVersion: String? = nil,
        treatOutdatedCompletedAsIdle: Bool = true,
        onEnqueued: (@MainActor () -> Void)? = nil,
        onRequireVerification: (@MainActor () -> Void)? = nil,
        onRequireReauthentication: (@MainActor (String?) -> Void)? = nil
    ) {
        let targetPlatform = platform ?? settings.store.platform
        if let versionID, !versionID.isEmpty, !versionID.allSatisfy({ $0.isASCII && $0.isNumber }) {
            errorMessage = AppText.text("版本 ID 只能包含数字")
            return
        }
        if isPreparingDownload(appID: app.id, platform: targetPlatform, versionID: versionID) {
            cancelDownloadPreparation(appID: app.id, platform: targetPlatform, versionID: versionID)
            return
        }
        if let job = matchingDownloadJob(for: app, platform: targetPlatform, versionID: versionID,
                                         treatOutdatedCompletedAsIdle: treatOutdatedCompletedAsIdle) {
            switch job.status {
            case .queued, .running:
                downloads.pause(job.id)
                return
            case .pausing, .processing:
                return
            case .paused:
                downloads.resume(job.id)
                return
            case .completed:
                if job.rawFormat == nil {
                    requestInstall(job: job, isUpdate: false)
                } else {
                    selectTab(.downloads)
                }
                return
            case .failed:
                if job.asset != nil {
                    let key = DownloadTargetKey(appID: app.id, platform: targetPlatform, versionID: versionID ?? job.resolvedExternalVersionID)
                    runDownloadPreparation(
                        key: key,
                        appName: app.name,
                        onRequireVerification: onRequireVerification,
                        onRequireReauthentication: onRequireReauthentication,
                        retry: {
                            self.triggerAppStoreAction(
                                for: app, platform: targetPlatform, versionID: versionID,
                                marketingVersion: marketingVersion,
                                treatOutdatedCompletedAsIdle: treatOutdatedCompletedAsIdle,
                                onEnqueued: onEnqueued
                            )
                        },
                        operation: {
                            try await SAPSigner.$userInitiated.withValue(true) {
                                try await self.refreshDownload(job, switchToDownloadsTab: false)
                            }
                            onEnqueued?()
                        }
                    )
                    return
                } else {
                    downloads.resume(job.id)
                    return
                }
            }
        }
        let retryAction: @MainActor () -> Void = {
            self.triggerAppStoreAction(
                for: app, platform: targetPlatform, versionID: versionID,
                marketingVersion: marketingVersion,
                treatOutdatedCompletedAsIdle: treatOutdatedCompletedAsIdle,
                onEnqueued: onEnqueued
            )
        }
        guard apple.active != nil else {
            if let onRequireReauthentication {
                onRequireReauthentication(nil)
            } else {
                loginPrompt = LoginPrompt(accountID: nil, retry: retryAction)
            }
            return
        }
        let targetVersionID = versionID?.isEmpty == true ? nil : versionID
        let key = DownloadTargetKey(appID: app.id, platform: targetPlatform, versionID: targetVersionID)
        runDownloadPreparation(
            key: key,
            appName: app.name,
            onRequireVerification: onRequireVerification,
            onRequireReauthentication: onRequireReauthentication,
            retry: retryAction,
            operation: {
                try await self.startDownload(app: app, versionID: targetVersionID, marketingVersion: marketingVersion,
                                             switchToDownloadsTab: false)
                onEnqueued?()
            }
        )
    }

    private func runDownloadPreparation(
        key: DownloadTargetKey,
        appName: String,
        onRequireVerification: (@MainActor () -> Void)?,
        onRequireReauthentication: (@MainActor (String?) -> Void)?,
        retry: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard prepareTasks[key] == nil else { return }
        let token = UUID()
        prepareTokens[key] = token
        preparingDownloads.insert(key)
        DownloadActivity.shared.beginPreparing(token: token, name: appName)
        prepareTasks[key] = Task {
            var retryAfterCleanup = false
            defer {
                DownloadActivity.shared.endPreparing(token: token)
                if prepareTokens[key] == token {
                    preparingDownloads.remove(key)
                    prepareTasks.removeValue(forKey: key)
                    prepareTokens.removeValue(forKey: key)
                }
                if retryAfterCleanup {
                    Task { @MainActor in retry() }
                }
            }
            do {
                try await operation()
            } catch AppleLoginError.verificationRequired {
                if let onRequireVerification { onRequireVerification() }
                else {
                    retryAfterCleanup = await performVerification(retry: retry, invokeRetryInline: false)
                }
            } catch AppleAuthError.reauthenticationRequired {
                if let onRequireReauthentication { onRequireReauthentication(apple.activeID) }
                else { loginPrompt = LoginPrompt(accountID: apple.activeID, retry: retry) }
            } catch is CancellationError { }
            catch let regionError as AppleStorefrontDownloadError {
                presentStorefrontDownloadError(regionError, retry: retry)
            }
            catch {
                errorAction = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private func presentStorefrontDownloadError(_ error: AppleStorefrontDownloadError, retry: @escaping @MainActor () -> Void) {
        if let targetCountry = error.targetCountry?.uppercased(),
           let matching = apple.accounts.first(where: {
               $0.id != apple.activeID && $0.hasValidSession &&
               StoreService.country(forStorefront: $0.storeFront)?.uppercased() == targetCountry
           }) {
            let storeLabel = StoreRegions.name(targetCountry)
            errorAction = ErrorAction(title: AppText.text("切换并重试")) {
                self.apple.select(matching.id)
                Task { @MainActor in
                    await Task.yield()
                    retry()
                }
            }
            if case .accountRegionMismatch(let accountRegion, _) = error.reason {
                let accountLabel = StoreRegions.name(accountRegion)
                errorMessage = AppText.text("账号地区（\(accountLabel)）与搜索地区（\(storeLabel)）不一致，将切换至 \(matching.id)。")
            } else {
                errorMessage = error.localizedDescription + "\n" + AppText.text("可切换至 \(storeLabel) 账号（\(matching.id)）。")
            }
            return
        }
        errorAction = ErrorAction(title: AppText.text("切换账号")) {
            self.selectTab(.accounts)
        }
        errorMessage = error.localizedDescription
    }

    func startDownload(app: StoreApp, versionID: String?, marketingVersion: String? = nil, switchToDownloadsTab: Bool = false) async throws {
        let store = settings.store
        var asset = try await SAPSigner.$userInitiated.withValue(true) {
            try await apple.asset(appID: app.id, versionID: versionID, store: store, useCache: true)
        }
        // Apple DownloadDispatch often omits artwork even when the store
        // listing showed it. Do not lose that listing before enqueuing.
        if asset.app.iconURL == nil { asset.app.iconURL = app.iconURL }
        let selectedMarketing = marketingVersion ?? ((versionID == nil || versionID == app.externalVersionID) ? app.version : nil)
        if let selectedMarketing {
            let clean = VersionService.sanitizedVersion(selectedMarketing, rejectingID: asset.app.externalVersionID ?? versionID)
            if clean != AppVersion.unknown && VersionService.versionPreference(clean) >= 2 {
                asset.app.storeMarketingVersion = clean
            }
        }
        try downloads.enqueue(asset)
        invalidateOfficialVersionCache(for: app.id)
        if versionID == nil,
           let extID = asset.app.externalVersionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !extID.isEmpty {
            resolvedLatestVersionIDs["\(store.platform.rawValue)|\(app.id)"] = extID
        }
        // A delisted app's only artwork may arrive with the download itself.
        if let icon = asset.app.iconURL {
            func patched(_ apps: [StoreApp]) -> [StoreApp] {
                apps.map { var item = $0; if item.id == app.id && item.iconURL == nil { item.iconURL = icon }; return item }
            }
            publishSearchResults(primary: patched(results), secondary: patched(localResults))
        }
        if switchToDownloadsTab { selectTab(.downloads) }
    }

    /// Compares finished downloads with the store's current versions. Runs
    /// at most every six hours unless forced, the set of apps changed, or a
    /// newer version was downloaded since the last check.
    func checkForUpdates(force: Bool = false) async {
        #if DEBUG
        if visualPreview { return }
        #endif
        let jobs = downloads.jobs.filter { $0.status != .failed && $0.updateKey != nil && !$0.storeVersion.isEmpty }
        let keys = Set(jobs.filter { $0.status == .completed }.compactMap(\.updateKey))
        // The newest version already downloaded (or downloading) per app.
        // Computed before the cache check so a fresh download invalidates it.
        var newest: [String: String] = [:]
        for job in jobs {
            guard let key = job.updateKey else { continue }
            if let known = newest[key], !VersionOrder.isNewer(job.storeVersion, than: known) { continue }
            newest[key] = job.storeVersion
        }
        if !force, let checked = updatesChecked, checked.keys == keys, checked.newest == newest,
           Date().timeIntervalSince(checked.date) < 6 * 3600 { return }
        guard !keys.isEmpty else { availableUpdates = [:]; return }
        let country = apple.active.flatMap { StoreService.country(forStorefront: $0.storeFront) } ?? settings.store.country
        var listings: [String: StoreApp] = [:]
        let byPlatform = Dictionary(grouping: keys, by: { $0.split(separator: "|").first.map(String.init) ?? "" })
        func ids(_ platform: AppPlatform) -> [String] {
            (byPlatform[platform.rawValue] ?? []).compactMap { $0.split(separator: "|").last.map(String.init) }
        }
        let lookupIDs = Set(ids(.iOS) + ids(.iPadOS))
        if let foundApps = try? await StoreService.lookup(ids: Array(lookupIDs), country: country) {
            for platform in [AppPlatform.iOS, .iPadOS] {
                for id in ids(platform) {
                    guard let app = foundApps[id] else { continue }
                    listings["\(platform.rawValue)|\(id)"] = app
                }
            }
        }
        for id in ids(.tvOS).prefix(30) {
            if let app = try? await StoreService.platformApp(id, store: StoreContext(country: country, platform: .tvOS)) {
                listings["\(AppPlatform.tvOS.rawValue)|\(id)"] = app
            }
        }
        guard !Task.isCancelled else { return }
        // A kept version holds only until a newer one is downloaded.
        let outgrown = keptVersions.filter { key, kept in newest[key].map { VersionOrder.isNewer($0, than: kept) } ?? false }
        if !outgrown.isEmpty {
            for key in outgrown.keys { keptVersions[key] = nil }
            LocalResources.defaults.set(keptVersions, forKey: "storage_keptVersions")
        }
        var updates: [String: StoreApp] = [:]
        for (key, app) in listings where keptVersions[key] == nil {
            if let current = newest[key], VersionOrder.isNewer(app.version, than: current) { updates[key] = app }
        }
        availableUpdates = updates
        updatesChecked = (Date(), keys, newest)
    }

    /// Whether each purchase is still on sale in at least one storefront
    /// (false: removed globally, but the account can still download it). Empty until checked.
    private(set) var ownedListed: [String: Bool] {
        get { ownedState.ownedListed }
        set { ownedState.ownedListed = newValue }
    }
    private(set) var checkingListings: Bool {
        get { ownedState.checkingListings }
        set { ownedState.checkingListings = newValue }
    }

    /// Store version/size for purchased rows (item 134): purchase
    /// history carries neither reliably, so displayed rows are
    /// filled from the batch lookup (zh-Hans). Keyed by App ID;
    /// delisted apps simply stay absent.
    private(set) var ownedListings: [String: StoreApp] {
        get { ownedState.ownedListings }
        set { ownedState.ownedListings = newValue }
    }
    private var ownedListingAttempted: Set<String> = []
    private var ownedListingAccountID: String?

    func enrichOwnedListings(ids: [String]) async {
        let accountID = apple.activeID
        if ownedListingAccountID != accountID {
            ownedListingAccountID = accountID
            ownedListings = [:]
            ownedListingAttempted = []
        }
        let country = settings.store.country
        let wanted = ids.filter { !$0.isEmpty && ownedListings[$0] == nil && !ownedListingAttempted.contains($0) }
        guard !wanted.isEmpty else { return }
        ownedListingAttempted.formUnion(wanted)
        guard let found = try? await StoreService.lookup(ids: wanted, country: country) else {
            ownedListingAttempted.subtract(wanted)
            return
        }
        guard apple.activeID == accountID else { return }
        for (id, app) in found { ownedListings[id] = app }
    }

    /// Looks up every purchase across the account's storefront and major storefronts
    /// so cross-region purchases (after switching Apple ID regions) or rate-limited
    /// chunks are never falsely flagged as delisted. Returns counts of globally
    /// delisted and other-region-only apps, or nil when the lookup could not be verified.
    func checkOwnedListings() async -> Int? {
        guard !owned.isEmpty, !checkingListings else { return nil }
        let accountID = apple.activeID
        let primary = watchCountry.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let secondary = settings.store.country.uppercased()
        let ids = owned.map(\.id)
        checkingListings = true
        defer { checkingListings = false }
        let result = await StoreService.verifyOwnedListings(
            ids: ids,
            primaryCountry: primary,
            secondaryCountry: secondary == primary ? nil : secondary
        )
        guard !Task.isCancelled, apple.activeID == accountID else { return nil }
        guard result.anySucceeded else { return nil }
        let verified = result.statuses
        let hasUnverifiedOnly = !verified.values.contains(.delisted) && verified.values.contains(.inconclusive)
        if hasUnverifiedOnly && !verified.values.contains(.listed) {
            return nil
        }
        var updated: [String: Bool] = [:]
        updated.reserveCapacity(ids.count)
        for id in ids {
            switch verified[id] {
            case .listed:
                updated[id] = true
            case .delisted:
                updated[id] = false
            case .inconclusive, nil:
                break
            }
        }
        ownedListed = updated
        if let accountID {
            for id in visibleMissingOwnedArtwork where ownedListed[id] == false {
                enqueueDelistedArtworkIfEligible(id, accountID: accountID)
            }
        }
        return ownedListed.values.filter { !$0 }.count
    }

    /// The purchase list as a CSV file for sharing.
    func keepsVersion(_ job: DownloadJob) -> Bool { job.updateKey.map { keptVersions[$0] == job.storeVersion } ?? false }
    /// Keeps this download's app at its version (no update reminders), or
    /// lets reminders resume.
    func keepVersion(_ keep: Bool, of job: DownloadJob) {
        guard let key = job.updateKey else { return }
        if keep {
            keptVersions[key] = job.storeVersion
            availableUpdates[key] = nil
        } else {
            keptVersions[key] = nil
            Task { await checkForUpdates(force: true) }
        }
        LocalResources.defaults.set(keptVersions, forKey: "storage_keptVersions")
    }

    /// Notifies about updates found in the background, once per version.
    func notifyNewUpdates() {
        guard settings.updateNotifications else { return }
        let key = "storage_notifiedUpdates"
        var notified = LocalResources.defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let fresh = availableUpdates.filter { notified[$0.key] != $0.value.version }
        guard !fresh.isEmpty else { return }
        for (id, app) in fresh { notified[id] = app.version }
        LocalResources.defaults.set(notified, forKey: key)
        let names = fresh.values.sorted { $0.name < $1.name }.prefix(3).map { "\($0.name) \($0.version)" }
        let content = UNMutableNotificationContent()
        content.title = fresh.count == 1 ? AppText.text("\(fresh.values.first!.name) 有新版本") : AppText.text("\(fresh.count) 个应用有新版本")
        let list = names.joined(separator: AppText.text("、")) + (fresh.count > 3 ? AppText.text(" 等") : "")
        content.body = AppText.text("\(list)。打开 iPadn 下载新版本。")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "update-" + UUID().uuidString, content: content, trigger: nil))
    }

    /// Downloads the store's current version of a finished download.
    func downloadUpdate(of job: DownloadJob) async throws {
        guard try await enqueueUpdate(of: job) else {
            infoMessage = AppText.text("已是最新版本")
            return
        }
        infoMessage = AppText.text("已开始下载新版本")
    }

    /// Whether a download of this app is already on its way.
    /// The newest finished download of each app with a newer store version.
    var updatableJobs: [DownloadJob] {
        var seen = Set<String>()
        return downloads.jobs.filter { job in
            guard job.status == .completed, let key = job.updateKey, availableUpdates[key] != nil else { return false }
            return seen.insert(key).inserted
        }
    }

    private func updateInProgress(_ key: String) -> Bool {
        downloads.jobs.contains { $0.updateKey == key && [.queued, .running, .pausing, .paused, .processing].contains($0.status) }
    }

    /// Adds every available update to the queue. Sign-in and verification
    /// problems stop the batch (they would repeat for every app) and are
    /// thrown; the caller can verify and call again, and apps already added
    /// are skipped then. Other problems are reported per app.
    func downloadAllUpdates(of jobs: [DownloadJob]) async throws {
        #if DEBUG
        if visualPreview { infoMessage = AppText.text("已添加 \(jobs.count) 个下载任务"); return }
        #endif
        var added = 0
        var failures: [String] = []
        defer {
            if added > 0 { infoMessage = AppText.text("已添加 \(added) 个下载任务") }
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
        for job in jobs {
            guard let key = job.updateKey, !updateInProgress(key) else { continue }
            do {
                if try await enqueueUpdate(of: job) { added += 1 }
            } catch let error where error is AppleLoginError || error is AppleAuthError || error is CancellationError {
                throw error
            } catch {
                failures.append(AppText.text("\(job.app.name.isEmpty ? job.app.id : job.app.name)：\(error.localizedDescription)"))
                if error is DownloadQueueLimitError { break }
            }
        }
    }

    /// The newest version already downloaded (or downloading) for one app,
    /// using the same scope as checkForUpdates: finished and in-progress
    /// jobs with a known store version.
    private func newestDownloadedVersion(for key: String) -> String? {
        var newest: String?
        for job in downloads.jobs where job.updateKey == key && job.status != .failed && !job.storeVersion.isEmpty {
            if let known = newest, !VersionOrder.isNewer(job.storeVersion, than: known) { continue }
            newest = job.storeVersion
        }
        return newest
    }

    /// Queues the newer version of a finished download; false when there is none.
    private func enqueueUpdate(of job: DownloadJob) async throws -> Bool {
        guard let key = job.updateKey, let platform = job.updatePlatform, let latest = availableUpdates[key] else { return false }
        // The cached update can be stale: a newer version may already have
        // been downloaded since the last check. Re-verify against what is
        // actually on disk before queueing another copy.
        if let newest = newestDownloadedVersion(for: key), !VersionOrder.isNewer(latest.version, than: newest) {
            availableUpdates[key] = nil
            return false
        }
        guard apple.active != nil else { throw ToolError.message(AppText.text("请先在「账号」中登录 Apple 账号")) }
        var app = latest
        if app.iconURL == nil { app.iconURL = job.app.iconURL }
        var asset = try await apple.asset(appID: job.app.id, versionID: nil,
            store: StoreContext(country: settings.store.country, platform: platform), useCache: true)
        if asset.app.iconURL == nil { asset.app.iconURL = app.iconURL }
        try downloads.enqueue(asset)
        invalidateOfficialVersionCache(for: app.id)
        return true
    }

    /// Adds the latest version of several apps, one at a time. A problem
    /// that would repeat for every app (sign-in, the queue limit) stops the
    /// batch; anything else is reported per app.
    func startDownloads(_ apps: [StoreApp], platformOverride: AppPlatform? = nil, progress: @escaping (Int) -> Void) async -> (added: Int, failures: [String]) {
        let effectivePlatform = platformOverride ?? settings.store.platform
        let effectiveStore = StoreContext(country: settings.store.country, platform: effectivePlatform)
        var added = 0
        var failures: [String] = []
        for (index, app) in apps.enumerated() {
            if Task.isCancelled { break }
            do {
                var asset = try await apple.asset(appID: app.id, versionID: nil, store: effectiveStore,
                                                  useCache: true)
                if asset.app.iconURL == nil { asset.app.iconURL = app.iconURL }
                try downloads.enqueue(asset)
                invalidateOfficialVersionCache(for: app.id)
                added += 1
            } catch AppleLoginError.verificationRequired {
                // Verify, then carry on with this app and the rest.
                let remaining = Array(apps[index...])
                requestVerification { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        let result = await self.startDownloads(remaining, platformOverride: platformOverride) { _ in }
                        if result.added > 0 { self.infoMessage = AppText.text("已添加 \(result.added) 个下载任务") }
                        if !result.failures.isEmpty { self.errorMessage = result.failures.joined(separator: "\n") }
                    }
                }
                break
            } catch let error where error is AppleAuthError || error is AppleLoginError {
                failures.append(AppText.text("Apple 账号登录已失效，请在「账号」中重新登录后再试。"))
                break
            } catch {
                let message = error.localizedDescription
                failures.append(AppText.text("\(app.name.isEmpty ? app.id : app.name)：\(message)"))
                if error is DownloadQueueLimitError { break }
            }
            progress(index + 1)
        }
        return (added, failures)
    }

    func refreshDownload(_ job: DownloadJob, switchToDownloadsTab: Bool = true) async throws {
        guard job.status == .failed else { throw ToolError.message(AppText.text("此任务无法重试")) }
        guard job.asset != nil else { throw ToolError.message(AppText.text("此任务无法重试")) }
        guard apple.activeID == job.account else { throw ToolError.message(AppText.text("请先切换至原下载账号：\(job.account ?? "")")) }
        let platform: AppPlatform
        switch job.asset?.platform.lowercased() {
        case "appletvos", "tvos", "atv9": platform = .tvOS
        case "ipad": platform = .iPadOS
        default: platform = .iOS
        }
        var asset = try await apple.asset(appID: job.app.id, versionID: job.asset?.app.externalVersionID ?? job.app.externalVersionID,
            store: StoreContext(country: settings.store.country, platform: platform), useCache: true)
        if asset.app.storeMarketingVersion == nil {
            asset.app.storeMarketingVersion = job.resolvedMarketingVersion
        }
        try downloads.refreshFailed(job.id, asset: asset)
        if switchToDownloadsTab { selectTab(.downloads) }
    }

    func refreshOwned(fullHistory: Bool = false) async {
        await cacheLoadTask?.value
        guard accountRemoving == nil else { return }
        guard let id = apple.activeID else {
            errorMessage = AppText.text("请先在账号页登录")
            return
        }
        if ownedLoading {
            if !fullHistory { return }
            ownedRefreshTask?.cancel()
            ownedRefreshTask = nil
        }
        let token = UUID()
        ownedRefreshToken = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRefreshOwned(accountID: id, fullHistory: fullHistory, token: token)
        }
        ownedRefreshTask = task
        await task.value
    }

    private func performRefreshOwned(accountID id: String, fullHistory: Bool, token: UUID) async {
        // An earlier error stays until this sync settles, instead of
        // disappearing and coming back.
        ownedLoading = true
        defer {
            if ownedRefreshToken == token {
                ownedLoading = false
                ownedRefreshTask = nil
            }
        }
        let previousOwned = ownedByAccount[id] ?? owned
        var dmapApps: [OwnedApp] = []
        var dmapError: Error?

        func mergeWithLatestIcons(_ items: [OwnedApp]) -> [OwnedApp] {
            var merged = items
            var iconMap: [String: URL] = [:]
            for app in previousOwned where app.iconURL != nil { iconMap[app.id] = app.iconURL }
            // Preserve icons concurrently fetched by `loadOwnedArtwork()` while Commerce backfill ran.
            for app in (ownedByAccount[id] ?? []) where app.iconURL != nil { iconMap[app.id] = app.iconURL }
            if apple.activeID == id {
                for app in owned where app.iconURL != nil { iconMap[app.id] = app.iconURL }
            }
            for index in merged.indices where merged[index].iconURL == nil {
                merged[index].iconURL = iconMap[merged[index].id]
            }
            return merged
        }

        do {
            dmapApps = try await apple.ownedApps(useCache: true)
            try Task.checkCancellation()
            guard ownedRefreshToken == token, apple.activeID == id, accountRemoving == nil,
                  apple.accounts.contains(where: { $0.id == id }) else { return }
            ownedError = nil
            let mergedInitial = mergeWithLatestIcons(CommercePurchaseHistory.merge(
                dmap: dmapApps,
                commerce: [],
                cached: previousOwned
            ))
            owned = mergedInitial
            if ownedStorageError == nil {
                var snapshot = ownedByAccount; snapshot[id] = mergedInitial
                try await saveCache(snapshot, filename: LocalResources.ownedFilename)
                guard ownedRefreshToken == token, accountRemoving == nil,
                      apple.accounts.contains(where: { $0.id == id }) else { return }
                ownedByAccount[id] = mergedInitial
                updateLocalResults()
                ownedRevision = UUID()
            }
        } catch is CancellationError {
            return
        } catch {
            dmapError = error
        }

        // Backfill or incrementally update Apple's full Commerce Purchase History
        // (`/commerce/account/purchases`), which includes delisted, hidden, and sanctioned
        // apps omitted from `MZPurchaseDaap`.
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        let priorState = ownedHistoryState[id]
        let sinceYear: Int
        if fullHistory || priorState?.completedFullSync != true {
            sinceYear = 2008
        } else {
            sinceYear = max(2008, min(currentYear, priorState?.lastSyncedYear ?? currentYear))
        }
        do {
            // Never trigger silent password-only `refresh(account)` during background
            // account switches (`fullHistory == false`): Apple's `login(code: "")` pushes
            // repeated 2FA prompts to trusted devices whenever a web cookie expires.
            let commerceResult = try await apple.commercePurchaseHistory(
                sinceYear: sinceYear,
                throughYear: currentYear,
                useCache: true,
                allowSessionRefresh: fullHistory
            )
            try Task.checkCancellation()
            guard ownedRefreshToken == token, apple.activeID == id, accountRemoving == nil,
                  apple.accounts.contains(where: { $0.id == id }) else { return }
            ownedError = nil
            // Keep prior cached bundleID/version when DMAP failed even on fullHistory so metadata isn't stripped.
            let cachedFallback = (fullHistory && !dmapApps.isEmpty) ? [] : previousOwned
            let merged = mergeWithLatestIcons(CommercePurchaseHistory.merge(
                dmap: dmapApps,
                commerce: commerceResult.apps,
                cached: cachedFallback
            ))
            owned = merged
            guard ownedStorageError == nil else { ownedError = ownedStorageError; return }
            var snapshot = ownedByAccount; snapshot[id] = merged
            try await saveCache(snapshot, filename: LocalResources.ownedFilename)
            guard ownedRefreshToken == token, accountRemoving == nil,
                  apple.accounts.contains(where: { $0.id == id }) else { return }
            ownedByAccount[id] = merged
            let completedAll = commerceResult.complete && (fullHistory || priorState?.completedFullSync == true || sinceYear == 2008)
            var nextState = ownedHistoryState
            nextState[id] = OwnedHistorySyncState(completedFullSync: completedAll, lastSyncedYear: currentYear)
            ownedHistoryState = nextState
            try? await saveCache(nextState, filename: LocalResources.ownedHistoryStateFilename)
            updateLocalResults()
            ownedRevision = UUID()
        } catch is CancellationError {
            return
        } catch AppleLoginError.verificationRequired {
            guard ownedRefreshToken == token, apple.activeID == id else { return }
            if fullHistory {
                requestVerification { [weak self] in
                    Task { await self?.refreshOwned(fullHistory: true) }
                }
            } else if let dmapError {
                ownedError = dmapError.localizedDescription
            }
        } catch {
            guard ownedRefreshToken == token, apple.activeID == id else { return }
            if let dmapError {
                ownedError = dmapError.localizedDescription
            } else if fullHistory {
                ownedError = error.localizedDescription
            }
        }
    }
    func loadOwnedArtwork() async {
        #if DEBUG
        if visualPreview { return }
        #endif
        guard let account = apple.activeID, ownedStorageError == nil, accountRemoving == nil else { return }
        let accountCountry = StoreService.country(forStorefront: apple.active?.storeFront ?? "")
        let effectiveCountry = accountCountry ?? settings.store.country
        // Purchased iPhone/iPad apps belong to the signed-in account's storefront and are
        // independent of the search tab's platform or debounced country sync.
        let artworkContext = StoreContext(country: effectiveCountry, platform: .iOS)
        let revision = ownedRevision
        let token = UUID()
        ownedArtworkToken = token

        // Phase 0: Instant zero-network fill from shared cross-account / catalog artwork index,
        // plus immediate prefetch of first-screen owned icons.
        var instantFilled = false
        var patchedOwned = owned
        for index in patchedOwned.indices where patchedOwned[index].iconURL == nil {
            if let shared = sharedRemoteArtwork[patchedOwned[index].id] {
                patchedOwned[index].iconURL = shared
                instantFilled = true
            }
        }
        if instantFilled {
            setOwnedArtworkOnly(patchedOwned)
            ownedByAccount[account] = patchedOwned
        }
        let firstScreenURLs = owned.prefix(16).compactMap {
            $0.iconURL ?? localArtwork($0.id)
        }
        if !firstScreenURLs.isEmpty {
            IconCache.prefetch(firstScreenURLs, size: 64, scope: "purchased")
        }

        // Prioritize visible missing items + top-of-list items first so the user never waits
        // behind off-screen batches, then sweep remaining rows in background batches.
        let attemptKey: (String) -> String = { "\(effectiveCountry)|\($0)" }
        let allMissing = owned.filter {
            $0.iconURL == nil && localArtwork($0.id) == nil && !ownedArtworkAttempted.contains(attemptKey($0.id))
        }.map(\.id)
        guard !allMissing.isEmpty else {
            if instantFilled, ownedByAccount[account] != nil {
                let snapshot = ownedByAccount
                try? await saveCache(snapshot, filename: LocalResources.ownedFilename)
            }
            return
        }
        let visibleFirst = allMissing.filter { visibleMissingOwnedArtwork.contains($0) }
        let visibleSet = Set(visibleFirst)
        let orderedIDs = visibleFirst + allMissing.filter { !visibleSet.contains($0) }

        var consecutiveFailures = 0
        var unsavedBatches = instantFilled ? 1 : 0
        func flushArtworkCacheIfNeeded() async {
            guard unsavedBatches > 0, ownedStorageError == nil, accountRemoving == nil,
                  ownedByAccount[account] != nil else { return }
            unsavedBatches = 0
            let snapshot = ownedByAccount
            try? await saveCache(snapshot, filename: LocalResources.ownedFilename)
        }

        // First batch is smaller (35) for snappy first-screen resolution; subsequent batches are 50.
        var offset = 0
        var batchIndex = 0
        while offset < orderedIDs.count {
            let chunkSize = batchIndex == 0 ? 35 : 50
            let batch = Array(orderedIDs[offset..<min(offset + chunkSize, orderedIDs.count)])
            offset += batch.count
            batchIndex += 1
            do {
                try Task.checkCancellation()
                guard ownedArtworkToken == token else {
                    await flushArtworkCacheIfNeeded()
                    return
                }
                let outcome = try await StoreService.artworkStreaming(
                    batch,
                    store: artworkContext,
                    accountCountry: accountCountry,
                    onBatch: { [weak self] delta in
                        await MainActor.run {
                            guard let self,
                                  self.ownedArtworkToken == token,
                                  self.apple.activeID == account,
                                  self.ownedRevision == revision,
                                  self.accountRemoving == nil,
                                  !delta.isEmpty else { return }
                            self.registerSharedArtwork(delta)
                            var updated = self.owned
                            var changed = false
                            for index in updated.indices {
                                if updated[index].iconURL == nil, let url = delta[updated[index].id] {
                                    updated[index].iconURL = url
                                    changed = true
                                }
                            }
                            if changed {
                                self.setOwnedArtworkOnly(updated)
                                self.ownedByAccount[account] = self.owned
                            }
                            IconCache.prefetch(Array(delta.values), size: 64, scope: "purchased-delta")
                        }
                    },
                    onFastTierExhausted: { [weak self] stillMissing in
                        await MainActor.run {
                            guard let self,
                                  self.ownedArtworkToken == token,
                                  self.apple.activeID == account,
                                  self.ownedRevision == revision,
                                  self.accountRemoving == nil else { return }
                            for missingID in stillMissing {
                                self.ownedFastTierExhausted.insert(attemptKey(missingID))
                                if self.visibleMissingOwnedArtwork.contains(missingID) {
                                    self.enqueueDelistedArtworkIfEligible(missingID, accountID: account, prioritizeFront: true)
                                }
                            }
                        }
                    }
                )
                try Task.checkCancellation()
                guard ownedArtworkToken == token, apple.activeID == account, ownedRevision == revision, accountRemoving == nil else {
                    await flushArtworkCacheIfNeeded()
                    return
                }
                consecutiveFailures = 0
                if !outcome.rateLimited {
                    ownedArtworkAttempted.formUnion(batch.map(attemptKey))
                } else {
                    ownedArtworkAttempted.formUnion(outcome.found.keys.map(attemptKey))
                }
                if !outcome.found.isEmpty {
                    unsavedBatches += 1
                    if unsavedBatches >= 3 {
                        let snapshot = ownedByAccount
                        try await saveCache(snapshot, filename: LocalResources.ownedFilename)
                        unsavedBatches = 0
                    }
                }
                for missingID in batch where outcome.found[missingID] == nil && visibleMissingOwnedArtwork.contains(missingID) {
                    enqueueDelistedArtworkIfEligible(missingID, accountID: account, prioritizeFront: true)
                }
                // Keep the public lookup service well below Apple's rate budget (back off longer on 429).
                if offset < orderedIDs.count {
                    let sleepNs: UInt64 = outcome.rateLimited ? 2_800_000_000 : 900_000_000
                    try await Task.sleep(nanoseconds: sleepNs)
                }
            } catch is CancellationError {
                await flushArtworkCacheIfNeeded()
                return
            } catch {
                consecutiveFailures += 1
                if consecutiveFailures >= 2 {
                    await flushArtworkCacheIfNeeded()
                    return
                }
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch {
                    await flushArtworkCacheIfNeeded()
                    return
                }
            }
        }
        await flushArtworkCacheIfNeeded()
    }

    func noteVisibleMissingOwnedArtwork(_ appID: String) {
        guard !appID.isEmpty, appID.allSatisfy({ $0.isASCII && $0.isNumber }),
              let accountID = apple.activeID,
              ownedStorageError == nil, accountRemoving == nil else { return }
        if let item = owned.first(where: { $0.id == appID }) {
            if item.iconURL != nil || localArtwork(appID) != nil { return }
        } else if localArtwork(appID) != nil {
            return
        }
        visibleMissingOwnedArtwork.insert(appID)
        let country = StoreService.country(forStorefront: apple.active?.storeFront ?? "") ?? settings.store.country
        let publicAttemptKey = "\(country)|\(appID)"
        if ownedArtworkAttempted.contains(publicAttemptKey)
            || ownedFastTierExhausted.contains(publicAttemptKey)
            || ownedListed[appID] == false {
            enqueueDelistedArtworkIfEligible(appID, accountID: accountID, prioritizeFront: true)
            return
        }
        // User scrolled rapidly to an unprobed section of a large purchase list:
        // debounce 150ms and fast-probe visible rows in Tier 1 storefronts immediately
        // instead of waiting behind off-screen batches.
        visiblePublicLookupBuffer.insert(appID)
        scheduleVisiblePublicArtworkProbe(accountID: accountID, country: country)
    }

    private func scheduleVisiblePublicArtworkProbe(accountID: String, country: String) {
        let revision = ownedRevision
        visiblePublicLookupTask?.cancel()
        visiblePublicLookupTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard let self, !Task.isCancelled,
                  self.apple.activeID == accountID,
                  self.ownedRevision == revision,
                  self.accountRemoving == nil else { return }
            let attemptKey: (String) -> String = { "\(country)|\($0)" }
            let pending = Array(self.visiblePublicLookupBuffer.filter { id in
                !self.ownedArtworkAttempted.contains(attemptKey(id))
                && !self.ownedFastTierExhausted.contains(attemptKey(id))
                && self.ownedListed[id] != false
                && self.localArtwork(id) == nil
                && self.owned.first(where: { $0.id == id })?.iconURL == nil
            }.prefix(30))
            self.visiblePublicLookupBuffer.removeAll()
            guard !pending.isEmpty else { return }
            let accountCountry = StoreService.country(forStorefront: self.apple.active?.storeFront ?? "")
            let context = StoreContext(country: country, platform: .iOS)
            _ = try? await StoreService.artworkStreaming(
                pending,
                store: context,
                accountCountry: accountCountry,
                fastCountriesOnly: true,
                onBatch: { [weak self] delta in
                    await MainActor.run {
                        guard let self,
                              self.apple.activeID == accountID,
                              self.ownedRevision == revision,
                              self.accountRemoving == nil,
                              !delta.isEmpty else { return }
                        self.registerSharedArtwork(delta)
                        var updated = self.owned
                        var changed = false
                        for index in updated.indices {
                            if updated[index].iconURL == nil, let url = delta[updated[index].id] {
                                updated[index].iconURL = url
                                changed = true
                            }
                        }
                        if changed {
                            self.setOwnedArtworkOnly(updated)
                            self.ownedByAccount[accountID] = self.owned
                        }
                        IconCache.prefetch(Array(delta.values), size: 64, scope: "purchased-visible")
                    }
                },
                onFastTierExhausted: { [weak self] stillMissing in
                    await MainActor.run {
                        guard let self,
                              self.apple.activeID == accountID,
                              self.ownedRevision == revision,
                              self.accountRemoving == nil else { return }
                        for missingID in stillMissing {
                            self.ownedFastTierExhausted.insert(attemptKey(missingID))
                            if self.visibleMissingOwnedArtwork.contains(missingID) {
                                self.enqueueDelistedArtworkIfEligible(missingID, accountID: accountID, prioritizeFront: true)
                            }
                        }
                    }
                }
            )
            guard !Task.isCancelled, self.apple.activeID == accountID, self.ownedRevision == revision else { return }
            if self.ownedStorageError == nil, self.accountRemoving == nil, self.ownedByAccount[accountID] != nil {
                let snapshot = self.ownedByAccount
                try? await self.saveCache(snapshot, filename: LocalResources.ownedFilename)
            }
        }
    }

    private func resetDelistedArtworkQueue() {
        visiblePublicLookupTask?.cancel()
        visiblePublicLookupTask = nil
        visiblePublicLookupBuffer.removeAll()
        delistedArtworkTask?.cancel()
        delistedArtworkTask = nil
        delistedArtworkQueue.removeAll()
        delistedArtworkQueued.removeAll()
        visibleMissingOwnedArtwork.removeAll()
        delistedArtworkBudgetUsed = 0
    }

    private func enqueueDelistedArtworkIfEligible(_ appID: String, accountID: String, prioritizeFront: Bool = false) {
        let country = StoreService.country(forStorefront: apple.active?.storeFront ?? "") ?? settings.store.country
        let publicAttemptKey = "\(country)|\(appID)"
        guard ownedArtworkAttempted.contains(publicAttemptKey)
            || ownedFastTierExhausted.contains(publicAttemptKey)
            || ownedListed[appID] == false else { return }
        let ticketKey = "\(accountID)|\(appID)"
        guard !delistedArtworkAttempted.contains(ticketKey) else { return }
        if delistedArtworkQueued.contains(ticketKey) {
            // Promote freshly scrolled-into-view items to the front of the queue (viewport-first LIFO).
            if prioritizeFront, let idx = delistedArtworkQueue.firstIndex(of: appID), idx > 0 {
                delistedArtworkQueue.remove(at: idx)
                delistedArtworkQueue.insert(appID, at: 0)
            }
            return
        }
        guard delistedArtworkBudgetUsed + delistedArtworkQueue.count < Self.delistedArtworkSessionBudget else { return }
        delistedArtworkQueued.insert(ticketKey)
        if prioritizeFront {
            delistedArtworkQueue.insert(appID, at: 0)
        } else {
            delistedArtworkQueue.append(appID)
        }
        startDelistedArtworkWorkerIfNeeded()
    }

    private func popNextDelistedArtwork(accountID: String, revision: UUID) -> String? {
        while !delistedArtworkQueue.isEmpty {
            guard apple.activeID == accountID,
                  ownedRevision == revision,
                  accountRemoving == nil,
                  delistedArtworkBudgetUsed < Self.delistedArtworkSessionBudget else { return nil }
            let appID = delistedArtworkQueue.removeFirst()
            let ticketKey = "\(accountID)|\(appID)"
            delistedArtworkQueued.remove(ticketKey)
            guard !delistedArtworkAttempted.contains(ticketKey) else { continue }
            if let existing = owned.first(where: { $0.id == appID }),
               existing.iconURL != nil || localArtwork(appID) != nil {
                delistedArtworkAttempted.insert(ticketKey)
                continue
            } else if localArtwork(appID) != nil {
                delistedArtworkAttempted.insert(ticketKey)
                continue
            }
            delistedArtworkAttempted.insert(ticketKey)
            delistedArtworkBudgetUsed += 1
            return appID
        }
        return nil
    }

    private func startDelistedArtworkWorkerIfNeeded() {
        guard delistedArtworkTask == nil, !delistedArtworkQueue.isEmpty else { return }
        guard let accountID = apple.activeID else { return }
        let revision = ownedRevision
        let useCache = true // this fork has no signer-cache setting; ticket icons always use cache
        let appleRef = apple
        delistedArtworkTask = Task { @MainActor [weak self] in
            defer { self?.delistedArtworkTask = nil }
            var consecutiveFailures = 0
            let maxWorkers = 2
            await withTaskGroup(of: (String, URL?).self) { group in
                var inFlight = 0
                while inFlight < maxWorkers, !Task.isCancelled,
                      let nextID = self?.popNextDelistedArtwork(accountID: accountID, revision: revision) {
                    inFlight += 1
                    group.addTask {
                        let url = await appleRef.ticketArtworkURL(appID: nextID, useCache: useCache)
                        return (nextID, url)
                    }
                }
                while let (appID, iconURL) = await group.next() {
                    inFlight -= 1
                    guard let self, !Task.isCancelled,
                          self.apple.activeID == accountID,
                          self.ownedRevision == revision else {
                        group.cancelAll()
                        return
                    }
                    if let iconURL {
                        consecutiveFailures = 0
                        self.backfillRemoteArtwork(iconURL, for: appID)
                        IconCache.prefetch([iconURL], size: 64, scope: "delisted-warm")
                    } else {
                        consecutiveFailures += 1
                        if consecutiveFailures >= 4 {
                            self.delistedArtworkQueue.removeAll()
                            self.delistedArtworkQueued.removeAll()
                            group.cancelAll()
                            return
                        }
                    }
                    if !self.delistedArtworkQueue.isEmpty {
                        let delayNs: UInt64 = consecutiveFailures > 0 ? 750_000_000 : 200_000_000
                        try? await Task.sleep(nanoseconds: delayNs)
                    }
                    while inFlight < maxWorkers, !Task.isCancelled, consecutiveFailures < 4,
                          let nextID = self.popNextDelistedArtwork(accountID: accountID, revision: revision) {
                        inFlight += 1
                        group.addTask {
                            let url = await appleRef.ticketArtworkURL(appID: nextID, useCache: useCache)
                            return (nextID, url)
                        }
                    }
                }
            }
        }
    }

    func deleteAccount(_ id: String) async throws {
        guard !cacheLoading else { throw ToolError.message(AppText.text("正在载入本地记录，请稍后重试")) }
        guard accountRemoving == nil else { throw ToolError.message(AppText.text("正在移除账号，请稍后重试")) }
        guard ownedStorageError == nil else { throw ToolError.message(ownedStorageError!) }
        accountRemoving = id
        defer { accountRemoving = nil }
        if apple.activeID == id {
            ownedRefreshTask?.cancel()
            ownedRefreshTask = nil
            resetDelistedArtworkQueue()
        }
        var next = ownedByAccount; next.removeValue(forKey: id)
        try await saveCache(next, filename: LocalResources.ownedFilename)
        do { try apple.remove(id) }
        catch {
            try await saveCache(ownedByAccount, filename: LocalResources.ownedFilename)
            throw error
        }
        ownedByAccount.removeValue(forKey: id)
        AccountAvatarStore.shared.remove(for: id)
        if ownedHistoryState.removeValue(forKey: id) != nil {
            try? await saveCache(ownedHistoryState, filename: LocalResources.ownedHistoryStateFilename)
        }
    }

    func receiveExternalURL(_ url: URL) {
        let key = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
        let now = Date().timeIntervalSinceReferenceDate
        if let last = lastExternalURL, last.path == key, now - last.time < 2.0 {
            return
        }
        lastExternalURL = (key, now)

        handleURL(url)
    }

    /// Scans `Documents/Inbox` for files copied by iOS via Share / Open-In when
    /// `.onOpenURL` was missed (e.g. cold launch or sideloaded launch handoffs).
    func importPendingInboxFiles() {
        guard !LocalResources.isPreview else { return }
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ), !items.isEmpty else { return }
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            receiveExternalURL(item)
        }
    }

    func confirmExternalDownload(_ prompt: ExternalDownloadPrompt) {
        externalDownloadPrompt = nil
        do {
            try downloads.enqueueURL(prompt.url)
            selectTab(.downloads)
            infoMessage = AppText.text("已开始下载")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func handleURL(_ url: URL, releaseExternalScope: Bool = false) {
        if url.isFileURL {
            let normalizedPath = url.standardizedFileURL.path
            guard inFlightInboxPaths.insert(normalizedPath).inserted else {
                if releaseExternalScope { url.stopAccessingSecurityScopedResource() }
                return
            }
            let ext = url.pathExtension.lowercased()
            let pairingExts: Set<String> = ["plist", "rppairing", "mobiledevicepairing", "pairing"]
            let isPackageExt = ["ipa", "zip"].contains(ext)
            if pairingExts.contains(ext) || (!isPackageExt && ext.isEmpty) {
                Task { @MainActor [weak self] in
                    defer {
                        self?.inFlightInboxPaths.remove(normalizedPath)
                        if releaseExternalScope { url.stopAccessingSecurityScopedResource() }
                        DocumentImportReader.cleanupImportedCopyIfTemporary(url)
                    }
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            try DocumentImportReader.readData(
                                from: url,
                                maxBytes: 64 * 1024,
                                tooLargeError: ToolError.message(AppText.text("这不是有效的配对文件。"))
                            )
                        }.value
                        try NativeInstaller.importPairingFile(data)
                        self?.pairingFileRevision &+= 1
                        self?.infoMessage = AppText.text("配对文件已导入。请在 LocalDevVPN 中连接。")
                    } catch {
                        self?.errorMessage = error.localizedDescription
                    }
                }
                return
            }
            selectTab(.downloads)
            Task { @MainActor [weak self] in
                defer {
                    self?.inFlightInboxPaths.remove(normalizedPath)
                    if releaseExternalScope { url.stopAccessingSecurityScopedResource() }
                    DocumentImportReader.cleanupImportedCopyIfTemporary(url)
                }
                guard let self else { return }
                do { try await self.downloads.importFile(url) }
                catch { self.errorMessage = error.localizedDescription }
            }
        } else if url.scheme?.lowercased() == "ipadn" {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let items = components?.queryItems ?? []
            if url.host?.lowercased() == "open", let value = items.first(where: { $0.name == "tab" })?.value {
                // Widget shortcuts: support semantic TabIDs and legacy 0..3 indices.
                let legacyOrder: [TabID] = [.search, .downloads, .purchased, .accounts]
                if let id = TabID(rawValue: value), tabOrder.contains(id) {
                    selectTab(id)
                } else if let target = Int(value), legacyOrder.indices.contains(target) {
                    selectTab(legacyOrder[target])
                }
                if items.contains(where: { $0.name == "check" && $0.value == "updates" }) {
                    Task { await checkForUpdates(force: true) }
                }
            } else if let id = items.first(where: { $0.name == "id" })?.value { selectTab(.search); search(id) }
            else if let address = items.first(where: { $0.name == "url" })?.value {
                let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let download = URL(string: trimmed),
                      download.scheme?.lowercased() == "https",
                      let host = download.host, !host.isEmpty,
                      !DownloadManager.isLoopbackHost(host),
                      download.user == nil, download.password == nil else {
                    errorMessage = AppText.text("请输入有效的下载链接")
                    return
                }
                externalDownloadPrompt = ExternalDownloadPrompt(url: download)
            }
        } else if url.scheme?.lowercased() == "https", url.host?.lowercased() == "apps.apple.com" {
            selectTab(.search); search(url.absoluteString)
        }
    }

    /// Writes settings, followed apps with their price records, kept
    /// versions, recent searches, full Apple account sessions (including cookies/tokens/passwords),
    /// device GUID, and StoreProof records to a file (optionally password-encrypted with AES-256-GCM).
    func exportBackup(password: String? = nil) throws -> URL {
        let flushedAccounts = apple.flushedAccountsForBackup()
        let sessions = AccountBackupService.sessions(from: flushedAccounts)
        let proofs = StoreProofStore.load().filter { !$0.value.identifier.isEmpty }
        let avatars = AccountAvatarStore.shared.exportEncodedAvatars(for: flushedAccounts.map(\.id))
        let backup = AppBackup(
            settings: settings,
            favorites: favorites,
            watch: watch,
            keptVersions: keptVersions,
            searchHistory: searchHistory,
            accountSessions: sessions.isEmpty ? nil : sessions,
            preferredActiveAccountID: sessions.isEmpty ? nil : apple.activeID,
            deviceGUID: apple.guid,
            storeProofRecords: proofs.isEmpty ? nil : proofs,
            accountAvatars: avatars.isEmpty ? nil : avatars
        )
        let plainData = try backup.encoded()
        let outputData: Data
        if let password, !password.isEmpty {
            outputData = try BackupCrypto.encrypt(plainData, password: password)
        } else {
            outputData = plainData
        }
        let day = Date().formatted(.iso8601.year().month().day())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("iPadn-Backup-\(day)-\(UUID().uuidString.prefix(8)).json")
        try outputData.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    func previewBackup(data rawData: Data) throws -> BackupInspectResult {
        let data = AccountProfileBackup.stripUTF8BOM(from: rawData)
        guard data.count <= AccountProfileBackup.maxImportBytes else {
            throw AccountBackupError.fileTooLarge
        }
        if EncryptedBackupEnvelope.isEncryptedEnvelope(data) {
            return .needsPassword(data)
        }
        return .ready(try inspectPlainBackup(data: data, wasEncrypted: false))
    }

    func decryptAndPreviewBackup(data: Data, password: String) throws -> UnifiedBackupPreview {
        let decrypted = try BackupCrypto.decrypt(data, password: password)
        return try inspectPlainBackup(data: AccountProfileBackup.stripUTF8BOM(from: decrypted), wasEncrypted: true)
    }

    private func inspectPlainBackup(data rawData: Data, wasEncrypted: Bool) throws -> UnifiedBackupPreview {
        let data = AccountProfileBackup.stripUTF8BOM(from: rawData)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (object["schema"] as? String) == AccountProfileBackup.schemaIdentifier {
            let legacyAccounts = try AccountBackupService.preview(data: data, existing: apple.accounts)
            let entries = legacyAccounts.backup.accounts.map(AccountSessionEntry.init(from:))
            let split = AccountBackupService.partition(entries, existing: apple.accounts)
            return UnifiedBackupPreview(
                data: data,
                source: .legacyAccountsOnly,
                created: legacyAccounts.backup.created,
                favoritesCount: 0,
                accountEntries: entries,
                newAccountEntries: split.new,
                existingAccountEntries: split.existing,
                deviceGUID: nil,
                hasStoreProofs: false,
                wasEncrypted: wasEncrypted
            )
        }
        let backup = try AppBackup.decode(data)
        let entries = backup.effectiveAccountEntries
        let split = AccountBackupService.partition(entries, existing: apple.accounts)
        return UnifiedBackupPreview(
            data: data,
            source: .unified,
            created: backup.created,
            favoritesCount: backup.favorites.count,
            accountEntries: entries,
            newAccountEntries: split.new,
            existingAccountEntries: split.existing,
            deviceGUID: backup.deviceGUID,
            hasStoreProofs: !(backup.storeProofRecords?.isEmpty ?? true),
            wasEncrypted: wasEncrypted
        )
    }

    /// Replaces settings, merges followed apps/watches/kept versions/searches, and
    /// restores Apple accounts (with cookies/tokens/passwords when present), device GUID, and StoreProofs.
    func importBackup(
        _ rawData: Data,
        accountPolicy: AccountBackupConflictPolicy = .skipExisting,
        restoreDeviceIdentity: Bool = true
    ) async throws {
        await cacheLoadTask?.value
        let data = AccountProfileBackup.stripUTF8BOM(from: rawData)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (object["schema"] as? String) == AccountProfileBackup.schemaIdentifier {
            let legacy = try AccountProfileBackup.decode(data)
            let outcome = try apple.importAccountBackup(
                entries: legacy.accounts.map(AccountSessionEntry.init(from:)),
                preferredActiveID: legacy.preferredActiveID,
                policy: accountPolicy,
                restoreDeviceIdentity: false
            )
            infoMessage = Self.accountImportMessage(outcome, includedSettings: false)
            return
        }
        let backup = try AppBackup.decode(data)
        if let storageError = favoritesStorageError {
            throw ToolError.message(storageError)
        }
        let previous = favoriteTask
        await previous?.value
        let next = AppBackup.merged(backup.favorites, with: favorites)
        // Persist favorites on disk before mutating Keychain accounts so disk errors cannot leave half-imported state.
        try await saveCache(next, filename: "favorites.json")

        let entries = backup.effectiveAccountEntries
        let hasDeviceIdentity = restoreDeviceIdentity && (backup.deviceGUID != nil || !(backup.storeProofRecords?.isEmpty ?? true))
        var accountOutcome: AppleService.AccountBackupImportOutcome?
        isImportingBackup = true
        defer { isImportingBackup = false }
        if !entries.isEmpty || hasDeviceIdentity {
            accountOutcome = try apple.importAccountBackup(
                entries: entries,
                preferredActiveID: backup.preferredActiveAccountID,
                deviceGUID: backup.deviceGUID,
                storeProofRecords: backup.storeProofRecords,
                policy: accountPolicy,
                restoreDeviceIdentity: restoreDeviceIdentity
            )
        }
        favorites = next
        let followed = Set(next.map(\.id))
        watch = watch.merging(backup.watch) { _, imported in imported }.filter { followed.contains($0.value.id) }
        persistWatch()
        keptVersions = keptVersions.merging(backup.keptVersions) { _, imported in imported }
        LocalResources.defaults.set(keptVersions, forKey: "storage_keptVersions")
        var seenTerms = Set<String>()
        let mergedHistory = (backup.searchHistory + searchHistory).filter { entry in
            let trimmed = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && seenTerms.insert(trimmed).inserted
        }
        searchHistory = Array(mergedHistory.prefix(50))
        persistHistory()
        var restoredSettings = backup.settings
        let importedPlistServer = restoredSettings.plistServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !importedPlistServer.isEmpty {
            if let parsed = URL(string: importedPlistServer),
               parsed.scheme?.lowercased() == "https",
               let host = parsed.host, !host.isEmpty,
               !DownloadManager.isLoopbackHost(host),
               parsed.user == nil, parsed.password == nil {
                restoredSettings.plistServer = importedPlistServer
            } else {
                restoredSettings.plistServer = settings.plistServer
            }
        }
        restoredSettings.versionSources = restoredSettings.versionSources.filter { source in
            guard let url = source.url(for: "1"),
                  url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty,
                  !DownloadManager.isLoopbackHost(host),
                  url.user == nil, url.password == nil else {
                return false
            }
            return true
        }
        if let avatars = backup.accountAvatars, !avatars.isEmpty {
            let knownAccountKeys = Set(apple.accounts.map { AppleAccount.normalizedIdentifier($0.id) })
            let filteredAvatars = avatars.filter { knownAccountKeys.contains(AppleAccount.normalizedIdentifier($0.key)) }
            if !filteredAvatars.isEmpty {
                await AccountAvatarStore.shared.importEncodedAvatars(filteredAvatars, overwriteExisting: accountPolicy == .overwriteExisting)
            }
        }
        settings = restoredSettings
        updateLocalResults()
        if let accountOutcome {
            infoMessage = Self.accountImportMessage(accountOutcome, includedSettings: true)
        } else {
            infoMessage = AppText.text("已导入备份")
        }
        Task {
            await checkWatched(force: true)
            if apple.activeID != nil {
                await refreshOwned()
            }
        }
    }

    private static func accountImportMessage(
        _ outcome: AppleService.AccountBackupImportOutcome,
        includedSettings: Bool
    ) -> String {
        let added = outcome.merge.addedIDs.count
        let updated = outcome.merge.updatedIDs.count
        if includedSettings {
            if outcome.addedNeedsReauthCount > 0 {
                return AppText.text("已导入备份并新增 \(outcome.addedNeedsReauthCount) 个账号配置，请在「账号」页重新登录")
            }
            if added > 0 && updated > 0 {
                return AppText.text("已导入完整备份（新增 \(added) 个、更新 \(updated) 个账号会话）")
            }
            if added > 0 && outcome.restoredSessionCount > 0 {
                return AppText.text("已导入完整备份（恢复 \(added) 个账号会话与 Cookie）")
            }
            if updated > 0 {
                return AppText.text("已导入完整备份并更新 \(updated) 个账号")
            }
            if outcome.restoredDeviceIdentity {
                return AppText.text("已导入完整备份并恢复设备凭证")
            }
            return AppText.text("已导入备份")
        }
        if added > 0 && updated > 0 {
            return AppText.text("已新增 \(added) 个账号、更新 \(updated) 个账号资料，请在「账号」页重新登录")
        }
        if added > 0 {
            return AppText.text("已导入 \(added) 个账号配置，请在「账号」页重新登录")
        }
        if updated > 0 {
            return AppText.text("已更新 \(updated) 个已有账号的资料")
        }
        return AppText.text("所选文件中的账号均已存在，未作更改")
    }

}


#if DEBUG
extension ToolStore {
    func prepareAccountPreview() {
        apple.prepareAccountPreview()
        owned = PreviewData.apps.enumerated().map { index, app in
            OwnedApp(id: app.id, bundleID: app.bundleID, name: app.name, version: app.version,
                     purchaseDate: Date().addingTimeInterval(-Double(index + 1) * 9 * 86400), iconURL: app.iconURL)
        }
    }
    func prepareArchivePreview() {
        searchText = "Forward"; lastSearchTerm = searchText; hasSearched = true
        updateLocalResults()
    }
    func prepareVisualPreview() {
        visualPreview = true
        cacheLoading = false
        results = []; hasSearched = false; searchText = ""
        if ProcessInfo.processInfo.arguments.contains("--skeleton-preview") {
            searching = true
        }
        favorites = [PreviewData.favorite]
        if ProcessInfo.processInfo.arguments.contains("--updates") {
            for app in PreviewData.updatable {
                var latest = app; latest.version = "99.0"
                availableUpdates["\(AppPlatform.iOS.rawValue)|\(app.id)"] = latest
            }
        }
        let day: TimeInterval = 86400
        var record = WatchRecord(id: PreviewData.favorite.id, country: watchCountry, version: "3.2", price: 18, currency: "CNY",
                                 history: [PricePoint(date: Date().addingTimeInterval(-30 * day), price: 30),
                                           PricePoint(date: Date().addingTimeInterval(-3 * day), price: 18)],
                                 started: Date().addingTimeInterval(-30 * day), checked: Date())
        record.change = .priceDrop(from: 30, to: 18); record.changed = Date().addingTimeInterval(-3 * day)
        watch = [record.key: record]
        let historyTerms = ProcessInfo.processInfo.arguments.contains("--history-wrap-preview")
            ? ["效率工具", "照片编辑", "Apple Music", "@"]
            : (PreviewData.chinese ? ["效率工具", "照片编辑"] : ["Notion", "Spotify"])
        searchHistory = historyTerms.map { SearchHistoryItem(term: $0, count: 1, lastUsed: Date()) }
    }
}
#endif
