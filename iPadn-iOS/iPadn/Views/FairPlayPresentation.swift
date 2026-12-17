import SwiftUI
import Combine

enum PackageRoute: Hashable {
    case unlinked(URL)
}

struct StandalonePackageMeta: Equatable {
    let name: String
    let version: String
    let bundleID: String
    let bytes: Int64
    let iconURL: URL?
}

/// Presentation only. Tasks and history belong exclusively to the existing hub
/// and record store. No task is started until collision checks/confirmation pass.
@MainActor
final class FairPlayPresentation: ObservableObject {
    static let shared = FairPlayPresentation()
    @Published var path = NavigationPath() {
        didSet {
            if path.isEmpty {
                routes.removeAll()
            } else if path.count < routes.count {
                routes = Array(routes.prefix(path.count))
            }
        }
    }
    private(set) var routes: [PackageRoute] = []
    @Published private(set) var navigationRevision = UUID()
    @Published private(set) var fileRevision = UUID()
    @Published var replacement: StartRequest?
    @Published var busy = false
    @Published var message: String?
    @Published private(set) var detections: [URL: IPADetection] = [:]
    @Published private(set) var detecting: Set<URL> = []
    @Published private(set) var localMetadata: [URL: StandalonePackageMeta] = [:]
    private var detectedIdentities: [URL: String] = [:]
    private var metadataIdentities: [URL: String] = [:]
    private var detectionTasks: [URL: Task<Void, Never>] = [:]
    private var metadataTasks: [URL: Task<Void, Never>] = [:]
    private var cancellation = Set<UUID>()
    private enum CachedURL {
        case found(URL)
        case missing
    }

    private var cachedFileRevision: UUID?
    private var cachedRecordRevision: Int = -1
    private var currentOutputCache: [UUID: CachedURL] = [:]
    private var fileSizeCache: [URL: Int] = [:]
    private var newestRecordIDByOutputName: [String: UUID] = [:]
    private var attemptsByJobID: [UUID: [DecryptRecord]] = [:]
    private var attemptsBySourceKey: [String: [DecryptRecord]] = [:]

    private func ensureLookupCacheCurrent() {
        let rev = records.cacheRevision
        if cachedFileRevision != fileRevision || cachedRecordRevision != rev {
            currentOutputCache.removeAll(keepingCapacity: true)
            fileSizeCache.removeAll(keepingCapacity: true)
            rebuildRecordIndices()
            cachedFileRevision = fileRevision
            cachedRecordRevision = rev
        }
    }

    private func rebuildRecordIndices() {
        newestRecordIDByOutputName.removeAll(keepingCapacity: true)
        attemptsByJobID.removeAll(keepingCapacity: true)
        attemptsBySourceKey.removeAll(keepingCapacity: true)
        for record in records.records {
            if let name = record.outputName, newestRecordIDByOutputName[name] == nil {
                newestRecordIDByOutputName[name] = record.id
            }
            if let jobID = record.sourceJobID {
                attemptsByJobID[jobID, default: []].append(record)
            } else {
                let key = "\(record.sourceName)|\(record.sourceBytes)"
                attemptsBySourceKey[key, default: []].append(record)
            }
        }
    }

    private func cachedFileSize(of url: URL) -> Int {
        ensureLookupCacheCurrent()
        if let size = fileSizeCache[url] { return size }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        fileSizeCache[url] = size
        return size
    }

    struct StartRequest: Identifiable {
        let id = UUID()
        let url: URL
        let job: DownloadJob?
        let collisions: [URL]
        let signatures: [String]
    }

    var service: FairPlayService { FairPlayHub.shared.service }
    var records: DecryptRecordStore { .shared }

    func navigate(_ route: PackageRoute) {
        var next = NavigationPath()
        next.append(route)
        routes = [route]
        path = next
        navigationRevision = UUID()
    }

    func push(_ route: PackageRoute) {
        routes.append(route)
        path.append(route)
        navigationRevision = UUID()
    }

    func showLibrary() {
        clearPath()
        navigationRevision = UUID()
    }

    /// Resets the package stack without bumping `navigationRevision` (used when leaving Pro Mode).
    func clearPath() {
        routes.removeAll()
        if !path.isEmpty { path = NavigationPath() }
    }

    func notePresented(_ route: PackageRoute) {
        guard path.count > 0 else { return }
        if routes.count == path.count {
            routes[routes.count - 1] = route
        } else if routes.count < path.count {
            routes.append(route)
        }
    }

    var previousRoute: PackageRoute? {
        routes.dropLast().last
    }

    func markFilesChanged() {
        records.invalidateFileCaches()
        currentOutputCache.removeAll(keepingCapacity: true)
        fileSizeCache.removeAll(keepingCapacity: true)
        rebuildRecordIndices()
        fileRevision = UUID()
        cachedFileRevision = fileRevision
        cachedRecordRevision = records.cacheRevision
    }

    func source(for record: DecryptRecord, manager: DownloadManager) -> URL? {
        source(for: record, job: job(for: record, manager: manager), manager: manager)
    }

    func source(for record: DecryptRecord, job: DownloadJob?, manager: DownloadManager) -> URL? {
        if let job, let url = manager.fileURL(job) { return url }
        return records.sourceURL(for: record)
    }

    func job(for record: DecryptRecord, manager: DownloadManager) -> DownloadJob? {
        if let id = record.sourceJobID { return manager.jobs.first { $0.id == id } }
        let matches = manager.jobs.filter { job in
            guard let url = manager.fileURL(job), url.lastPathComponent == record.sourceName else { return false }
            let size = job.app.size > 0 ? Int(job.app.size) : cachedFileSize(of: url)
            return size == record.sourceBytes
        }
        return matches.count == 1 ? matches.first : nil
    }

    func attempts(url: URL, jobID: UUID? = nil, knownSize: Int? = nil) -> [DecryptRecord] {
        ensureLookupCacheCurrent()
        let byJob = jobID.flatMap { attemptsByJobID[$0] }
        if attemptsBySourceKey.isEmpty {
            return byJob ?? []
        }
        let size = (knownSize.flatMap { $0 > 0 ? $0 : nil }) ?? cachedFileSize(of: url)
        let bySource = attemptsBySourceKey["\(url.lastPathComponent)|\(size)"]
        switch (byJob, bySource) {
        case (nil, nil): return []
        case (let jobs?, nil): return jobs
        case (nil, let sources?): return sources
        case (let jobs?, let sources?):
            // Preserve `records.records` chronological order without O(R) full scan.
            return (jobs + sources).sorted { $0.startedAt > $1.startedAt }
        }
    }

    /// Encryption state shown for a file in a list row: the live ZIP
    /// detection, unless a decrypt record already proved this exact file
    /// needs no decryption. A record only overrides when it matches the
    /// current file by name and size, so a stale record never labels a
    /// replaced file "未加密".
    func listedEncryptionState(for url: URL, jobID: UUID? = nil) -> EncryptionState? {
        if let record = attempts(url: url, jobID: jobID).first,
           record.state == .plain,
           record.sourceName == url.lastPathComponent,
           record.sourceBytes == cachedFileSize(of: url) {
            return .plain
        }
        return detections[url]?.state
    }

    func iconURL(for url: URL, job: DownloadJob?, manager: DownloadManager) -> URL? {
        if let job { return manager.packageIconURL(job) ?? job.app.iconURL }
        if let icon = localMetadata[url]?.iconURL { return icon }
        return nil
    }

    func iconURL(for record: DecryptRecord, manager: DownloadManager) -> URL? {
        let matchedJob = job(for: record, manager: manager)
        return iconURL(for: record, job: matchedJob, source: nil, manager: manager)
    }

    func iconURL(for record: DecryptRecord, job: DownloadJob?, source: URL?, manager: DownloadManager) -> URL? {
        if let cached = records.iconURL(for: record) { return cached }
        if let job {
            return manager.packageIconURL(job) ?? job.app.iconURL
        }
        if let source = source ?? records.sourceURL(for: record) {
            if let icon = localMetadata[source]?.iconURL { return icon }
        }
        return nil
    }

    func requestStart(url: URL, job: DownloadJob? = nil) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            message = AppText.text("原始 IPA 已不存在，请重新导入。")
            return
        }
        guard !service.isRunning else {
            do {
                let isSameActiveTask = records.records.contains {
                    $0.id == service.activeRecordID
                        && $0.sourceJobID == job?.id
                        && $0.sourceName == url.lastPathComponent
                        && (job != nil || $0.sourceBytes == cachedFileSize(of: url))
                }
                if isSameActiveTask {
                    // 详情页已删：切到解密 tab，在“正在处理”卡片看进度。
                    showLibrary()
                } else { busy = true }
            }
            return
        }
        if detections[url] == nil || detectedIdentities[url] != signature(url) {
            Task { @MainActor in
                await detect(url)
                requestStart(url: url, job: job)
            }
            return
        }
        if detections[url]?.state == .plain {
            message = AppText.text("这份 IPA 未加密，可以直接保存或分享原始文件。")
            return
        }
        let collisions = collisionURLs(source: url)
        if !collisions.isEmpty {
            replacement = StartRequest(url: url, job: job, collisions: collisions, signatures: collisions.map(signature))
            return
        }
        start(url: url, job: job)
    }

    func confirmReplacement(_ request: StartRequest) {
        replacement = nil
        guard !service.isRunning else { busy = true; return }
        let current = collisionURLs(source: request.url)
        guard current.map(signature) == request.signatures else {
            // A file changed while the dialog was open: consent is invalid.
            requestStart(url: request.url, job: request.job)
            return
        }
        start(url: request.url, job: request.job)
    }

    private func start(url: URL, job: DownloadJob?) {
        guard FileManager.default.fileExists(atPath: url.path) else { message = AppText.text("原始 IPA 已不存在，请重新导入。"); return }
        let meta = localMetadata[url]
        let name = job?.app.name ?? meta?.name ?? url.deletingPathExtension().lastPathComponent
        UX.tapLight()
        service.start(source: url, displayName: name, appName: name, jobID: job?.id,
                      origin: job?.asset == nil && job?.sourceURL == nil ? .imported : .manual)
        if let id = service.activeRecordID {
            let fallbackIcon = job.flatMap({ DownloadManagerIcon.url($0) }) ?? meta?.iconURL
            records.update(id: id) { record in
                record.bundleID = job?.app.bundleID ?? meta?.bundleID
                record.version = job?.app.version ?? meta?.version
                record.detection = detections[url]
            }
            Task.detached(priority: .utility) { [url, id, fallbackIcon] in
                let png: Data?
                if let icon = fallbackIcon, icon.isFileURL, let data = try? Data(contentsOf: icon) {
                    png = data
                } else {
                    png = try? PackageIconService.png(from: url)
                }
                guard let png else { return }
                await MainActor.run {
                    DecryptRecordStore.shared.update(id: id) { record in
                        if record.iconName == nil {
                            record.iconName = DecryptRecordStore.shared.storeIcon(png, for: id)
                        }
                    }
                }
            }
            // 详情页已删：手动开始后切到解密 tab，在“正在处理”卡片看进度。
            showLibrary()
        }
    }

    func collisionURLs(source: URL) -> [URL] {
        PackageOutputPolicy.existing(source: source, directory: records.outputDirectory)
    }

    private func signature(_ url: URL) -> String {
        PackageOutputPolicy.identity(url)
    }

    func currentOutput(_ record: DecryptRecord) -> URL? {
        guard let name = record.outputName else { return nil }
        ensureLookupCacheCurrent()
        if let cached = currentOutputCache[record.id] {
            switch cached {
            case .found(let url): return url
            case .missing: return nil
            }
        }
        // Multiple historical attempts can point at one physical output. Only
        // the newest writer's verification belongs to that file.
        guard newestRecordIDByOutputName[name] == record.id else {
            currentOutputCache[record.id] = .missing
            return nil
        }
        guard let url = records.outputURL(for: record) else {
            currentOutputCache[record.id] = .missing
            return nil
        }
        if let identity = record.outputIdentity {
            if !PackageOutputPolicy.matches(identity, url: url) {
                currentOutputCache[record.id] = .missing
                return nil
            }
        }
        currentOutputCache[record.id] = .found(url)
        return url
    }

    func captureOutputIdentity() {
        guard !service.isRunning, let id = service.activeRecordID,
              let record = records.records.first(where: { $0.id == id }), let url = records.outputURL(for: record) else { return }
        let identity = signature(url)
        guard record.outputIdentity != identity else { return }
        records.update(id: id) { $0.outputIdentity = identity }
    }

    func adoptLegacyOutputIdentities() {
        var names = Set<String>()
        for record in records.records {
            guard let name = record.outputName else { continue }
            let newest = names.insert(name).inserted
            guard record.outputIdentity == nil else { continue }
            let identity = newest ? records.outputURL(for: record).map(signature) : nil
            records.update(id: record.id) { $0.outputIdentity = identity ?? "superseded-or-missing" }
        }
    }

    func protects(_ jobID: UUID) -> Bool {
        service.isRunning && records.records.first(where: { $0.id == service.activeRecordID })?.sourceJobID == jobID
    }

    func protects(url: URL, knownSize: Int? = nil) -> Bool {
        guard service.isRunning, let id = service.activeRecordID,
              let record = records.records.first(where: { $0.id == id }) else { return false }
        guard record.sourceName == url.lastPathComponent else { return false }
        let size = (knownSize.flatMap { $0 > 0 ? $0 : nil }) ?? cachedFileSize(of: url)
        return record.sourceBytes == size
    }

    func cancel() {
        guard let id = service.activeRecordID, service.isRunning, cancellation.insert(id).inserted else { return }
        UX.tapLight()
        service.cancel()
    }

    var isCancelling: Bool { service.activeRecordID.map { cancellation.contains($0) } ?? false }
    var canCancel: Bool { service.isRunning && !isCancelling && !["重新打包", "校验产物", "完成"].contains(service.step) }

    func detect(_ url: URL, force: Bool = false) async {
        if let running = detectionTasks[url] {
            await running.value
            if !force { return }
            // The awaited run may already have resolved the state; only
            // re-scan when it still could not conclude.
            if detections[url]?.state != .unknown { return }
        }
        let identity = signature(url)
        // "Unknown" is not a conclusion: a cached unknown is retried like
        // a missing detection, so a file the scan could not read gets
        // another chance from the row, the prefetch, or the detail sheet.
        guard force || detections[url] == nil || detections[url]?.state == .unknown || detectedIdentities[url] != identity else { return }
        detecting.insert(url)
        let task = Task { @MainActor in
            let result = await Task.detached(priority: .utility) { IPAInspector.inspect(url: url) }.value
            detections[url] = result
            detectedIdentities[url] = identity
            detecting.remove(url)
            detectionTasks[url] = nil
        }
        detectionTasks[url] = task
        await task.value
    }

    /// Inspects a batch of uncached IPAs off `@MainActor` and commits all results
    /// in a single `@Published` update instead of `2N` per-file redraws.
    func detectBatch(_ urls: [URL], loadMetadataFor metadataURLs: [URL] = []) async {
        let uniqueURLs = Array(Set(urls))
        let uniqueMetaURLs = Array(Set(metadataURLs))
        guard !uniqueURLs.isEmpty || !uniqueMetaURLs.isEmpty else { return }

        let existingDetections = detections
        let existingIdentities = detectedIdentities
        let existingMeta = localMetadata
        let existingMetaIdentities = metadataIdentities

        let batch = await Task.detached(priority: .utility) { () -> (
            [(URL, IPADetection, String?)],
            [(URL, StandalonePackageMeta, String?)]
        ) in
            var newDetections: [(URL, IPADetection, String?)] = []
            var newMetadata: [(URL, StandalonePackageMeta, String?)] = []

            for url in uniqueMetaURLs {
                if Task.isCancelled { break }
                let id = PackageOutputPolicy.identity(url)
                if existingMeta[url] != nil, existingMetaIdentities[url] == id { continue }
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let inspected = try? PackageService.inspect(url)
                let iconFolder = LocalResources.support.appendingPathComponent("StandaloneIcons", isDirectory: true)
                let key = "\(PackageService.safeName(url.deletingPathExtension().lastPathComponent))-\(bytes).png"
                let iconTarget = iconFolder.appendingPathComponent(key)
                var iconURL: URL? = FileManager.default.fileExists(atPath: iconTarget.path) ? iconTarget : nil
                if iconURL == nil, let png = try? PackageIconService.png(from: url) {
                    try? FileManager.default.createDirectory(at: iconFolder, withIntermediateDirectories: true)
                    if (try? png.write(to: iconTarget, options: .atomic)) != nil {
                        iconURL = iconTarget
                    }
                }
                let rawName = inspected?.name ?? url.deletingPathExtension().lastPathComponent
                let meta = StandalonePackageMeta(
                    name: rawName,
                    version: inspected?.version ?? "",
                    bundleID: inspected?.bundleID ?? "",
                    bytes: bytes,
                    iconURL: iconURL
                )
                newMetadata.append((url, meta, id))
            }

            for url in uniqueURLs {
                if Task.isCancelled { break }
                let id = PackageOutputPolicy.identity(url)
                if existingDetections[url] != nil, existingIdentities[url] == id { continue }
                let result = IPAInspector.inspect(url: url)
                newDetections.append((url, result, id))
            }
            return (newDetections, newMetadata)
        }.value

        guard !Task.isCancelled else { return }
        if !batch.1.isEmpty {
            var nextMeta = localMetadata
            for (url, meta, id) in batch.1 {
                nextMeta[url] = meta
                metadataIdentities[url] = id
            }
            localMetadata = nextMeta
        }
        if !batch.0.isEmpty {
            var nextDetections = detections
            for (url, result, id) in batch.0 {
                nextDetections[url] = result
                detectedIdentities[url] = id
            }
            detections = nextDetections
        }
    }

    func loadMetadata(for url: URL) async {
        if let running = metadataTasks[url] {
            await running.value
            return
        }
        let identity = signature(url)
        guard localMetadata[url] == nil || metadataIdentities[url] != identity else { return }
        let task = Task { @MainActor in
            let meta = await Task.detached(priority: .utility) { () -> StandalonePackageMeta? in
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let inspected = try? PackageService.inspect(url)
                let iconFolder = LocalResources.support.appendingPathComponent("StandaloneIcons", isDirectory: true)
                let key = "\(PackageService.safeName(url.deletingPathExtension().lastPathComponent))-\(bytes).png"
                let iconTarget = iconFolder.appendingPathComponent(key)
                var iconURL: URL? = FileManager.default.fileExists(atPath: iconTarget.path) ? iconTarget : nil
                if iconURL == nil, let png = try? PackageIconService.png(from: url) {
                    try? FileManager.default.createDirectory(at: iconFolder, withIntermediateDirectories: true)
                    if (try? png.write(to: iconTarget, options: .atomic)) != nil {
                        iconURL = iconTarget
                    }
                }
                let rawName = inspected?.name ?? url.deletingPathExtension().lastPathComponent
                return StandalonePackageMeta(
                    name: rawName,
                    version: inspected?.version ?? "",
                    bundleID: inspected?.bundleID ?? "",
                    bytes: bytes,
                    iconURL: iconURL
                )
            }.value
            if let meta {
                localMetadata[url] = meta
                metadataIdentities[url] = identity
            }
            metadataTasks[url] = nil
        }
        metadataTasks[url] = task
        await task.value
    }
}

/// Existing icon cache location, no archive read on the main thread.
private enum DownloadManagerIcon {
    static func url(_ job: DownloadJob) -> URL? {
        let url = PackageIconService.cacheURL(job.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

enum DecryptOutcomeStyle: Equatable {
    case running, success, plain, partial, failed, cancelled, interrupted
    init(_ record: DecryptRecord) {
        if record.state == .running { self = .running }
        else if record.state == .cancelled { self = .cancelled }
        else if record.state == .interrupted { self = .interrupted }
        else if record.state == .plain { self = .plain }
        else if record.verification == .partial || record.failure?.kind == .partial { self = .partial }
        else if record.state == .finished && record.verification == .clean { self = .success }
        else { self = .failed }
    }
    var title: String {
        switch self {
        case .running: return AppText.text("正在解密")
        case .success: return AppText.text("解密完成")
        case .plain: return AppText.text("无需解密")
        case .partial: return AppText.text("部分成功")
        case .failed: return AppText.text("解密未完成")
        case .cancelled: return AppText.text("已取消")
        case .interrupted: return AppText.text("任务被中断")
        }
    }
    var symbol: String {
        switch self {
        case .running: return "lock.open"
        case .success: return "checkmark.circle.fill"
        case .plain: return "info.circle"
        case .partial, .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        case .interrupted: return "bolt.horizontal.circle"
        }
    }
    var color: Color {
        switch self {
        case .success: return .green
        case .partial, .interrupted: return .orange
        case .failed: return .red
        case .running: return UX.tint
        default: return .secondary
        }
    }
}
