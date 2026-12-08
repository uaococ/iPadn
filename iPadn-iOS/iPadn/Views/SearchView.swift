import SwiftUI
import CryptoKit
import ImageIO
import UIKit

/// App Store-style search: title with the account avatar on one line, a
/// capsule search bar under it, filter chips, recent
/// searches as suggestions, and result rows with a "获取" capsule.
struct SearchView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmClear = false
    @State private var viewingFavorite: StoreApp?
    @State private var headerAway = false
    @State private var searchCardWidth: CGFloat = 0
    @State private var recentHeaderWidth: CGFloat = 0
    @State private var recentFooterWidth: CGFloat = 0
    private var displayedRegions: [String] {
        var list = store.settings.searchRegions
        let active = store.settings.store.country.uppercased()
        if !active.isEmpty && !list.contains(active) {
            list.insert(active, at: 0)
        }
        return list.isEmpty ? StoreRegions.defaultSearchRegions : list
    }
    var body: some View {
        List {
            Section {
                PageHeader(title: "搜索") { AccountMenuButton() }
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 2, trailing: 12))
                SearchInput(text: $store.searchText, placeholder: "应用名称、App ID 或链接", capsule: true,
                            submit: { store.search() }, clear: { store.clearSearch() })
                    .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                        if abs(searchCardWidth - nextWidth) > 0.5 { searchCardWidth = nextWidth }
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) { regionPicker; platformPicker }
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0))
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)

            // Placeholders where the results will appear, so they replace the
            // loading rows instead of pushing everything down.
            if store.searching {
                Section {
                    HStack { ProgressView(); Text("正在搜索…").font(.subheadline).foregroundStyle(.secondary); Spacer(); Button("取消") { store.cancelSearch() } }
                    if store.results.isEmpty { AppSkeleton(); AppSkeleton() }
                }
            }
            if let error = store.searchError {
                Section { InlineIssue(message: error) { store.search(store.lastSearchTerm) } }
            }
            if !store.results.isEmpty {
                Section {
                    ForEach(store.results) { app in resultRow(app, note: app.tvOSCandidate == true ? AppText.text("可能支持 Apple TV") : nil) }
                } header: { Text("\(store.results.count) 个结果") }
            }
            if !store.localResults.isEmpty {
                Section {
                    ForEach(store.localResults.map(LocalSearchResultRow.init)) { item in
                        resultRow(item.app, note: nil)
                    }
                } header: { Text("更多结果") }
            }
            if store.results.isEmpty && store.localResults.isEmpty && store.hasSearched && !store.searching && store.searchError == nil {
                Section {
                    EmptyState(title: "无结果", message: "“\(store.lastSearchTerm)”没有匹配的应用。试试 App ID、App Store 链接或其他地区。",
                               symbol: "magnifyingglass", actionTitle: "清除搜索", action: { store.clearSearch() })
                }.listRowBackground(Color.clear)
            }
            if !store.hasSearched && !store.searching {
                suggestions
            }
        }
        .animation(UX.motion(reduceMotion), value: store.searchHistory.map(\.id))
        .animation(UX.motion(reduceMotion), value: store.favorites.map(\.id))
        .toolPage()
        .rootTabBar("搜索", headerScrolledAway: headerAway)
        .compatibleNavigationDestination(item: $viewingFavorite) { app in AppDetailView(app: app) }
        .task { await store.loadNameCatalog() }
        .task { await store.checkWatched() }
        .task { await store.ensureOwnedLoaded() }
    }

    /// Distinct section-scoped row identity prevents UICollectionView diffing
    /// from ghosting duplicate cells when an app moves from local to remote results.
    private struct LocalSearchResultRow: Identifiable {
        let app: StoreApp
        var id: String { "local:" + app.id }
    }

    private func resultRow(_ app: StoreApp, note: String?) -> some View {
        NavigationLink { AppDetailView(app: app) } label: {
            AppRow(app: app, subtitle: note.map { [app.displayCategory, $0].filter { !$0.isEmpty }.joined(separator: " · ") }) {
                StoreDownloadActionButton(
                    app: app,
                    idleTitle: store.settings.store.platform.supportsIPA ? "获取" : "获取 PKG",
                    filled: false,
                    insideNavigationLink: true,
                    alignment: .center,
                    idleAccessibilityLabel: AppText.text("获取 \(app.name)")
                )
            }
        }
        .contextMenu {
            Button(store.isFavorite(app) ? "取消关注" : "关注", systemImage: store.isFavorite(app) ? "bell.slash" : "bell") {
                store.toggleFavorite(app); UX.feedback()
            }
        }
    }

    private var recentHeaderOutset: CGFloat {
        guard searchCardWidth > recentHeaderWidth, recentHeaderWidth > 0 else { return 0 }
        return (searchCardWidth - recentHeaderWidth) / 2
    }

    private var recentFooterOutset: CGFloat {
        guard searchCardWidth > recentFooterWidth, recentFooterWidth > 0 else { return 0 }
        return (searchCardWidth - recentFooterWidth) / 2
    }

    @ViewBuilder private var suggestions: some View {
        if !store.searchHistory.isEmpty {
            // Short terms as chips that wrap, rather than one wide row each.
            Section {
                ChipFlow(spacing: 8) {
                    ForEach(Array(store.searchHistory.prefix(12))) { item in
                        // Tap searches; a long press lifts just this chip with a Delete menu.
                        MenuChip(title: item.term, symbol: "magnifyingglass", identifier: "history.\(item.id)",
                                 deleteTitle: AppText.text("删除")) {
                            store.search(item.term)
                        } onDelete: {
                            withAnimation { store.removeHistory(item.term) }
                        }
                    }
                }
                .listRowBackground(Color.clear)
                // Flush with the SearchInput outer edges (leading/trailing = 0).
                // Vertical 7pt margin keeps every 38pt capsule (r = 19pt) inside
                // the transparent cell's corner mask without clipping its ends.
                .listRowInsets(EdgeInsets(top: 7, leading: 0, bottom: 7, trailing: 0))
            } header: {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0)
                        .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                            if abs(recentHeaderWidth - nextWidth) > 0.5 { recentHeaderWidth = nextWidth }
                        }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("最近搜索").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("清除") { confirmClear = true }
                            .font(.body)
                            .textCase(nil)
                            .fixedSize()
                            .actionConfirmation(isPresented: $confirmClear, title: "清除最近搜索？", confirmTitle: "清除") {
                                withAnimation(UX.motion(reduceMotion)) { store.clearHistory() }
                            }
                    }
                    .padding(.horizontal, -recentHeaderOutset)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0)
                        .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                            if abs(recentFooterWidth - nextWidth) > 0.5 { recentFooterWidth = nextWidth }
                        }
                    Text("长按可删除单条记录。")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, -recentFooterOutset)
                }
            }
        }
        if !store.favorites.isEmpty {
            Section {
                ForEach(store.favorites) { app in
                    Button { viewingFavorite = app } label: {
                        HStack {
                            WatchRow(app: app)
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }
                        .buttonStyle(RevealRowButtonStyle())
                        .accessibilityIdentifier("favorite." + app.id)
                        .revealDelete(id: "favorite." + app.id, title: "取消关注", fills: true) { withAnimation { store.toggleFavorite(app) } }
                }
            } header: {
                HStack {
                    Text("关注").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                    Spacer()
                    if store.watchChecking { ProgressView().controlSize(.small) }
                }
            }
        }
        // The charts come after what the user searched and follows.
        DiscoverSection()
    }

    private func chip(_ title: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.caption.weight(.semibold))
            Text(title).font(.subheadline.weight(.medium))
            Image(systemName: "chevron.down").font(.caption2.weight(.bold))
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12).frame(minHeight: 32)
        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().stroke(Color(.separator), lineWidth: 0.5))
    }
    private var regionPicker: some View {
        Menu {
            Picker("商店地区", selection: $store.settings.store.country) {
                ForEach(displayedRegions, id: \.self) { code in Text(StoreRegions.name(code)).tag(code) }
            }
        } label: { chip(StoreRegions.name(store.settings.store.country), symbol: "globe") }
        .accessibilityLabel("商店地区")
    }
    private var platformPicker: some View {
        Menu {
            Picker("应用平台", selection: $store.settings.store.platform) {
                ForEach(AppPlatform.allCases) { platform in Label(platform.title, systemImage: platform.symbol).tag(platform) }
            }
        } label: { chip(store.settings.store.platform.title, symbol: store.settings.store.platform.symbol) }
        .accessibilityLabel("应用平台：\(store.settings.store.platform.title)")
    }
}

/// App Store's top-right account button: avatar with a quick account switcher.
struct AccountMenuButton: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    var body: some View {
        Menu {
            if !apple.accounts.isEmpty {
                Section("切换账号") {
                    ForEach(apple.accounts) { account in
                        Button {
                            if account.needsReauthentication {
                                store.selectTab(.accounts)
                                UX.feedback()
                            } else {
                                apple.select(account.id)
                                UX.feedback()
                            }
                        } label: {
                            if account.needsReauthentication {
                                Label("\(account.id)（需重新登录）", systemImage: "person.crop.circle.badge.exclamationmark")
                            } else {
                                Label(account.id, systemImage: account.id == apple.activeID ? "checkmark.circle.fill" : "person.crop.circle")
                            }
                        }
                    }
                }
            }
            Button("账号与设置", systemImage: "person.crop.circle") { store.selectTab(.accounts) }
        } label: {
            AccountAvatar(account: apple.active, size: 32, nameOrder: store.settings.accountNameOrder)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("切换或管理账号")
    }
}

/// Persists optional user-picked account avatars in `Application Support/AccountAvatars/`.
/// Stored as 512x512 square PNG (when alpha transparency is present) or JPEG (when opaque),
/// keyed by SHA-256 of the normalized account identifier. All disk I/O runs asynchronously on
/// a dedicated serial queue so SwiftUI `body` never blocks on filesystem reads.
@MainActor
final class AccountAvatarStore: ObservableObject {
    static let shared = AccountAvatarStore()
    nonisolated static let maxImportBytes = 25 * 1024 * 1024
    private nonisolated static let outputSide: CGFloat = 512
    private nonisolated static let previewMaxPixelSize = 1536
    private nonisolated static let maxSourceDimension = 24_000
    private nonisolated static let maxSourcePixels: Int64 = 100_000_000

    private final class GenerationTable: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]

        func current(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return values[key] ?? 0
        }

        @discardableResult
        func bump(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            let next = (values[key] ?? 0) &+ 1
            values[key] = next
            return next
        }
    }

    struct CropPreview {
        let image: UIImage
        let hasTransparency: Bool
    }

    @Published private(set) var revision = 0
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 32
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    private var missing = Set<String>()
    private var loading = Set<String>()
    private let generations = GenerationTable()
    private let diskQueue = DispatchQueue(label: "iPadn.avatar-disk", qos: .userInitiated)

    private init() {}

    private nonisolated static var directory: URL {
        LocalResources.support.appendingPathComponent("AccountAvatars", isDirectory: true)
    }

    private nonisolated static func normalizedKey(for accountID: String) -> String {
        AppleAccount.normalizedIdentifier(accountID)
    }

    private nonisolated static func fileURLs(forKey key: String) -> (png: URL, jpg: URL) {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = directory
        return (
            png: dir.appendingPathComponent(digest + ".png"),
            jpg: dir.appendingPathComponent(digest + ".jpg")
        )
    }

    private nonisolated static func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        return max(1, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }

    func image(for accountID: String) -> UIImage? {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if missing.contains(key) { return nil }
        if loading.insert(key).inserted {
            let expectedGen = generations.current(for: key)
            let urls = Self.fileURLs(forKey: key)
            let queue = diskQueue
            Task { @MainActor [weak self] in
                let loaded: (UIImage, Int)? = await withCheckedContinuation { continuation in
                    queue.async {
                        let fm = FileManager()
                        for candidate in [urls.png, urls.jpg] {
                            guard fm.fileExists(atPath: candidate.path),
                                  let data = try? Data(contentsOf: candidate),
                                  let img = UIImage(data: data) else { continue }
                            continuation.resume(returning: (img, Self.imageCost(img)))
                            return
                        }
                        continuation.resume(returning: nil)
                    }
                }
                guard let self else { return }
                self.loading.remove(key)
                guard self.generations.current(for: key) == expectedGen else { return }
                if let (img, cost) = loaded {
                    self.cache.setObject(img, forKey: key as NSString, cost: cost)
                    self.missing.remove(key)
                    self.revision &+= 1
                } else {
                    self.missing.insert(key)
                }
            }
        }
        return nil
    }

    func hasCustomAvatar(for accountID: String) -> Bool {
        image(for: accountID) != nil
    }

    /// Safely decodes and orientation-normalizes a picked image off `@MainActor` with
    /// pixel-dimension bomb guards (never falls back to unbounded full-resolution decode).
    nonisolated static func prepareCropPreview(from data: Data, maxBytes: Int = AccountAvatarStore.maxImportBytes) throws -> CropPreview {
        guard !data.isEmpty, data.count <= maxBytes else {
            throw ToolError.message(
                data.count > maxBytes
                    ? AppText.text("图片文件过大，请选择 25 MB 以内的图片")
                    : AppText.text("无法读取所选图片，请换一张重试")
            )
        }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int {
            guard width > 0, height > 0,
                  width <= maxSourceDimension, height <= maxSourceDimension,
                  Int64(width) * Int64(height) <= maxSourcePixels else {
                throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
            }
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: previewMaxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        let image = UIImage(cgImage: cg, scale: 1, orientation: .up)
        return CropPreview(image: image, hasTransparency: cgImageHasTransparency(cg))
    }

    /// Renders the user-selected square crop region to 512×512 PNG (if alpha present) or JPEG
    /// and writes it on the serialized disk queue guarded by a per-account generation counter.
    func saveCropped(image: UIImage, cropRect: CGRect, for accountID: String) async throws {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty, let cgSource = image.cgImage else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        let targetGen = generations.bump(for: key)
        let genTable = generations
        let urls = Self.fileURLs(forKey: key)
        let queue = diskQueue
        let side = Self.outputSide
        let imgSize = image.size

        let saved: (UIImage, Int)? = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard genTable.current(for: key) == targetGen else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let encoded = Self.renderCroppedAvatar(cgSource: cgSource, logicalSize: imgSize, cropRect: cropRect, side: side),
                      let decoded = UIImage(data: encoded.data) else {
                    continuation.resume(throwing: ToolError.message(AppText.text("无法读取所选图片，请换一张重试")))
                    return
                }
                guard genTable.current(for: key) == targetGen else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    let fm = FileManager()
                    let primary = encoded.isPNG ? urls.png : urls.jpg
                    let stale = encoded.isPNG ? urls.jpg : urls.png
                    try fm.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoded.data.write(to: primary, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try? fm.removeItem(at: stale)
                    continuation.resume(returning: (decoded, Self.imageCost(decoded)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        guard let (decoded, cost) = saved, generations.current(for: key) == targetGen else { return }
        cache.setObject(decoded, forKey: key as NSString, cost: cost)
        missing.remove(key)
        loading.remove(key)
        revision &+= 1
    }

    func save(imageData: Data, for accountID: String) async throws {
        let preview = try await Task.detached(priority: .userInitiated) {
            try Self.prepareCropPreview(from: imageData)
        }.value
        let side = min(preview.image.size.width, preview.image.size.height)
        let rect = CGRect(
            x: (preview.image.size.width - side) * 0.5,
            y: (preview.image.size.height - side) * 0.5,
            width: side,
            height: side
        )
        try await saveCropped(image: preview.image, cropRect: rect, for: accountID)
    }

    func remove(for accountID: String) {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty else { return }
        let targetGen = generations.bump(for: key)
        let genTable = generations
        let urls = Self.fileURLs(forKey: key)
        cache.removeObject(forKey: key as NSString)
        loading.remove(key)
        missing.insert(key)
        revision &+= 1
        diskQueue.async {
            guard genTable.current(for: key) == targetGen else { return }
            let fm = FileManager()
            try? fm.removeItem(at: urls.png)
            try? fm.removeItem(at: urls.jpg)
        }
    }

    private nonisolated static let maxBackupAvatarBytes = 1 * 1024 * 1024
    private nonisolated static let maxBackupTotalBytes = 8 * 1024 * 1024
    private nonisolated static let maxBackupAvatarCount = 24

    /// Exports existing on-disk custom avatars as base64 strings keyed by normalized account ID.
    func exportEncodedAvatars(for accountIDs: [String]) -> [String: String] {
        var uniqueKeys: [String] = []
        var seen = Set<String>()
        for id in accountIDs {
            let key = Self.normalizedKey(for: id)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            uniqueKeys.append(key)
            if uniqueKeys.count >= Self.maxBackupAvatarCount { break }
        }
        guard !uniqueKeys.isEmpty else { return [:] }
        return diskQueue.sync {
            let fm = FileManager()
            var encoded: [String: String] = [:]
            var totalBytes = 0
            for key in uniqueKeys {
                let urls = Self.fileURLs(forKey: key)
                for candidate in [urls.png, urls.jpg] {
                    guard fm.fileExists(atPath: candidate.path),
                          let data = try? Data(contentsOf: candidate),
                          !data.isEmpty,
                          data.count <= Self.maxBackupAvatarBytes,
                          totalBytes + data.count <= Self.maxBackupTotalBytes else { continue }
                    encoded[key] = data.base64EncodedString()
                    totalBytes += data.count
                    break
                }
            }
            return encoded
        }
    }

    /// Restores base64-encoded custom avatars from a backup through full image validation and re-encoding.
    func importEncodedAvatars(_ map: [String: String], overwriteExisting: Bool) async {
        guard !map.isEmpty else { return }
        let entries = Array(map.prefix(Self.maxBackupAvatarCount))
        for (rawKey, base64) in entries {
            let key = Self.normalizedKey(for: rawKey)
            guard !key.isEmpty,
                  base64.utf8.count <= (Self.maxBackupAvatarBytes * 4) / 3 + 64,
                  let data = Data(base64Encoded: base64),
                  !data.isEmpty,
                  data.count <= Self.maxBackupAvatarBytes else { continue }
            if !overwriteExisting {
                let urls = Self.fileURLs(forKey: key)
                let exists: Bool = await withCheckedContinuation { continuation in
                    diskQueue.async {
                        let fm = FileManager()
                        continuation.resume(returning: fm.fileExists(atPath: urls.png.path) || fm.fileExists(atPath: urls.jpg.path))
                    }
                }
                if exists { continue }
            }
            try? await save(imageData: data, for: key)
        }
    }

    private nonisolated static func cgImageHasTransparency(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let sampleSide = 32
        var alpha = [UInt8](repeating: 255, count: sampleSide * sampleSide)
        guard let ctx = CGContext(
            data: &alpha,
            width: sampleSide,
            height: sampleSide,
            bitsPerComponent: 8,
            bytesPerRow: sampleSide,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.clear(CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        return alpha.contains { $0 < 250 }
    }

    private nonisolated static func renderCroppedAvatar(
        cgSource: CGImage,
        logicalSize: CGSize,
        cropRect: CGRect,
        side: CGFloat
    ) -> (data: Data, isPNG: Bool)? {
        guard logicalSize.width > 0, logicalSize.height > 0, cropRect.width > 0, cropRect.height > 0 else { return nil }
        let pxW = CGFloat(cgSource.width)
        let pxH = CGFloat(cgSource.height)
        let scaleX = pxW / logicalSize.width
        let scaleY = pxH / logicalSize.height
        let cropSidePx = max(1, min(cropRect.width * scaleX, cropRect.height * scaleY, pxW, pxH))
        let originX = min(max(0, (cropRect.midX * scaleX - cropSidePx * 0.5).rounded(.toNearestOrAwayFromZero)), max(0, pxW - cropSidePx))
        let originY = min(max(0, (cropRect.midY * scaleY - cropSidePx * 0.5).rounded(.toNearestOrAwayFromZero)), max(0, pxH - cropSidePx))
        let pixelRect = CGRect(x: originX, y: originY, width: cropSidePx, height: cropSidePx).integral
        guard let croppedCG = cgSource.cropping(to: pixelRect), croppedCG.width > 0, croppedCG.height > 0 else { return nil }

        let keepAlpha = cgImageHasTransparency(croppedCG)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !keepAlpha
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let rendered = renderer.image { ctx in
            if !keepAlpha {
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            ctx.cgContext.interpolationQuality = .high
            UIImage(cgImage: croppedCG, scale: 1, orientation: .up)
                .draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        if keepAlpha, let png = rendered.pngData() {
            return (png, true)
        }
        if let jpg = rendered.jpegData(compressionQuality: 0.88) {
            return (jpg, false)
        }
        return nil
    }
}

struct AccountAvatar: View {
    let account: AppleAccount?
    var size: CGFloat = 32
    var nameOrder: AccountNameOrder = .givenFirst
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var avatarStore = AccountAvatarStore.shared
    private var initials: String {
        guard let account else { return "" }
        let trimmed = account.displayName(order: nameOrder).trimmingCharacters(in: .whitespacesAndNewlines)
        if let meaningful = trimmed.first(where: { $0.isLetter || $0.isNumber }) {
            return String(meaningful).uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }
    private var customImage: UIImage? {
        _ = avatarStore.revision
        guard let account else { return nil }
        return avatarStore.image(for: account.id)
    }
    private var gradientColors: [Color] {
        colorScheme == .dark
            ? [Color(red: 0.42, green: 0.44, blue: 0.46), Color(red: 0.31, green: 0.33, blue: 0.35)]
            : [Color(red: 0.64, green: 0.65, blue: 0.68), Color(red: 0.52, green: 0.54, blue: 0.57)]
    }
    var body: some View {
        ZStack {
            if account == nil {
                Circle().fill(Color(.tertiarySystemFill))
                Image(systemName: "person.fill").font(.system(size: size * 0.5)).foregroundStyle(.secondary)
            } else if let customImage {
                Image(uiImage: customImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                Circle().fill(LinearGradient(colors: gradientColors,
                                             startPoint: .top, endPoint: .bottom))
                Text(initials)
                    .font(.system(size: size * 0.45, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .contentTransition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
