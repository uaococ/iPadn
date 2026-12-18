import Foundation
#if canImport(UIKit)
import UIKit
#endif

func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if (error as? URLError)?.code == .cancelled { return true }
    let ns = error as NSError
    return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
}

#if canImport(UIKit)
@MainActor
enum IdleTimerCoordinator {
    private static var tokens = Set<String>()
    static func acquire(token: String) {
        tokens.insert(token)
        UIApplication.shared.isIdleTimerDisabled = true
    }
    static func release(token: String) {
        tokens.remove(token)
        UIApplication.shared.isIdleTimerDisabled = !tokens.isEmpty
    }
}
#endif

enum ToolError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// The download queue is full. A batch stops on this instead of retrying each
/// remaining app, and it stays readable in any language.
struct DownloadQueueLimitError: LocalizedError {
    /// False for downloads that don't come from the settings page.
    var mentionsSettings = true
    var errorDescription: String? {
        mentionsSettings ? AppText.text("已达到等待任务上限，可在设置中调整") : AppText.text("已达到等待任务上限")
    }
}

/// A non-2xx response, kept typed so callers can tell "not found" apart.
struct HTTPStatusError: LocalizedError {
    let code: Int
    var errorDescription: String? {
        switch code {
        case 404: return AppText.text("找不到相关内容")
        // Apple refuses requests whose sign-in it no longer accepts.
        case 401: return AppText.text("Apple 拒绝了这次请求（\(code)），登录可能已失效，请到「账号」中重新登录后再试。")
        case 502, 503, 504: return AppText.text("Apple 服务器或代理节点暂时无响应（\(code)），请切换代理节点、关闭 VPN/代理直连，或稍后重试。")
        default: return AppText.text("网络请求失败（\(code)），请稍后重试")
        }
    }
}

enum AppErrorMessage {
    static func forSearch(_ error: Error) -> String {
        if isCancellation(error) { return "" }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return AppText.text("网络连接暂时不可用，请检查网络后重试。")
        }
        if error is AppleAuthError || error is AppleLoginError {
            return AppText.text("请到「账号」中重新登录 Apple 账号后再试。")
        }
        let message = error.localizedDescription
        if message.contains("2002") || message.contains("Your password has changed") {
            return AppText.text("Apple 账号需要重新登录，请到「账号」页面更新密码。")
        }
        if let status = error as? HTTPStatusError {
            return AppText.text("商店暂时无法返回结果（\(status.code)），请稍后重试或更换地区。")
        }
        if message.contains("HTTP") || message.contains("JSON") || message.contains("itunes.apple.com") {
            return AppText.text("商店暂时无法返回结果，请稍后重试或更换地区。")
        }
        return AppText.text("暂时无法完成搜索，请稍后重试。")
    }
}
 
enum AppPlatform: String, Codable, CaseIterable, Identifiable {
    case iOS = "itunes", iPadOS = "ipad", tvOS = "atv9"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .iOS: return "iOS"
        case .iPadOS: return "iPad"
        case .tvOS: return "tvOS"
        }
    }
    var symbol: String {
        switch self {
        case .iOS: return "iphone"
        case .iPadOS: return "ipad"
        case .tvOS: return "appletv"
        }
    }
    var usesIOSStore: Bool { self == .iOS || self == .iPadOS }
    var searchEntity: String {
        switch self {
        case .iOS: return "software"
        case .iPadOS: return "iPadSoftware"
        case .tvOS: return "software,tvSoftware"
        }
    }
    var catalogPlatform: String { self == .iPadOS ? AppPlatform.iOS.rawValue : rawValue }
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AppPlatform(rawValue: raw) ?? .iOS
    }
}

struct StoreContext: Codable, Equatable {
    var country = "CN"
    var platform: AppPlatform = .iOS
}

/// Short display name for list rows (item 133): the first punctuation
/// symbol truncates the name (a symbol at the very end, with nothing
/// after it, is kept, e.g. MONOPOLY GO!); an English name followed by
/// Chinese truncates to the English part (ADBox); with no symbol at
/// most the first three words show. Detail pages keep the full name.
enum AppShortName {
    private static let symbols = CharacterSet(charactersIn: "-–—:：|｜·•/\\()（）[]【】{}<>《》〈〉「」『』,，.。;；!！?？&+*=~^`'\"“”‘’#@%_")

    static func of(_ raw: String) -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return name }
        var cut = name.endIndex
        // First punctuation symbol truncates, unless nothing but
        // symbols/spaces follows it (trailing symbol is kept).
        if let symbol = name.rangeOfCharacter(from: symbols) {
            let rest = name[symbol.upperBound...]
            if rest.rangeOfCharacter(from: .alphanumerics) != nil {
                cut = symbol.lowerBound
            }
        }
        // English followed by Chinese: keep the English part.
        if let cjk = name.firstIndex(where: { scalar in
            scalar.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        }) {
            let prefix = name[..<cjk]
            let hasLatin = prefix.unicodeScalars.contains {
                (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value)
            }
            if hasLatin, cjk < cut { cut = cjk }
        }
        var short = String(name[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        if short.isEmpty { short = name }
        // No symbol: at most the first three words.
        let words = short.split(whereSeparator: { $0.isWhitespace })
        if words.count > 3 { short = words.prefix(3).joined(separator: " ") }
        return short
    }
}

/// Version label with a single leading `v` (item 135): some apps'
/// version strings already start with `v`/`V`, which used to render
/// as `vv4.15.3`.
enum AppVersionLabel {
    static func of(_ raw: String) -> String {
        var version = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = version.first, first == "v" || first == "V" {
            version.removeFirst()
            version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return version.isEmpty ? "" : "v\(version)"
    }
}

struct StoreApp: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var bundleID = ""
    var version = ""
    var iconURL: URL?
    var description = ""
    var category = ""
    var size: Int64 = 0
    var price = ""
    /// The listing's price as a number and its ISO currency, from the lookup API.
    var priceValue: Double?
    var currency: String?
    /// Free apps come back without a price, or with the store's own word for
    /// free ("Free", "免費"); older saves stored "免费". A zero amount decides.
    var isFree: Bool { price.isEmpty || priceValue == 0 || price == "免费" }
    var priceLabel: String { isFree ? AppText.text("免费") : (price.hasPrefix("US$") ? String(price.dropFirst(2)) : price) }
    var rating: Double = 0
    var minimumOS = ""
    var externalVersionID: String?
    var developerURL: URL?
    // tvSoftware search is unavailable for some storefronts; candidate
    // listings are not proof of compatibility with Apple TV.
    var tvOSCandidate: Bool?
    // No public listing in any storefront (removed from sale); the App ID
    // still works for accounts that own it.
    var delisted: Bool?
    /// Internal `CFBundleVersion` read from Info.plist or dispatch ticket.
    var bundleVersion: String? = nil
    /// App Store public marketing version when tracked separately from `CFBundleShortVersionString`.
    var storeMarketingVersion: String? = nil
    static let delistedPlaceholder = "未在公开商店找到"
    var isDelisted: Bool { delisted == true || category == Self.delistedPlaceholder }
    /// Category for display; never the legacy delisted placeholder.
    var displayCategory: String { category == Self.delistedPlaceholder ? "" : category }
}

struct AppVersion: Codable, Identifiable, Hashable, Sendable {
    /// Version lists from Apple carry only IDs. The placeholder is data, not
    /// display text: it is stored, merged and compared, so it stays fixed.
    static let unknown = "未知版本"
    var id: String
    var version: String
    var source: String
}

/// Every third-party version source failed. Typed so the page can tell this
/// apart from "this account doesn't own the app".
struct VersionListUnavailableError: LocalizedError {
    var errorDescription: String? {
        AppText.text("暂时无法获取历史版本，可手动输入版本 ID")
    }
}

enum AccountNameOrder: String, Codable, CaseIterable, Identifiable {
    case givenFirst
    case familyFirst

    var id: String { rawValue }
    var title: String {
        switch self {
        case .givenFirst: return AppText.text("名在前")
        case .familyFirst: return AppText.text("姓在前")
        }
    }
}

enum AccountAvatarStyle: String, Codable, CaseIterable, Identifiable {
    case initials
    case regionCode

    var id: String { rawValue }
    var title: String {
        switch self {
        case .initials: return AppText.text("姓名首字")
        case .regionCode: return AppText.text("商店地区（CN / US）")
        }
    }
}

enum IPadNavigationStyle: String, Codable, CaseIterable, Identifiable {
    case topAndSidebar
    case sidebarOnly

    var id: String { rawValue }
    var title: String {
        switch self {
        case .topAndSidebar: return AppText.text("顶部标签栏与侧栏")
        case .sidebarOnly: return AppText.text("仅侧栏")
        }
    }
}

struct AppleAccount: Codable, Identifiable {
    var id: String
    var name: String
    var password: String
    var cookie: String
    var dsid: String
    var passwordToken: String
    var storeFront: String
    var fullStoreFront: String
    var firstName: String? = nil
    var lastName: String? = nil
    var creditDisplay: String? = nil
    var creditUpdatedAt: Date? = nil

    /// Approximate visual width in Latin-character units (CJK/wide glyphs ≈ 1.85).
    private static func menuVisualWidth(_ text: String) -> Double {
        var total = 0.0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x2E80...0x9FFF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
            {
                total += 1.85
            } else {
                total += 1.0
            }
        }
        return total
    }

    /// Middle-truncates overly long emails so native `UIMenu` subtitles stay on one line
    /// while preserving the `@domain` portion intact.
    static func compactMenuEmail(_ email: String, maxLength: Int = 19) -> String {
        guard email.count > maxLength else { return email }
        if let at = email.lastIndex(of: "@") {
            let local = email[..<at]
            let domain = email[at...] // includes "@"
            let localBudget = maxLength - domain.count - 1 // reserve 1 char for "…"
            if localBudget >= 5, local.count > localBudget {
                let tailCount = 2
                let headCount = localBudget - tailCount
                return "\(local.prefix(headCount))…\(local.suffix(tailCount))\(domain)"
            }
            if localBudget >= 2, local.count > localBudget {
                return "\(local.prefix(localBudget))…\(domain)"
            }
        }
        let head = max(3, (maxLength - 1) / 2)
        let tail = max(3, maxLength - 1 - head)
        return "\(email.prefix(head))…\(email.suffix(tail))"
    }

    /// Compact title + single-line subtitle + ISO region code for the quick
    /// account-switcher menu. Simplified fork variant: no account note and no
    /// privacy masking (both features were removed from this fork), so the
    /// subtitle is the domain-preserving email, prefixed by the
    /// reauthentication marker when the session has expired.
    func switcherMenuDisplay(nameOrder: AccountNameOrder) -> (title: String, subtitle: String?, regionCode: String?) {
        let regionCode = StoreService.country(forStorefront: storeFront)?.uppercased()
        let rawName = displayName(order: nameOrder)
        let hasDistinctName = !rawName.isEmpty && rawName.caseInsensitiveCompare(id) != .orderedSame

        func composedSubtitle(includeEmail: Bool) -> String? {
            let maxLineWidth = 20.0
            let prefixText = needsReauthentication ? AppText.text("需重新登录") : ""
            if !includeEmail {
                return prefixText.isEmpty ? nil : prefixText
            }
            if prefixText.isEmpty {
                return Self.compactMenuEmail(id, maxLength: 19)
            }
            let remaining = Int(floor(maxLineWidth - Self.menuVisualWidth(prefixText) - 0.8))
            let domainLength = id.lastIndex(of: "@").map { id[$0...].count } ?? 0
            // Include the email beside the marker only if it can stay readable with its domain intact.
            if remaining >= max(9, domainLength + 3) {
                let shortEmail = Self.compactMenuEmail(id, maxLength: remaining)
                return "\(prefixText) \(shortEmail)"
            }
            return prefixText
        }

        if hasDistinctName {
            return (rawName, composedSubtitle(includeEmail: true), regionCode)
        }
        return (Self.compactMenuEmail(id, maxLength: 19), composedSubtitle(includeEmail: false), regionCode)
    }

    /// Authenticated store session: Apple sign-in issues both DSID and token.
    /// Imported profile placeholders leave credentials empty until signed in here.
    var hasValidSession: Bool {
        !dsid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !passwordToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var needsReauthentication: Bool { !hasValidSession }

    static func normalizedIdentifier(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Formats the account name according to the user's preferred given/family order,
    /// without mutating stored `name` (which Apple API / iTunesMetadata serialization expects).
    func formattedName(order: AccountNameOrder) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare(id) != .orderedSame else { return trimmed }

        let explicitFirst = firstName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicitLast = lastName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let given: String
        let family: String
        if !explicitFirst.isEmpty && !explicitLast.isEmpty {
            given = explicitFirst
            family = explicitLast
        } else {
            // Skip heuristic swapping on comma-formatted names (e.g. "Smith, John" or "John Smith, Jr.").
            guard !trimmed.contains(",") else { return trimmed }
            let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { return trimmed }
            given = parts.dropLast().joined(separator: " ")
            family = parts[parts.count - 1]
        }

        switch order {
        case .givenFirst:
            return (!explicitFirst.isEmpty && !explicitLast.isEmpty) ? "\(given) \(family)" : trimmed
        case .familyFirst:
            let noInnerSpace = !family.contains(where: \.isWhitespace) && !given.contains(where: \.isWhitespace)
            let compact = noInnerSpace && Self.isPureEastAsianScript(family) && Self.isPureEastAsianScript(given)
            return compact ? "\(family)\(given)" : "\(family) \(given)"
        }
    }

    func displayName(order: AccountNameOrder) -> String {
        let formatted = formattedName(order: order)
        return formatted.isEmpty ? id : formatted
    }

    private static func isPureEastAsianScript(_ value: String) -> Bool {
        var hasScalar = false
        for scalar in value.unicodeScalars where !scalar.properties.isWhitespace {
            hasScalar = true
            switch scalar.value {
            case 0x1100...0x11FF, // Hangul Jamo
                 0x3005,          // Ideographic iteration mark (々)
                 0x3040...0x30FF, // Hiragana & Katakana
                 0x3130...0x318F, // Hangul Compatibility Jamo
                 0x31F0...0x31FF, // Katakana Phonetic Extensions
                 0x3400...0x4DBF, // CJK Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xAC00...0xD7AF, // Hangul Syllables
                 0xF900...0xFAFF, // CJK Compatibility Ideographs
                 0x20000...0x2A6DF, // CJK Extension B
                 0x2A700...0x323AF, // CJK Extensions C–I
                 0x2F800...0x2FA1F: // CJK Compatibility Ideographs Supplement
                continue
            default:
                return false
            }
        }
        return hasScalar
    }
}

struct DownloadAsset: Codable {
    var app: StoreApp
    var url: URL
    var sinf: Data?
    var sinfs: [Data]?
    var metadata: Data?
    var externalVersionIDs: [String]
    var platform: String
    var account: String

    init(app: StoreApp, url: URL, sinf: Data? = nil, sinfs: [Data]? = nil,
         metadata: Data? = nil, externalVersionIDs: [String] = [],
         platform: String = "", account: String = "") {
        self.app = app
        self.url = url
        self.sinf = sinf ?? sinfs?.first
        self.sinfs = sinfs ?? sinf.map { [$0] }
        self.metadata = metadata
        self.externalVersionIDs = externalVersionIDs
        self.platform = platform
        self.account = account
    }

    /// Drops bulky pre-pack blobs (`sinf`, `sinfs`, binary `metadata` plist, and
    /// historical `externalVersionIDs`) once the IPA is finalized on disk, while
    /// keeping `app`, `url`, `platform`, and `account` intact for display/retry/install.
    func compactedForCompletedJob() -> DownloadAsset {
        var copy = self
        copy.sinf = nil
        copy.sinfs = nil
        copy.metadata = nil
        copy.externalVersionIDs = []
        return copy
    }

    var decodedMetadata: [String: Any]? {
        guard let metadata, !metadata.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: metadata, format: nil) as? [String: Any] else {
            return nil
        }
        return plist
    }
}

struct OwnedApp: Codable, Identifiable {
    var id: String
    var bundleID: String
    var name: String
    var version: String
    var purchaseDate: Date?
    var iconURL: URL?
    var storeApp: StoreApp {
        StoreApp(id: id, name: name, bundleID: bundleID, version: version, iconURL: iconURL)
    }
}

struct OwnedHistorySyncState: Codable, Equatable {
    var completedFullSync: Bool
    var lastSyncedYear: Int
}

enum DownloadStatus: String, Codable {
    case queued, running, pausing, paused, processing, completed, failed
    var title: String {
        switch self {
        case .queued: return AppText.text("等待下载")
        case .running: return AppText.text("下载中")
        case .pausing: return AppText.text("正在暂停")
        case .paused: return AppText.text("已暂停")
        case .processing: return AppText.text("正在处理安装包")
        case .completed: return AppText.text("已完成")
        case .failed: return AppText.text("下载失败")
        }
    }
}

struct DownloadJob: Codable, Identifiable {
    var id = UUID()
    var app: StoreApp
    var asset: DownloadAsset?
    var sourceURL: URL?
    var status: DownloadStatus = .queued
    var downloaded: Int64 = 0
    var expected: Int64 = 0
    var packageIconScanned: Bool?
    /// Persisted before `compactedForCompletedJob()` clears `asset.externalVersionIDs`,
    /// so historical versions always keep their own extracted IPA icon.
    var isOlderVersionArchive: Bool?
    // The cached icon of a tvOS job is the Apple TV catalog artwork.
    var appleTVArtwork: Bool?
    // Legacy non-IPA downloads, kept for old records; never processed as an IPA.
    var rawFormat: String?
    var localFilename: String?
    var error: String?
    /// The download failed because its staging file could not be created:
    /// retrying in the foreground avoids the background session's sandbox.
    var foregroundFallback: Bool?
    var createdAt = Date()
    var progress: Double { expected > 0 ? min(1, max(0, Double(downloaded) / Double(expected))) : 0 }
    var account: String? { asset?.account }
    // IPA metadata usually contains no artwork; keep the App Store icon
    // already associated with the authorized download.
    func completing(with inspected: StoreApp) -> StoreApp {
        var completed = inspected
        // Narrow overwrite guard: only retain previous name when new name is pure ASCII fallback
        // (e.g. "Kwai") while old name already contains non-ASCII localized characters (e.g. "快手").
        let oldName = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName = inspected.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !oldName.isEmpty,
           oldName.contains(where: { !$0.isASCII }),
           (newName.isEmpty || newName.allSatisfy(\.isASCII)) {
            completed.name = oldName
        }
        completed.iconURL = inspected.iconURL ?? app.iconURL ?? asset?.app.iconURL
        completed.storeMarketingVersion = inspected.storeMarketingVersion ?? app.storeMarketingVersion ?? asset?.app.storeMarketingVersion
        if completed.bundleVersion == nil {
            completed.bundleVersion = app.bundleVersion ?? asset?.app.bundleVersion
        }
        return completed
    }
    func displayApp(packageIcon: URL?) -> StoreApp {
        var displayed = app
        displayed.iconURL = packageIcon ?? app.iconURL ?? asset?.app.iconURL
        return displayed
    }
    var resolvedMarketingVersion: String? {
        for candidate in [app.storeMarketingVersion, asset?.app.storeMarketingVersion] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }
    /// User-facing version prioritizing verified App Store marketing version over `CFBundleShortVersionString`.
    var userFacingVersion: String { resolvedMarketingVersion ?? app.version }
    /// App name paired with user-facing version for Live Activity, alerts, and auto-install notices.
    var userFacingTitle: String { [app.name, userFacingVersion].filter { !$0.isEmpty }.joined(separator: " ") }
    /// Build number (`CFBundleVersion`) preserved on the job or dispatch ticket, if known.
    var resolvedBundleVersion: String? {
        for candidate in [app.bundleVersion, asset?.app.bundleVersion] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }
    /// App Store external version identifier associated with the download or dispatch ticket.
    var resolvedExternalVersionID: String? {
        for candidate in [app.externalVersionID, asset?.app.externalVersionID] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }
    /// Concise version label (`v3.8`) for download list rows without internal build numbers or IDs.
    var conciseVersionLabel: String {
        let version = userFacingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty, version != AppVersion.unknown else { return "" }
        return AppVersionLabel.of(version)
    }
    /// Upgrades incomplete or failed jobs loaded from older app saves whose
    /// `app.version` took a stale dotless dispatch short string instead of a dotted `bundleVersion`.
    mutating func reconcileDispatchVersionFromMetadata() {
        guard let plist = asset?.decodedMetadata else { return }
        let dispatchBuild = plistString(plist["bundleVersion"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let dispatchExternalID = plistString(plist["softwareVersionExternalIdentifier"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if app.bundleVersion == nil, !dispatchBuild.isEmpty {
            app.bundleVersion = dispatchBuild
        }
        if (app.externalVersionID ?? "").isEmpty, !dispatchExternalID.isEmpty {
            app.externalVersionID = dispatchExternalID
        }
        guard status != .completed, !dispatchBuild.isEmpty else { return }
        let reconciled = VersionService.reconcileTicketVersion(shortVersion: app.version, buildVersion: dispatchBuild)
        if !reconciled.isEmpty && reconciled != app.version {
            app.version = reconciled
            asset?.app.version = reconciled
        }
        if asset?.app.bundleVersion == nil {
            asset?.app.bundleVersion = dispatchBuild
        }
    }
    /// Where a newer version of this download would come from; nil for
    /// developer-site installers and files without an App ID.
    var updatePlatform: AppPlatform? {
        guard UInt64(app.id).map({ $0 > 0 }) == true else { return nil }
        if rawFormat != nil { return nil }
        switch platformLabel {
        case "tvOS": return .tvOS
        case "iPad": return .iPadOS
        default: return .iOS
        }
    }
    var updateKey: String? { updatePlatform.map { "\($0.rawValue)|\(app.id)" } }
    /// The version as the store names it. A finished IPA reports its own
    /// Info.plist version, which some apps number differently from the store.
    /// A version older than the newest one Apple listed when it was
    /// downloaded. Its own icon may differ from today's store artwork.
    var isOlderVersion: Bool {
        if isOlderVersionArchive == true { return true }
        guard let mine = app.externalVersionID.flatMap(UInt64.init),
              let newest = asset?.externalVersionIDs.compactMap(UInt64.init).max() else { return false }
        return mine < newest
    }

    var storeVersion: String {
        if let marketing = resolvedMarketingVersion {
            return marketing
        }
        let ticket = asset?.app.version ?? ""
        return ticket.isEmpty ? app.version : ticket
    }
    var platformLabel: String {
        if rawFormat != nil { return "Mac" }
        switch asset?.platform.lowercased() {
        case "appletvos", "tvos", "atv9": return "tvOS"
        case "ipad": return "iPad"
        case "ios", "iphoneos": return "iOS"
        default: return "IPA"
        }
    }
    /// True when the downloaded package can be installed on this iOS/iPadOS device.
    /// Excludes legacy raw packages and Apple TV (tvOS) IPAs.
    var canInstallOnCurrentDevice: Bool {
        rawFormat == nil && platformLabel != "tvOS"
    }
}

struct ToolSettings: Codable, Equatable {
    var store = StoreContext()
    var maxConcurrentDownloads = 3
    var maxQueuedDownloads = 10
    var notifications = true
    /// Background checks for newer versions of downloaded apps, with a notification.
    var updateNotifications = true
    /// Background checks of followed apps (new version, price drop, removal), with a notification.
    var watchNotifications = true
    /// Lets a followed paid app have a target price for drop notifications.
    var targetPrices = true
    /// Storefronts compared on the price page and tracked for followed apps.
    var priceRegions = StoreRegions.defaultComparison
    /// Currency prices are converted to for comparison.
    var baseCurrency = "CNY"
    /// Use foreground in-process downloads to bypass nsurlsessiond sandbox issues on enterprise resigns.
    var compatibleDownloadMode = false
    /// Downloads wait while only cellular data is available.
    var wifiOnlyDownloads = false
    /// 免确认安装 (item 122): no install confirmation sheet for any
    /// install tap; installs directly instead. Storage key kept.
    var autoInstall = false
    /// Removes the local downloaded IPA automatically after a native installation succeeds.
    var deletePackageAfterInstall = false
    /// Download progress on the Lock Screen and in the Dynamic Island.
    var downloadLiveActivity = true
    /// iOS 26+ Live Activity mode: "system" (BGContinuedProcessingTask ring, unlimited background)
    /// or "percent" (custom ActivityKit compact percentage).
    var downloadLiveActivityStyle = "system"
    /// Ranks confirmed-delisted matching apps ahead of listed results in keyword search.
    var prioritizeDelistedSearchResults = true
    /// Preferred given/family name order when displaying Apple accounts.
    var accountNameOrder: AccountNameOrder = .familyFirst
    /// Preferred default avatar badge when no custom photo is set (name initial or storefront ISO-2 code).
    var accountAvatarStyle: AccountAvatarStyle = .initials
    /// Preferred navigation chrome on iPad regular-width layouts.
    var iPadNavigationStyle: IPadNavigationStyle = .topAndSidebar
    var plistServer = ""
    /// One-tap installation through the public loopback certificate (default).
    var automaticInstallation = true
    var localInstallation = true
    var localInstallHost = ManifestBuilder.defaultLocalHost
    /// Install through the system installer over a loopback VPN and a pairing
    /// file, keeping the App Store purchase record. Takes precedence when on.
    var nativeInstallation = false
    var versionSources: [VersionSource] = [
        VersionSource(name: "Timbrd", urlTemplate: "https://api.timbrd.com/apple/app-version/index.php?id={id}", containerKey: "", reverse: true),
        VersionSource(name: "Bilin", urlTemplate: "https://apis.bilin.eu.org/history/{id}", containerKey: "data", reverse: false),
        VersionSource.iosDump
    ]
    init() { }
    private enum CodingKeys: String, CodingKey {
        case store, maxConcurrentDownloads, maxQueuedDownloads, notifications
        case plistServer, versionSources, localInstallation, localInstallHost
        case automaticInstallation, updateNotifications, watchNotifications, priceRegions, baseCurrency, targetPrices
        case compatibleDownloadMode, nativeInstallation
        case wifiOnlyDownloads, autoInstall, deletePackageAfterInstall
        case downloadLiveActivity, downloadLiveActivityStyle, prioritizeDelistedSearchResults, accountNameOrder, accountAvatarStyle, iPadNavigationStyle
    }
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        store = try values.decodeIfPresent(StoreContext.self, forKey: .store) ?? store
        maxConcurrentDownloads = min(6, max(1, try values.decodeIfPresent(Int.self, forKey: .maxConcurrentDownloads) ?? maxConcurrentDownloads))
        maxQueuedDownloads = min(100, max(1, try values.decodeIfPresent(Int.self, forKey: .maxQueuedDownloads) ?? maxQueuedDownloads))
        notifications = try values.decodeIfPresent(Bool.self, forKey: .notifications) ?? notifications
        updateNotifications = try values.decodeIfPresent(Bool.self, forKey: .updateNotifications) ?? updateNotifications
        wifiOnlyDownloads = try values.decodeIfPresent(Bool.self, forKey: .wifiOnlyDownloads) ?? wifiOnlyDownloads
        autoInstall = try values.decodeIfPresent(Bool.self, forKey: .autoInstall) ?? autoInstall
        deletePackageAfterInstall = try values.decodeIfPresent(Bool.self, forKey: .deletePackageAfterInstall) ?? deletePackageAfterInstall
        downloadLiveActivity = try values.decodeIfPresent(Bool.self, forKey: .downloadLiveActivity) ?? downloadLiveActivity
        let rawStyle = try values.decodeIfPresent(String.self, forKey: .downloadLiveActivityStyle) ?? downloadLiveActivityStyle
        downloadLiveActivityStyle = (rawStyle == "percent") ? "percent" : "system"
        prioritizeDelistedSearchResults = try values.decodeIfPresent(Bool.self, forKey: .prioritizeDelistedSearchResults) ?? prioritizeDelistedSearchResults
        if let rawOrder = try values.decodeIfPresent(String.self, forKey: .accountNameOrder),
           let parsedOrder = AccountNameOrder(rawValue: rawOrder) {
            accountNameOrder = parsedOrder
        }
        if let rawAvatarStyle = try values.decodeIfPresent(String.self, forKey: .accountAvatarStyle),
           let parsedAvatarStyle = AccountAvatarStyle(rawValue: rawAvatarStyle) {
            accountAvatarStyle = parsedAvatarStyle
        }
        if let rawNav = try values.decodeIfPresent(String.self, forKey: .iPadNavigationStyle),
           let parsedNav = IPadNavigationStyle(rawValue: rawNav) {
            iPadNavigationStyle = parsedNav
        }
        watchNotifications = try values.decodeIfPresent(Bool.self, forKey: .watchNotifications) ?? watchNotifications
        targetPrices = try values.decodeIfPresent(Bool.self, forKey: .targetPrices) ?? targetPrices
        var seenRegions = Set<String>()
        let regions = (try values.decodeIfPresent([String].self, forKey: .priceRegions) ?? priceRegions)
            .map { $0.uppercased() }
            .filter { StoreRegions.codes.contains($0) && seenRegions.insert($0).inserted }
        priceRegions = regions.isEmpty ? priceRegions : regions
        let decodedCurrency = (try values.decodeIfPresent(String.self, forKey: .baseCurrency) ?? baseCurrency)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        if decodedCurrency.count == 3, decodedCurrency.allSatisfy({ $0.isASCII && $0.isLetter }) {
            baseCurrency = decodedCurrency
        }
        compatibleDownloadMode = try values.decodeIfPresent(Bool.self, forKey: .compatibleDownloadMode) ?? compatibleDownloadMode
        plistServer = try values.decodeIfPresent(String.self, forKey: .plistServer) ?? plistServer
        localInstallation = try values.decodeIfPresent(Bool.self, forKey: .localInstallation) ?? plistServer.isEmpty
        localInstallHost = ManifestBuilder.migratedLocalHost(try values.decodeIfPresent(String.self, forKey: .localInstallHost) ?? localInstallHost)
        automaticInstallation = try values.decodeIfPresent(Bool.self, forKey: .automaticInstallation) ?? automaticInstallation
        nativeInstallation = try values.decodeIfPresent(Bool.self, forKey: .nativeInstallation) ?? nativeInstallation
        let decodedSources = try values.decodeIfPresent([VersionSource].self, forKey: .versionSources) ?? versionSources
        var seenSourceIDs = Set<UUID>()
        versionSources = decodedSources.filter { seenSourceIDs.insert($0.id).inserted }
    }
}

struct VersionSource: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var urlTemplate: String
    var containerKey: String
    var reverse: Bool
    var enabled = true

    static let iosDump = VersionSource(name: "iosdump", urlTemplate: "https://iosdump.apdoilaan.work/history/{appId}", containerKey: "data", reverse: false)
    /// Placeholders for the App ID; both spellings are in use.
    static let placeholders = ["{id}", "{appId}", "{appid}", "{APPID}"]
    var hasPlaceholder: Bool { Self.placeholders.contains { urlTemplate.contains($0) } }
    /// The request URL for `appID`, or nil when the template is not a usable https address.
    func url(for appID: String) -> URL? {
        guard hasPlaceholder else { return nil }
        let filled = Self.placeholders.reduce(urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)) {
            $0.replacingOccurrences(of: $1, with: appID)
        }
        guard let url = URL(string: filled), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
}

enum SearchQuery: Equatable {
    case keyword(String), appID(String, versionID: String?), bundleID(String)

    static func parse(_ input: String) throws -> SearchQuery {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ToolError.message(AppText.text("请输入应用名称、App ID 或 App Store 链接")) }
        let parsedURL = URL(string: text)
            ?? text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        if let url = parsedURL, url.host?.lowercased() == "apps.apple.com" {
            let parts = url.pathComponents
            if let id = parts.first(where: { $0.hasPrefix("id") && $0.dropFirst(2).allSatisfy({ $0.isASCII && $0.isNumber }) && $0.count > 2 }) {
                return .appID(String(id.dropFirst(2)), versionID: nil)
            }
            throw ToolError.message(AppText.text("App Store 链接中没有有效 App ID"))
        }
        let parts = text.components(separatedBy: CharacterSet(charactersIn: " ,，:/+\t\n")).filter { !$0.isEmpty }
        if (1...2).contains(parts.count), parts.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) {
            return .appID(parts[0], versionID: parts.count == 2 ? parts[1] : nil)
        }
        if isLikelyBundleID(text) {
            return .bundleID(text)
        }
        return .keyword(text)
    }

    static func isLikelyBundleID(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace), !text.contains("/"), !text.contains(":") else { return false }
        let segments = text.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 3 else { return false }
        guard let first = segments.first, let firstChar = first.first, firstChar.isASCII && firstChar.isLetter else { return false }
        for seg in segments {
            guard !seg.isEmpty else { return false }
            guard seg.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return false }
        }
        return true
    }
}

enum LocalResources {
    static var isPreview: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--visual-preview")
        #else
        return false
        #endif
    }
    static var defaults: UserDefaults {
        isPreview ? UserDefaults(suiteName: "app.local.iPadn.visual-preview")! : .standard
    }
    static let settings = "storage_downloadConfig"
    static let searchHistory = "storage_searchHistory"
    static let guid = "storage_appleStoreMac"
    static let accounts = "keychain_appleStoreLogin"
    static let activeAccount = "storage_activeAccount"
    static let jobsFilename = "download-jobs.json"
    static let versionsFilename = "versions.json"
    static let ownedFilename = "owned-apps.json"
    static let ownedHistoryStateFilename = "owned-history-state.json"

    // Resolved and created once per launch: these are read from list rows
    // many times a second, so they must not touch the file system each time.
    static let support: URL = prepared(
        (isPreview ? FileManager.default.temporaryDirectory.appendingPathComponent("iPadn-Preview/Support") :
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("iPadn", isDirectory: true))
    static let packages: URL = prepared(
        (isPreview ? FileManager.default.temporaryDirectory.appendingPathComponent("iPadn-Preview/Documents") :
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("Packages", isDirectory: true))
    /// Cached canonical root for `packages`, resolved once per process to avoid repeated
    /// `resolvingSymlinksInPath()` syscalls during list rendering.
    static let canonicalPackagesRoot: URL = packages.resolvingSymlinksInPath().standardizedFileURL
    private static func prepared(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var excluded = url
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return url
    }
    @discardableResult
    static func ensureDirectoriesExist() -> Bool {
        let fm = FileManager.default
        let s = (try? fm.createDirectory(at: support, withIntermediateDirectories: true)) != nil
        let p = (try? fm.createDirectory(at: packages, withIntermediateDirectories: true)) != nil
        return s && p
    }
    static func resumeURL(_ id: UUID) -> URL { support.appendingPathComponent("\(id.uuidString).resume") }
    static func stagingURL(_ id: UUID) -> URL { support.appendingPathComponent("\(id.uuidString).download") }
    static func packageURL(_ filename: String) -> URL? {
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.contains("\\") else { return nil }
        let root = canonicalPackagesRoot
        let file = root.appendingPathComponent(filename).resolvingSymlinksInPath().standardizedFileURL
        guard file.deletingLastPathComponent() == root,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }
    static func load<T: Decodable>(_ type: T.Type, filename: String) -> T? {
        guard let data = try? Data(contentsOf: support.appendingPathComponent(filename)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    static func loadChecked<T: Decodable>(_ type: T.Type, filename: String) throws -> T? {
        let file = support.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    }
    static func save<T: Encodable>(_ value: T, filename: String) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: support.appendingPathComponent(filename), options: .atomic)
    }
}

/// Preflight free-space guard reusing the existing localized "存储空间不足" message
/// (zero new localization keys) before large downloads, ZIP rewrites, or SINF transfers.
enum DiskSpaceGuard {
    static func availableBytes(at directory: URL = LocalResources.packages) -> Int64? {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let raw = values?.volumeAvailableCapacity {
            return Int64(raw)
        }
        return nil
    }

    static func ensureAvailable(bytes required: Int64, at directory: URL = LocalResources.packages) throws {
        guard required > 0, let free = availableBytes(at: directory) else { return }
        guard free >= required else {
            throw ToolError.message(AppText.text("存储空间不足"))
        }
    }
}

private final class FileByteFormatterCache: @unchecked Sendable {
    static let shared = FileByteFormatterCache()
    private let lock = NSLock()
    private let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    func format(_ count: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(fromByteCount: count)
    }
}

extension Int64 {
    var byteLabel: String { FileByteFormatterCache.shared.format(self) }
}

func plistString(_ value: Any?) -> String {
    guard let value = value else { return "" }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}


enum VersionOrder {
    /// Dotted versions compared part by part ("1.10" is newer than "1.9",
    /// "2.0" equals "2.0.0", "2.5.0" is newer than "2.5.0-beta.1").
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parsed(candidate), b = parsed(current)
        guard !a.parts.isEmpty, !b.parts.isEmpty else { return false }
        for index in 0..<max(a.parts.count, b.parts.count) {
            let x = index < a.parts.count ? a.parts[index] : "0"
            let y = index < b.parts.count ? b.parts[index] : "0"
            let cmp = compareNumericStrings(x, y)
            if cmp != 0 { return cmp > 0 }
        }
        switch (a.prerelease, b.prerelease) {
        case (nil, .some): return true
        case (.some, nil): return false
        case (nil, nil): return false
        case let (aPre?, bPre?): return comparePrerelease(aPre, bPre) > 0
        }
    }

    private static func parsed(_ version: String) -> (parts: [String], prerelease: String?) {
        // Item 121: a leading "v"/"V" (and surrounding quotes,
        // punctuation or whitespace) is not part of the version:
        // "v3.20.2" compares as 3.20.2 on both sides.
        var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'‘’“”.,;:!?()[]{}<>"))
        while let first = trimmed.unicodeScalars.first, junk.contains(first) {
            trimmed.removeFirst()
        }
        while let last = trimmed.unicodeScalars.last, junk.contains(last) {
            trimmed.removeLast()
        }
        if trimmed.first == "v" || trimmed.first == "V" {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty else { return ([], nil) }
        // Ignore SemVer build metadata (+build...).
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let dashSplit = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = String(dashSplit[0])
        let prerelease: String? = dashSplit.count > 1 && !dashSplit[1].isEmpty ? String(dashSplit[1]) : nil
        var result: [String] = []
        for part in core.split(separator: ".", omittingEmptySubsequences: false) {
            // "3b2" counts as 3; anything without leading digits ends the comparison.
            let digits = part.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty else { return (result, prerelease) }
            result.append(normalizedDigits(digits))
        }
        return (result, prerelease)
    }

    private static func normalizedDigits(_ digits: Substring) -> String {
        let stripped = digits.drop(while: { $0 == "0" })
        return stripped.isEmpty ? "0" : String(stripped)
    }

    private static func compareNumericStrings(_ lhs: String, _ rhs: String) -> Int {
        if lhs.count != rhs.count { return lhs.count > rhs.count ? 1 : -1 }
        if lhs == rhs { return 0 }
        return lhs > rhs ? 1 : -1
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let b = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for index in 0..<min(a.count, b.count) {
            let x = a[index], y = b[index]
            if x == y { continue }
            let xNum = !x.isEmpty && x.allSatisfy({ $0.isASCII && $0.isNumber })
            let yNum = !y.isEmpty && y.allSatisfy({ $0.isASCII && $0.isNumber })
            if xNum && yNum {
                let cmp = compareNumericStrings(normalizedDigits(x), normalizedDigits(y))
                if cmp != 0 { return cmp }
            } else if xNum != yNum {
                return xNum ? -1 : 1
            } else {
                return x > y ? 1 : -1
            }
        }
        if a.count != b.count { return a.count > b.count ? 1 : -1 }
        return 0
    }
}

enum DownloadFilter: String {
    case all = "全部", active = "进行中", paused = "已暂停", completed = "已完成", failed = "失败"
    func includes(_ status: DownloadStatus) -> Bool {
        switch self {
        case .all: return true
        case .active: return [.queued, .running, .pausing, .processing].contains(status)
        case .paused: return status == .paused
        case .completed: return status == .completed
        case .failed: return status == .failed
        }
    }
}

extension DownloadStatus {
    var symbol: String {
        switch self {
        case .queued: return "clock"
        case .running: return "arrow.down"
        case .pausing, .paused: return "pause.fill"
        case .processing: return "shippingbox"
        case .completed: return "checkmark"
        case .failed: return "exclamationmark.circle"
        }
    }
}
