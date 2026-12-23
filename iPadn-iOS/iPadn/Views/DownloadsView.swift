import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DownloadsView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var downloadPrep: DownloadPrepState
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var term = ""
    @State private var headerAway = false
    @State private var showingImportPicker = false
    @State private var share: SharedFile?
    @State private var presentedShareURL: URL?
    @State private var swipingDelete: Set<UUID> = []
    /// The LiveContainer setup tip, once read, stays closed.
    @AppStorage("liveContainerTipDismissed") private var liveContainerTipDismissed = false
    private struct PackageInspectTarget: Identifiable {
        let id = UUID()
        let file: URL
        let job: DownloadJob?
    }
    @State private var inspectingPackage: PackageInspectTarget?
    @State private var browsingContents: PackageInspectTarget?
    private struct RepackageTarget: Identifiable {
        let id = UUID()
        let file: URL
        let name: String
        let iconURL: URL?
    }
    @State private var repackaging: RepackageTarget?
    @State private var actionBusy = false
    @State private var viewingStoreApp: StoreApp?
    @State private var pendingStoreApp: StoreApp?
    @ObservedObject private var decryptRecords = DecryptRecordStore.shared
    @ObservedObject private var packages = FairPlayPresentation.shared

    private var hasAnyDownloads: Bool { !manager.jobs.isEmpty }
    private var filteredJobs: [DownloadJob] {
        manager.jobs.filter { !swipingDelete.contains($0.id) && (term.isEmpty || $0.app.name.localizedCaseInsensitiveContains(term) || $0.app.bundleID.localizedCaseInsensitiveContains(term) || $0.app.version.localizedCaseInsensitiveContains(term)) }
    }
    private var completedJobsTaskID: Int {
        var hasher = Hasher()
        for job in manager.jobs where job.status == .completed {
            hasher.combine(job.id)
        }
        return hasher.finalize()
    }
    /// The newest finished download of each app with a newer store version.
    private var updateTargets: [UUID: StoreApp] {
        // "New version alerts" off: no hints here either.
        guard store.settings.updateNotifications else { return [:] }
        var targets: [UUID: StoreApp] = [:]
        var seen = Set<String>()
        for job in manager.jobs where job.status == .completed {
            guard let key = job.updateKey, seen.insert(key).inserted, let latest = store.availableUpdates[key] else { continue }
            targets[job.id] = latest
        }
        return targets
    }
    var body: some View {
        // Filter once per render; rows and headers read this copy.
        let visible = filteredJobs
        let updates = updateTargets
        downloadList(visible: visible, updates: updates)
        .task(id: completedJobsTaskID) {
            await manager.loadPackageIcons()
            // The rows show each finished file's encryption state, so detect
            // them here too: the detail page used to be the only trigger,
            // which left every row blank on first entry.
            await packages.detectBatch(manager.jobs.filter { $0.status == .completed }.compactMap { manager.fileURL($0) })
            // A first scan can fail transiently and cache `.unknown`, and this
            // task only runs once per completed-job set, so give files that
            // are still unknown one more pass before leaving them blank.
            for job in manager.jobs where job.status == .completed {
                if let file = manager.fileURL(job), packages.detections[file]?.state == .unknown {
                    await packages.detect(file, force: true)
                }
            }
            if store.settings.updateNotifications { await store.checkForUpdates() }
            // Automatic starts are coordinated by RootView, including while
            // this tab is not visible. Existing products are never replaced.
        }
        .refreshable {
            // Background installed-list re-query (item 110).
            Task { await store.refreshInstalledApps() }
            await store.checkForUpdates(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnRefreshActivePage)) { _ in
            guard store.tabs.id == .downloads else { return }
            Task { await store.checkForUpdates(force: true) }
        }
        .onAppear { store.refreshInstalledAppsIfStale() }
        .dismissKeyboardOnOutsideTap()
        .toolPage().rootTabBar("下载", headerScrolledAway: headerAway)
        .background {
            PackageDocumentPicker(isPresented: $showingImportPicker) { result in
                switch result {
                case .success(let urls):
                    importPicked(urls)
                case .failure(let error):
                    store.errorMessage = error.localizedDescription
                }
            }.frame(width: 0, height: 0)
        }
        .sheet(item: $share, onDismiss: {
            if let url = presentedShareURL {
                presentedShareURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
        }) { file in
            ShareSheet(items: [file.url])
                .compatibleFormSheetSizing()
                .onAppear { presentedShareURL = file.url }
        }
        .sheet(item: $browsingContents) { target in
            NavigationStack {
                PackageContentsView(file: target.file)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { browsingContents = nil }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .compatibleFormSheetSizing()
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $inspectingPackage, onDismiss: {
            if let storeApp = pendingStoreApp {
                pendingStoreApp = nil
                viewingStoreApp = storeApp
            }
        }) { target in
            NavigationStack {
                PackageInfoView(file: target.file, job: target.job, onViewStoreApp: target.job.flatMap { job in
                    storeDetailApp(for: job, update: updateTargets[job.id]).map { detailTarget in
                        { pendingStoreApp = detailTarget; inspectingPackage = nil }
                    }
                })
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { inspectingPackage = nil }
                        }
                    }
            }
            .presentationDetents([.fraction(0.75), .large])
            .compatibleFormSheetSizing()
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $repackaging) { target in
            NavigationStack {
                PackageRepackagerView(sourceURL: target.file, displayName: target.name, iconURL: target.iconURL)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { repackaging = nil }
                        }
                    }
            }
            .presentationDetents([.large])
            .compatibleFormSheetSizing()
            .presentationDragIndicator(.visible)
        }
        .compatibleNavigationDestination(item: $viewingStoreApp) { app in
            AppDetailView(app: app)
        }
        .overlay { if actionBusy { HStack { ProgressView(); Text("正在处理…").font(.subheadline) }.padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20)).allowsHitTesting(false) } }
    }
    /// Row-header count: how many items, then how many have updates.
    private func headerSummary(totalCount: Int, updates: [UUID: StoreApp]) -> String {
        var text = AppText.text("\(totalCount) 个项目")
        if !updates.isEmpty { text += AppText.text(" · \(updates.count) 个可更新") }
        return text
    }

    private enum UnifiedDownloadEntry: Identifiable {
        case job(DownloadJob)

        var id: String {
            switch self {
            case .job(let job): return "job:" + job.id.uuidString
            }
        }

        var sortDate: Date {
            switch self {
            case .job(let job): return job.createdAt
            }
        }

        var isActiveTransfer: Bool {
            switch self {
            case .job(let job): return job.status != .completed && job.status != .failed
            }
        }
    }
    private func taskContent(_ job: DownloadJob) -> some View {
        DownloadJobCard(jobID: job.id, fallback: job, primaryAction: { primary($0) }, updatingAction: { downloadUpdate($0) })
    }
    private func packageRecord(_ job: DownloadJob) -> DecryptRecord? {
        guard let url = manager.fileURL(job) else { return decryptRecords.record(for: job.id) }
        let knownSize = job.app.size > 0 ? Int(job.app.size) : nil
        return packages.attempts(url: url, jobID: job.id, knownSize: knownSize).first
    }
    private func startDecrypt(_ job: DownloadJob) {
        guard job.status == .completed, let url = manager.fileURL(job) else { return }
        // start 里调 showLibrary，经 navigationRevision 自动切到解密
        // tab，在“正在处理”卡片看进度。
        packages.requestStart(url: url, job: job)
    }
    /// Import entry (item 101): on the section-header row, the nav
    /// bar stays empty like the other pages. White circle with a
    /// medium-gray plus (item 112), matching the segmented bar's
    /// selected capsule.
    private var importButton: some View {
        Button { showingImportPicker = true } label: {
            Image(systemName: "plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary.opacity(0.62))
                .frame(width: 28, height: 28)
                .background(Color(.secondarySystemGroupedBackground), in: Circle())
                .shadow(color: Color.black.opacity(0.08), radius: 2, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // One digit character's width left of the trailing edge.
        .padding(.trailing, ("0" as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .footnote)]).width)
        .disabled(actionBusy)
        .accessibilityLabel("导入 IPA")
        .accessibilityIdentifier("downloads.add")
    }
    private func shareAction(_ job: DownloadJob) -> [RevealAction] {
        guard job.status == .completed, manager.fileURL(job) != nil else { return [] }
        return [RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
            if let file = manager.exportURL(job) { share = SharedFile(url: file) }
        }]
    }
    private func downloadUpdate(_ job: DownloadJob) {
        UX.feedback()
        perform { try await store.downloadUpdate(of: job); term = "" }
    }
    private func downloadAllUpdates() {
        let jobs = manager.jobs.filter { updateTargets[$0.id] != nil }
        UX.feedback()
        perform { try await store.downloadAllUpdates(of: jobs); term = "" }
    }
    @ViewBuilder private func downloadList(visible: [DownloadJob], updates: [UUID: StoreApp]) -> some View {
            let entries: [UnifiedDownloadEntry] = {
                var activeItems: [UnifiedDownloadEntry] = []
                var settledItems: [UnifiedDownloadEntry] = []
                for job in visible {
                    let entry = UnifiedDownloadEntry.job(job)
                    if entry.isActiveTransfer { activeItems.append(entry) }
                    else { settledItems.append(entry) }
                }
                activeItems.sort { $0.sortDate > $1.sortDate }
                settledItems.sort { $0.sortDate > $1.sortDate }
                return activeItems + settledItems
            }()
            let firstCompletedEntryID = entries.first(where: { !$0.isActiveTransfer })?.id
            List {
                Section {
                    PageHeader(title: "下载")
                        .onScrolledUnderBar { headerAway = $0 }
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 16))
                    if hasAnyDownloads {
                        SearchInput(text: $term, placeholder: "搜索名称、版本或 Bundle ID", capsule: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                if let error = manager.storageError { Section { InlineIssue(message: error) } }
                if InstallLog.insideLiveContainer && !liveContainerTipDismissed {
                    Section {
                        LiveContainerTip { withAnimation { liveContainerTipDismissed = true } }
                    }
                }
                if let autoInstall = manager.autoInstalling {
                    Section {
                        HStack(spacing: 12) {
                            Group {
                                if autoInstall.hasProgress || !autoInstall.canCancel {
                                    ProgressView(value: autoInstall.fraction)
                                        .progressViewStyle(.circular)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                }
                            }
                            .tint(UX.tint)
                            .frame(width: 24, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(autoInstall.hasProgress || !autoInstall.canCancel
                                     ? AppText.text("正在自动安装 \(autoInstall.name)（\(Int((autoInstall.fraction * 100).rounded()))%）")
                                     : AppText.text("正在准备自动安装 \(autoInstall.name)"))
                                    .font(.subheadline.weight(.medium))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                Text(autoInstall.stage == .installing || !autoInstall.canCancel
                                     ? AppText.text("已进入系统安装阶段，无法取消")
                                     : autoInstall.stage == .uploading
                                     ? AppText.text("正在传输安装包，可随时取消")
                                     : AppText.text("正在连接本机安装服务，可随时取消"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            if autoInstall.canCancel {
                                Button("取消") {
                                    UX.feedback()
                                    _ = manager.cancelAutoInstall(autoInstall.id)
                                }
                                .buttonStyle(CapsuleButtonStyle())
                                .accessibilityIdentifier("downloads.auto-install.cancel")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            if manager.waitingForWiFi, manager.jobs.contains(where: { [.queued, .pausing].contains($0.status) }) {
                Section { WiFiWaitRow() }
            }
                if let warning = manager.discoveryWarning { Section { InlineIssue(message: warning) } }
                if let warning = manager.saveWarning { Section { InlineIssue(message: warning) } }
                if entries.isEmpty {
                    Section {
                        if !hasAnyDownloads {
                            EmptyState(title: "暂无已下载项目", symbol: "tray.and.arrow.down")
                        } else {
                            EmptyState(title: "没有匹配任务", message: "试试换个关键词，或清除搜索条件。", symbol: "magnifyingglass", actionTitle: "显示全部", action: { term = "" })
                        }
                    } header: {
                        HStack(alignment: .center) {
                            Text(headerSummary(totalCount: 0, updates: updates)).monospacedDigit().padding(.leading, 8)
                            Spacer()
                            importButton
                        }
                        .cardAlignedHeader()
                    }
                } else {
                    Section {
                        ForEach(entries) { entry in
                            switch entry {
                            case .job(let job):
                                taskContent(job)
                                    .accessibilityElement(children: .contain)
                                    .accessibilityIdentifier("download.task." + job.app.id + "." + job.status.rawValue)
                                    // Swipe for Delete (full swipe) and, with a file, Share: the row keeps its room for the version.
                                    .revealActions(id: "download." + job.id.uuidString,
                                                   enabled: !actionBusy && job.status != .processing && job.status != .pausing,
                                                   restored: false,
                                                   contentVerticalPadding: 6,
                                                   [.delete(fills: true) { swipeDelete(job.id) }] + shareAction(job))
                                    .contextMenu {
                                        if let latest = updates[job.id] {
                                            Button("下载新版本 \(latest.version)", systemImage: "arrow.down.circle") { downloadUpdate(job) }
                                        }
                                        if let detailTarget = storeDetailApp(for: job, update: updates[job.id]) {
                                            Button("查看应用详情", systemImage: "arrow.up.right.square") {
                                                viewingStoreApp = detailTarget
                                            }
                                        }
                                        if job.status == .completed && job.updateKey != nil {
                                            if store.keepsVersion(job) {
                                                Button("恢复更新提醒", systemImage: "bell") { store.keepVersion(false, of: job); UX.feedback() }
                                            } else {
                                                Button("保留此版本", systemImage: "pin") {
                                                    store.keepVersion(true, of: job); UX.feedback()
                                                    store.infoMessage = AppText.text("已保留此版本，不再提醒更新")
                                                }
                                            }
                                        }
                                        if job.status == .completed, job.rawFormat == nil, let file = manager.fileURL(job) {
                                            Button("安装包信息", systemImage: "doc.text.magnifyingglass") {
                                                inspectingPackage = PackageInspectTarget(file: file, job: job)
                                            }
                                            Button("浏览安装包内容", systemImage: "folder") {
                                                browsingContents = PackageInspectTarget(file: file, job: job)
                                            }
                                            // Repackaging only works on unencrypted
                                            // packages: unknown/encrypted stay hidden.
                                            if packages.listedEncryptionState(for: file, jobID: job.id) == .plain {
                                                Button("裁剪与定制 IPA", systemImage: "scissors") {
                                                    repackaging = RepackageTarget(
                                                        file: file,
                                                        name: job.app.name,
                                                        iconURL: packages.iconURL(for: file, job: job, manager: manager)
                                                    )
                                                }
                                                .accessibilityIdentifier("downloads.repackage")
                                            }
                                        }
                                        if job.status == .completed, job.rawFormat == nil, let file = manager.fileURL(job), packages.listedEncryptionState(for: file, jobID: job.id) != .plain {
                                            if let record = packageRecord(job) {
                                                let style = DecryptOutcomeStyle(record)
                                                // 详情页已删：进行中与有部分产物的记录不再提供查看入口，只留解密动作。
                                                if style != .running && !(style == .partial && packages.currentOutput(record) != nil) {
                                                    if packages.currentOutput(record) != nil {
                                                        Button("重新解密", systemImage: "lock.open") { startDecrypt(job) }
                                                    } else {
                                                        Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                                                    }
                                                }
                                            } else {
                                                Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                                            }
                                        }
                                        if let file = manager.fileURL(job) {
                                            Button("导出文件", systemImage: "square.and.arrow.up") { share = SharedFile(url: manager.exportURL(job) ?? file) }
                                            // Item 123: no bound account in the IPA itself,
                                            // no install menu item — it cannot be installed.
                                            if job.canInstallOnCurrentDevice,
                                               PackageService.boundAccount(of: file) != nil {
                                                Button("安装", systemImage: "square.and.arrow.down") { store.requestInstall(job: job, isUpdate: false) }
                                            }
                                            if job.status == .completed && job.rawFormat == nil {
                                                SideloadHandoffContextMenu(fileURL: file)
                                            }
                                        }
                                        if job.status != .processing && job.status != .pausing {
                                            // Immediate, no confirmation (item 96);
                                            // record and files go together.
                                            Button("删除文件", systemImage: "trash", role: .destructive) { deleteJob(job.id) }
                                        }
                                    }
                            }
                        }
                    } header: {
                        HStack(alignment: .center) {
                            Text(headerSummary(totalCount: entries.count, updates: updates)).monospacedDigit().padding(.leading, 8)
                            Spacer()
                            // One update has its own button on the row.
                            if updates.count > 1 {
                                Button("全部更新") { downloadAllUpdates() }
                                    .font(.body.weight(.semibold)).textCase(nil).buttonStyle(.borderless)
                                    .disabled(actionBusy)
                                    .accessibilityIdentifier("downloads.update-all")
                            }
                            importButton
                        }
                        .cardAlignedHeader()
                    }
                }
            }
    }


    private func storeDetailApp(for job: DownloadJob, update: StoreApp?) -> StoreApp? {
        if let update { return update }
        let trimmedID = job.app.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return job.app
    }
    private func importPicked(_ files: [URL]) {
        guard !files.isEmpty else { return }
        perform {
            var imported = 0
            var failures: [String] = []
            for url in files {
                do { try await manager.importFile(url); imported += 1 }
                catch { failures.append(AppText.text("\(url.lastPathComponent)：\(error.localizedDescription)")) }
                // The picker hands over a private copy; don't leave a second copy of a large IPA behind.
                DocumentImportReader.cleanupImportedCopyIfTemporary(url)
            }
            if imported > 0 { term = "" }
            if !failures.isEmpty { store.errorMessage = failures.joined(separator: "\n") }
        }
    }
    private func primary(_ job: DownloadJob) {
        #if DEBUG
        if LocalResources.isPreview, ProcessInfo.processInfo.arguments.contains("--completion-preview"), job.status == .running {
            manager.completePreviewDownload(job.id)
            return
        }
        #endif
        switch job.status {
        case .running, .queued: manager.pause(job.id)
        case .paused: manager.resume(job.id)
        case .failed:
            if job.asset != nil {
                perform { try await store.refreshDownload(job) }
            } else {
                manager.resume(job.id)
            }
        case .completed:
            if job.rawFormat != nil, let file = manager.exportURL(job) {
                share = SharedFile(url: file)
            } else {
                if case .update = store.installedButtonState(for: job) {
                    store.requestInstall(job: job, isUpdate: true)
                } else {
                    store.requestInstall(job: job, isUpdate: false)
                }
            }
        default: break
        }
    }
    private func swipeDelete(_ id: UUID) {
        guard !actionBusy, !swipingDelete.contains(id) else { return }
        guard !packages.protects(id) else {
            store.infoMessage = AppText.text("任务处理完成后才能删除")
            return
        }
        withAnimation(UX.motion(reduceMotion)) { _ = swipingDelete.insert(id) }
        Task { @MainActor in
            defer { _ = withAnimation(UX.motion(reduceMotion)) { swipingDelete.remove(id) } }
            do {
                try await SAPSigner.$userInitiated.withValue(true) {
                    try await store.removeDownloadsBatchImmediately(jobIDs: [id])
                }
                UX.success()
                store.infoMessage = AppText.text("已删除下载任务")
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
    /// Long-press 删除文件 (items 95/96): immediate, no confirmation;
    /// the job record and its files go together, exactly like swipe
    /// delete, with the same success notice and haptic.
    private func deleteJob(_ id: UUID) {
        guard !packages.protects(id) else {
            store.infoMessage = AppText.text("任务处理完成后才能删除")
            return
        }
        perform {
            try await store.removeDownloadsBatchImmediately(jobIDs: [id])
            UX.success()
            store.infoMessage = AppText.text("已删除下载任务")
        }
    }
    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !actionBusy else { return }; actionBusy = true
        Task {
            defer { actionBusy = false }
            do { try await SAPSigner.$userInitiated.withValue(true) { try await operation() } }
            catch is CancellationError { }
            catch AppleLoginError.verificationRequired { store.requestVerification { perform(operation) } }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}

struct DownloadTaskRow: View {
    @EnvironmentObject private var manager: DownloadManager
    let snapshot: DownloadJob
    @ObservedObject var progress: DownloadProgressState
    private var job: DownloadJob { progress.applying(to: snapshot) }
    /// The store's newer version of this app, when there is one.
    var update: StoreApp? = nil
    /// Installed-state button for a finished package (item 109).
    var installedState: ToolStore.InstalledButtonState? = nil
    /// Item 123: the IPA itself carries a bound account. Without one
    /// it cannot be installed: light 安装 capsule, like 已安装.
    var installable = true
    /// Kept at this version: no update reminders.
    var kept = false
    var decrypted = false
    var encryptionState: EncryptionState? = nil
    var detecting = false
    var primary: () -> Void
    var updating: () -> Void = {}
    private final class StatusTracker {
        var seen: DownloadStatus?
    }
    /// The status seen last, kept in a reference box so `.onAppear` never triggers a redundant SwiftUI body pass during scroll.
    @State private var statusTracker = StatusTracker()
    /// Just finished: the ring closes into a check before Install appears.
    @State private var celebrating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var displayedApp: StoreApp {
        job.displayApp(packageIcon: manager.packageIconURL(job))
    }
    /// Kept-version pin leading the version line (item 108): always
    /// shown so rows align, gray normally, green once the version
    /// is kept. Replaces the old platform glyph and the separate
    /// "已保留此版本" line under the card.
    private var keptPinIcon: some View {
        Image(systemName: "pin.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(kept ? Color.green : Color.secondary)
            .frame(minWidth: 16)
            .accessibilityLabel(kept ? "已保留此版本，不再提醒更新" : "未保留此版本")
            .accessibilityIdentifier("download.kept." + job.app.id)
    }
    private var appHeading: some View {
        let displayedApp = self.displayedApp
        let versionText = job.conciseVersionLabel
        let sizeText = displayedApp.size > 0 ? displayedApp.size.byteLabel : ""
        return HStack(alignment: .center, spacing: 12) {
            AppIcon(url: displayedApp.iconURL, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(AppShortName.of(displayedApp.name)).font(.body.weight(.medium)).lineLimit(2)
                HStack(spacing: 6) {
                    keptPinIcon
                    if !versionText.isEmpty || !sizeText.isEmpty {
                        // Keep file size visible when version labels are long or screens are narrow.
                        HStack(spacing: 4) {
                            if !versionText.isEmpty {
                                Text(verbatim: versionText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(0)
                            }
                            if !versionText.isEmpty && !sizeText.isEmpty {
                                Text(verbatim: "·")
                                    .layoutPriority(1)
                            }
                            if !sizeText.isEmpty {
                                Text(verbatim: sizeText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.8 : 1.0)
                                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                                    .layoutPriority(2)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("download.size." + job.app.id)
                    }
                }
                statusLine
                    .id(controlKey)
                    .transition(.statusSwap(reduceMotion: reduceMotion))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var activeAutoInstall: DownloadManager.AutoInstallProgress? {
        guard let current = manager.autoInstalling, current.id == job.id else { return nil }
        return current
    }
    /// Identity of the status line and trailing control: a change swaps them
    /// with the sequential transition below instead of a cross-fade.
    private var controlKey: String {
        "\(job.status.rawValue)-\(activeAutoInstall != nil)"
    }
    @ViewBuilder private var statusLine: some View {
        if let install = activeAutoInstall {
            let pct = Int((install.fraction * 100).rounded())
            Text(install.hasProgress ? "\(AppText.text("正在安装")) \(pct)%" : AppText.text("正在安装"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            statusLineContent
        }
    }
    @ViewBuilder private var statusLineContent: some View {
        switch job.status {
        case .running:
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let metric = manager.metrics(for: job.id)
                let now = ProcessInfo.processInfo.systemUptime
                let speed = metric?.rate(at: now) ?? 0
                Text([progressText, speed > 0 ? "\(Int64(min(speed, Double(Int64.max / 2))).byteLabel)/s" : "",
                      etaText(metric?.remaining(expected: job.expected, at: now))]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
        case .paused, .pausing:
            Text([job.status.title, progressText].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        case .processing:
            Text(manager.processingDetail[job.id] ?? job.status.title)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
        case .completed:
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 3) {
                    completedStatusItems
                }
            } else {
                HStack(spacing: 8) {
                    completedStatusItems
                }
            }
        default:
            TaskStatusPill(status: job.status)
        }
    }
    @ViewBuilder private var completedStatusItems: some View {
        switch encryptionState {
        case .encrypted:
            HStack(spacing: 3) {
                Image(systemName: "lock.fill").imageScale(.small).accessibilityHidden(true)
                Text("已加密")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
            if decrypted {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill").imageScale(.small).accessibilityHidden(true)
                    Text("已有解密产物")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .combine)
            }
        case .plain:
            HStack(spacing: 3) {
                Image(systemName: "lock.open.fill").imageScale(.small).accessibilityHidden(true)
                Text("未加密")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.green)
            .accessibilityElement(children: .combine)
        default:
            if detecting {
                Text(AppText.text("正在检查…"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                EmptyView()
            }
        }
    }
    private var progressText: String {
        job.expected > 0 ? "\(job.downloaded.byteLabel) / \(job.expected.byteLabel)" : job.downloaded > 0 ? job.downloaded.byteLabel : ""
    }
    private func etaText(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return "" }
        return seconds < 60 ? AppText.text("剩余 \(max(1, Int(seconds))) 秒")
            : seconds < 3600 ? AppText.text("剩余 \(Int(ceil(seconds / 60))) 分钟")
            : AppText.text("剩余 \(Int(ceil(min(seconds / 3600, 999)))) 小时")
    }
    private var trailingPhase: AppStoreActionPhase? {
        if let install = activeAutoInstall {
            return install.hasProgress ? .downloading(install.fraction) : .processing
        }
        switch job.status {
        case .running:
            return job.expected > 0 ? .downloading(job.progress) : .loading
        case .queued:
            return .loading
        case .pausing:
            return .loading
        case .processing:
            return .processing
        case .paused:
            return .capsule(title: "继续", enabled: true)
        case .failed:
            return .capsule(title: "重试", enabled: true)
        case .completed where celebrating:
            return .completedCheck
        case .completed:
            guard job.canInstallOnCurrentDevice else { return nil }
            guard installable else {
                return .capsule(title: "安装", enabled: false)
            }
            switch installedState {
            case .update:
                return .capsule(title: "更新", enabled: true)
            case .installed:
                return .capsule(title: "已安装", enabled: false, muted: true)
            case .install, .get, nil:
                return .capsule(title: "安装", enabled: true)
            }
        }
    }
    private var trailingAccessibilityLabel: String {
        if let install = activeAutoInstall {
            return install.canCancel ? AppText.text("取消") : AppText.text("正在安装")
        }
        switch job.status {
        case .running: return AppText.text("暂停")
        case .queued: return AppText.text("等待下载，点按暂停")
        case .pausing: return job.status.title
        case .processing: return AppText.text("正在处理")
        case .paused: return AppText.text("继续")
        case .failed: return AppText.text("重试")
        case .completed where celebrating: return AppText.text("下载完成")
        case .completed:
            switch installedState {
            case .update: return AppText.text("更新")
            case .installed: return AppText.text("已安装")
            case .install, .get, nil: return AppText.text("安装")
            }
        }
    }
    private var trailingAccessibilityValue: String? {
        if let install = activeAutoInstall, install.hasProgress {
            return "\(Int((install.fraction * 100).rounded()))%"
        }
        return job.status == .running && job.expected > 0 ? "\(Int(job.progress * 100))%" : nil
    }
    private func handleTrailingTap() {
        if let install = activeAutoInstall {
            if install.canCancel {
                UX.feedback()
                _ = manager.cancelAutoInstall(job.id)
            }
            return
        }
        switch job.status {
        case .pausing, .processing:
            break
        case .completed where celebrating:
            break
        case .running, .queued, .paused, .failed, .completed:
            primary()
        }
    }
    private var showsTrailingControl: Bool {
        trailingPhase != nil
    }
    @ViewBuilder private var trailingControls: some View {
        if showsTrailingControl, let phase = trailingPhase {
            let install = activeAutoInstall
            AppStoreActionButton(
                phase: phase,
                alignment: .center,
                insideNavigationLink: false,
                showsStopSquare: install?.canCancel ?? false,
                ringSymbol: install == nil ? "pause.fill" : "",
                usesSpinningProcessingRing: true,
                accessibilityLabelText: trailingAccessibilityLabel,
                accessibilityValueText: trailingAccessibilityValue,
                action: handleTrailingTap
            )
            .accessibilityIdentifier(
                install == nil && job.status == .completed && !celebrating && job.canInstallOnCurrentDevice
                    ? "download.install." + job.app.id
                    : "download.action." + job.app.id
            )
            .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? nil : 74, minHeight: 44, alignment: .center)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    appHeading
                    trailingControls
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    appHeading
                    trailingControls
                }
            }
            if let install = activeAutoInstall, install.hasProgress {
                ProgressView(value: install.fraction).tint(UX.tint)
                    .transition(.opacity)
                    .accessibilityLabel("安装进度").accessibilityValue("\(Int((install.fraction * 100).rounded()))%")
            } else if [.running, .pausing, .paused].contains(job.status), job.expected > 0 {
                ProgressView(value: job.progress).tint(job.status == .running ? UX.tint : .secondary)
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: job.progress)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: job.status == .running)
                    .transition(.opacity)
                    .accessibilityLabel("下载进度").accessibilityValue("\(Int(job.progress * 100))%")
            }
            if job.status == .completed, let update {
                // Its own button: the heading above is already one.
                Button(action: updating) {
                    Label("有新版本 \(update.version)，点按下载", systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(UX.tint).lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(RevealRowButtonStyle())
                .transition(.opacity)
                .accessibilityLabel("下载新版本 \(update.version)")
                .accessibilityIdentifier("download.update." + job.app.id)
            }
            if let error = job.error {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(error).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption).foregroundStyle(.red)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 4)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: controlKey)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: celebrating)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.error)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.expected > 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: update?.version)
        .onAppear { statusTracker.seen = job.status }
        .compatibleOnChange(of: job.status) { status in
            let before = statusTracker.seen
            statusTracker.seen = status
            if status != .completed { celebrating = false }
            // Finished while on screen: give tactile confirmation and celebrate briefly.
            guard status == .completed, before == .running || before == .processing else { return }
            UX.success()
            guard !reduceMotion else { return }
            celebrating = true
        }
        .task(id: celebrating) {
            guard celebrating else { return }
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            celebrating = false
        }
    }
}

/// Reads the platforms a downloaded IPA declares (UIDeviceFamily and
/// CFBundleSupportedPlatforms) off the main thread.
private struct PackagePlatformRow: View {
    let file: URL
    @State private var summary: String?
    var body: some View {
        LabeledContent("适用设备", value: summary ?? "…")
            .accessibilityIdentifier("download.package-platform")
            .task(id: file) {
                let url = file
                summary = await Task.detached(priority: .utility) {
                    (try? PackageService.platformSummary(url)) ?? AppText.text("未知")
                }.value
            }
    }
}

/// Size rows of a task's details. Running and paused tasks read the live
/// byte counter, which the stored task only catches up with on save.
private struct TaskSizeRows: View {
    let job: DownloadJob
    @ObservedObject var progress: DownloadProgressState
    var body: some View {
        let current = progress.applying(to: job)
        let total = current.expected > 0 ? current.expected : current.app.size
        if current.status == .completed {
            if total > 0 { LabeledContent("大小", value: total.byteLabel) }
        } else {
            let pct = total > 0 ? Int((Double(current.downloaded) / Double(total) * 100).rounded(.down)) : 0
            LabeledContent("已下载", value: total > 0 && current.downloaded > 0
                           ? AppText.text("\(current.downloaded.byteLabel)（\(pct)%）")
                           : current.downloaded.byteLabel)
                .accessibilityIdentifier("download.detail.downloaded")
            if total > 0 { LabeledContent("大小", value: total.byteLabel) }
        }
    }
}

/// The download list card, shared with PackageInfo (item 126) so the
/// card above 概览 is the same component reading live state by job id:
/// install button, encryption/decrypted state and bound account stay
/// in sync with the list row.
struct DownloadJobCard: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var downloadPrep: DownloadPrepState
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject private var decryptRecords = DecryptRecordStore.shared
    @ObservedObject private var packages = FairPlayPresentation.shared
    let jobID: UUID
    var fallback: DownloadJob? = nil
    var primaryAction: ((DownloadJob) -> Void)? = nil
    var updatingAction: ((DownloadJob) -> Void)? = nil

    private var job: DownloadJob? { manager.jobs.first { $0.id == jobID } ?? fallback }

    /// Same rule as the Downloads header: newest finished download of
    /// each app with a newer store version.
    private func update(for job: DownloadJob) -> StoreApp? {
        guard store.settings.updateNotifications, job.status == .completed, let key = job.updateKey else { return nil }
        var seen = Set<String>()
        for other in manager.jobs where other.status == .completed {
            guard let otherKey = other.updateKey, seen.insert(otherKey).inserted else { continue }
            if other.id == job.id { return store.availableUpdates[key] }
        }
        return nil
    }

    private func packageRecord(_ job: DownloadJob) -> DecryptRecord? {
        guard let url = manager.fileURL(job) else { return decryptRecords.record(for: job.id) }
        return packages.attempts(url: url, jobID: job.id).first
    }

    var body: some View {
        if let job {
            let hasDecrypted = job.status == .completed
                && job.rawFormat == nil
                && packageRecord(job).map { DecryptOutcomeStyle($0) == .success && packages.currentOutput($0) != nil } == true
            let fileURL = manager.fileURL(job)
            let encryptionState = fileURL.flatMap { packages.listedEncryptionState(for: $0, jobID: job.id) }
            let detecting = fileURL.map { packages.detecting.contains($0) } ?? false
            DownloadTaskRow(
                snapshot: job,
                progress: manager.progress(for: job.id),
                update: update(for: job),
                installedState: job.status == .completed ? store.installedButtonState(for: job) : nil,
                installable: fileURL.map { PackageService.boundAccount(of: $0) != nil } ?? false,
                kept: store.keepsVersion(job),
                decrypted: hasDecrypted,
                encryptionState: encryptionState,
                detecting: detecting,
                primary: { primary(job) },
                updating: { updating(job) }
            )
            .task(id: manager.fileURL(job)) {
                guard job.status == .completed, let file = manager.fileURL(job), encryptionState == nil || encryptionState == .unknown else { return }
                await packages.detect(file, force: encryptionState == .unknown)
                for _ in 0..<3 {
                    guard !Task.isCancelled, packages.detections[file]?.state == .unknown else { return }
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, packages.detections[file]?.state == .unknown else { return }
                    await packages.detect(file, force: true)
                }
            }
        }
    }

    private func primary(_ job: DownloadJob) {
        if let primaryAction { primaryAction(job); return }
        guard job.status == .completed else { return }
        if case .update = store.installedButtonState(for: job) {
            store.requestInstall(job: job, isUpdate: true)
        } else {
            store.requestInstall(job: job, isUpdate: false)
        }
    }

    private func updating(_ job: DownloadJob) {
        if let updatingAction { updatingAction(job); return }
        UX.feedback()
        Task { try? await store.downloadUpdate(of: job) }
    }
}
