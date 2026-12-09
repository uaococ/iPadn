import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DownloadsView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var filter: DownloadFilter = .all
    @State private var term = ""
    @State private var headerAway = false
    @State private var showingActions = false
    @State private var addLink = false
    @State private var link = ""
    @State private var share: SharedFile?
    @State private var presentedShareURL: URL?
    private enum SelectionItem: Hashable {
        case job(UUID)
    }

    @State private var pendingDeleteJobs: Set<UUID> = []
    @State private var swipingDelete: Set<UUID> = []
    @State private var confirmingDelete = false
    @State private var installing: DownloadJob?
    /// The LiveContainer setup tip, once read, stays closed.
    @AppStorage("liveContainerTipDismissed") private var liveContainerTipDismissed = false
    @State private var inspecting: DownloadJob?
    private struct PackageInspectTarget: Identifiable {
        let id = UUID()
        let file: URL
        let job: DownloadJob?
    }
    @State private var inspectingPackage: PackageInspectTarget?
    @State private var editing = false
    @State private var selection = Set<SelectionItem>()
    @State private var actionBusy = false
    @ObservedObject private var decryptRecords = DecryptRecordStore.shared
    @ObservedObject private var packages = FairPlayPresentation.shared
    @State private var pendingPackage: PackageRoute?
    @State private var pendingStart: UUID?
    @State private var pendingLibrary = false
    @State private var pendingAddLink = false
    @State private var pendingActionError: String?
    private var hasAnyDownloads: Bool { !manager.jobs.isEmpty }
    private var pendingDeleteCount: Int { pendingDeleteJobs.count }
    private var filteredJobs: [DownloadJob] {
        manager.jobs.filter { !swipingDelete.contains($0.id) && filter.includes($0.status) && (term.isEmpty || $0.app.name.localizedCaseInsensitiveContains(term) || $0.app.bundleID.localizedCaseInsensitiveContains(term) || $0.app.version.localizedCaseInsensitiveContains(term)) }
    }
    private var selectableItems: [SelectionItem] {
        var items: [SelectionItem] = filteredJobs.compactMap { job in
            let blocked = packages.protects(job.id) || job.status == .processing || job.status == .pausing
            return blocked ? nil : .job(job.id)
        }
        return items
    }
    private var selectionPruneKey: [String] {
        var keys = filteredJobs.map { "\($0.id.uuidString):\($0.status.rawValue)" }
        return keys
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
        .task(id: manager.jobs.filter { $0.status == .completed }.map { $0.id.uuidString }.joined()) {
            await manager.loadPackageIcons()
            // The rows show each finished file's encryption state, so detect
            // them here too: the detail page used to be the only trigger,
            // which left every row blank on first entry.
            for job in manager.jobs where job.status == .completed {
                if let file = manager.fileURL(job) {
                    await packages.detect(file)
                }
            }
            if store.settings.updateNotifications { await store.checkForUpdates() }
            // Automatic starts are coordinated by RootView, including while
            // this tab is not visible. Existing products are never replaced.
        }
        .refreshable {
            await store.checkForUpdates(force: true)
        }
        .animation(UX.motion(reduceMotion), value: manager.jobs.map(\.id))
        .toolPage().rootTabBar("下载", headerScrolledAway: headerAway)
        .toolbar {
            ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
                Button { showingActions = true } label: { Image(systemName: "plus") }
                    .disabled(actionBusy || editing).accessibilityLabel("添加下载").accessibilityIdentifier("downloads.add")
                if hasAnyDownloads {
                    Menu {
                        // Buttons rather than a Picker: each menu item keeps its
                        // own accessibility identifier, which a Picker does not
                        // reliably carry through to the menu.
                        ForEach(DownloadFilter.allCases) { item in
                            Button {
                                filter = item
                            } label: {
                                Label(item.title, systemImage: item.symbol)
                            }
                            .accessibilityIdentifier("download.filter." + item.id)
                            .accessibilityAddTraits(filter == item ? .isSelected : [])
                        }
                    } label: {
                        Image(systemName: filter.symbol)
                    }.accessibilityLabel(AppText.text("筛选下载任务，当前\(filter.title)")).accessibilityIdentifier("download.filter.menu")
                }
                Button(editing ? "完成" : "编辑") {
                    withAnimation(UX.motion(reduceMotion)) {
                        editing.toggle()
                        if !editing { selection.removeAll() }
                    }
                    UX.feedback()
                }
                .disabled(!hasAnyDownloads)
                .accessibilityIdentifier("downloads.edit")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if editing {
                HStack(spacing: 16) {
                    let items = Set(selectableItems)
                    let all = !items.isEmpty && items.isSubset(of: selection)
                    Button(all ? "取消全选" : "全选") {
                        if all { selection.subtract(items) } else { selection.formUnion(items) }
                        UX.feedback()
                    }
                    .disabled(items.isEmpty)
                    .accessibilityIdentifier("downloads.select-all")
                    Text("已选 \(selection.count) 项")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("删除所选", systemImage: "trash", role: .destructive) { askDelete(selection) }
                        .fontWeight(.semibold)
                        .disabled(selection.isEmpty)
                        .accessibilityIdentifier("downloads.delete-selected")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(.regularMaterial)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .compatibleOnChange(of: filter) { _ in
            guard !selection.isEmpty else { return }
            selection.formIntersection(Set(selectableItems))
        }
        .compatibleOnChange(of: term) { _ in
            guard !selection.isEmpty else { return }
            selection.formIntersection(Set(selectableItems))
        }
        .compatibleOnChange(of: selectionPruneKey) { _ in
            if !selection.isEmpty {
                selection.formIntersection(Set(selectableItems))
            }
            if editing && !hasAnyDownloads {
                editing = false
            }
        }
        .sheet(isPresented: $showingActions, onDismiss: flushPackageNavigation) {
            AddDownloadSheet(
                hasActiveJobs: manager.jobs.contains { [.running, .queued, .paused].contains($0.status) },
                canPause: manager.jobs.contains { [.running, .queued].contains($0.status) },
                canResume: manager.jobs.contains { $0.status == .paused },
                onImport: { urls in
                    showingActions = false
                    importPicked(urls)
                },
                onPackages: {
                    pendingLibrary = true
                    showingActions = false
                },
                onLink: {
                    pendingAddLink = true
                    showingActions = false
                },
                onPauseAll: {
                    showingActions = false
                    manager.pauseAll()
                    store.infoMessage = AppText.text("已暂停下载")
                },
                onResumeAll: {
                    showingActions = false
                    manager.resumeAll()
                },
                onError: {
                    pendingActionError = $0
                    showingActions = false
                }
            )
        }
        .sheet(item: $share, onDismiss: {
            if let url = presentedShareURL {
                presentedShareURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
        }) { file in
            ShareSheet(items: [file.url])
                .onAppear { presentedShareURL = file.url }
        }
        .sheet(item: $inspecting, onDismiss: flushPackageNavigation) { item in
            NavigationStack {
                if let job = manager.jobs.first(where: { $0.id == item.id }) {
                    Form {
                        Section { AppRow(app: packageDisplayApp(job)); TaskStatusPill(status: job.status) }
                        Section("任务信息") {
                            LabeledContent("客户端") {
                                HStack(spacing: 6) {
                                    PlatformGlyph(platform: job.platformLabel, size: 14)
                                    Text(verbatim: PlatformGlyph.displayName(for: job.platformLabel))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            LabeledContent("添加时间", value: job.createdAt.formatted(date: .abbreviated, time: .shortened))
                            TaskSizeRows(job: job, progress: manager.progress(for: job.id))
                            if let marketing = job.resolvedMarketingVersion {
                                LabeledContent("商店版本", value: marketing)
                            }
                            let packageShort = job.app.version.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !packageShort.isEmpty && packageShort != AppVersion.unknown {
                                LabeledContent("包内版本", value: packageShort)
                            }
                            if let build = job.resolvedBundleVersion {
                                LabeledContent("构建号", value: build)
                            }
                            if let versionID = job.resolvedExternalVersionID {
                                LabeledContent("商店版本 ID", value: versionID)
                            }
                            if let account = job.account { LabeledContent("Apple 账号", value: account) }
                        }
                        if let error = job.error { Section("未完成原因") { Text(error).font(.subheadline) } }
                        if job.status == .completed {
                            if let file = manager.fileURL(job) {
                                if job.rawFormat == nil {
                                    Section {
                                        PackagePlatformRow(file: file)
                                        PackageBuildInfoRows(file: file)
                                        NavigationLink { PackageInfoView(file: file, job: job) } label: {
                                            Label("安装包信息", systemImage: "info.circle")
                                        }
                                        .accessibilityIdentifier("download.package-info")
                                        NavigationLink { PackageContentsView(file: file) } label: {
                                            Label("浏览安装包内容", systemImage: "folder")
                                        }
                                        .accessibilityIdentifier("download.package-contents")
                                    }
                                }
                                Section { ShareLink(item: file) { Label("导出文件", systemImage: "square.and.arrow.up") } }
                                decryptSection(job: job, file: file)
                            }
                        }
                    }.toolPage().navigationTitle("任务详情").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { inspecting = nil } } }
                }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .alert("通过链接下载", isPresented: $addLink) {
            TextField("https://…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("加入下载") {
                do {
                    guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw ToolError.message(AppText.text("链接无效")) }
                    try manager.enqueueURL(url); link = ""; filter = .all; term = ""; store.infoMessage = AppText.text("已开始下载")
                } catch { store.errorMessage = error.localizedDescription }
            }
            Button("取消", role: .cancel) { }
        } message: { Text("输入 IPA 安装包的下载链接。") }
        .actionConfirmation(isPresented: $confirmingDelete, title: "删除 \(pendingDeleteCount) 项任务？", message: "已下载的安装包也会一并删除。", confirmTitle: "删除任务与文件") {
            let jobIDs = pendingDeleteJobs.filter { !packages.protects($0) }
            pendingDeleteJobs.removeAll()
            withAnimation(UX.motion(reduceMotion)) {
                selection.removeAll()
                editing = false
            }
            perform {
                try await store.removeDownloadsBatchImmediately(jobIDs: jobIDs)
            }
        }
        .sheet(item: $inspectingPackage) { target in
            NavigationStack {
                PackageInfoView(file: target.file, job: target.job)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { inspectingPackage = nil }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $installing) { job in
            PackageInstallationView(job: job).sheetNotice().environmentObject(store).environmentObject(manager)
        }
        .overlay { if actionBusy { HStack { ProgressView(); Text("正在处理…").font(.subheadline) }.padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20)).allowsHitTesting(false) } }
    }
    /// Row-header count: the active filter, then how many have updates.
    private func headerSummary(totalCount: Int, updates: [UUID: StoreApp]) -> String {
        var text = filter == .all ? AppText.text("\(totalCount) 个项目") : AppText.text("\(filter.title) · \(totalCount)")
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
    private func taskContent(_ job: DownloadJob, update: StoreApp?, editing: Bool = false) -> some View {
        let hasDecrypted = job.status == .completed
            && job.rawFormat == nil
            && packageRecord(job).map { DecryptOutcomeStyle($0) == .success && packages.currentOutput($0) != nil } == true
        let encryptionState = manager.fileURL(job).flatMap { packages.listedEncryptionState(for: $0, jobID: job.id) }
        return DownloadTaskRow(
            snapshot: job,
            progress: manager.progress(for: job.id),
            update: update,
            kept: store.keepsVersion(job),
            decrypted: hasDecrypted,
            encryptionState: encryptionState,
            editing: editing,
            inspecting: { inspecting = job },
            primary: { primary(job) },
            updating: { downloadUpdate(job) }
        )
    }
    private func packageRecord(_ job: DownloadJob) -> DecryptRecord? {
        guard let url = manager.fileURL(job) else { return decryptRecords.record(for: job.id) }
        return packages.attempts(url: url, jobID: job.id).first
    }
    /// All cross-tab requests wait for the actual sheet onDismiss callback.
    private func openPackage(_ route: PackageRoute, start: UUID? = nil) {
        pendingPackage = route
        pendingStart = start
        if inspecting != nil { inspecting = nil }
        else if showingActions { showingActions = false }
        else { flushPackageNavigation() }
    }
    private func flushPackageNavigation() {
        guard !showingActions, inspecting == nil else { return }
        if let error = pendingActionError {
            pendingActionError = nil
            store.errorMessage = error
        }
        if pendingAddLink {
            pendingAddLink = false
            addLink = true
            return
        }
        if pendingLibrary { pendingLibrary = false; packages.showLibrary() }
        guard let route = pendingPackage else { return }
        let start = pendingStart
        pendingPackage = nil; pendingStart = nil
        packages.navigate(route)
        if let id = start, let job = manager.jobs.first(where: { $0.id == id }), let url = manager.fileURL(job) {
            packages.requestStart(url: url, job: job)
        }
    }
    private func startDecrypt(_ job: DownloadJob) {
        guard job.status == .completed, manager.fileURL(job) != nil else { return }
        openPackage(.source(job.id), start: job.id)
    }
    @ViewBuilder private func decryptSection(job: DownloadJob, file: URL) -> some View {
        let record = packageRecord(job)
        Section("解密") {
            LabeledContent(
                "原始 IPA",
                value: packages.detecting.contains(file)
                    ? AppText.text("正在检查…")
                    : PackageStage.detection(packages.detections[file] ?? record?.detection)
            )
            .task(id: file) { await packages.detect(file) }
            if let record {
                let style = DecryptOutcomeStyle(record)
                LabeledContent("最近处理", value: style.title)
                if style == .running {
                    Button("查看解密进度", systemImage: "circle.dotted") { openPackage(.record(record.id)) }
                } else if style == .success && packages.currentOutput(record) != nil {
                    Button("查看解密结果", systemImage: "lock.open") { openPackage(.record(record.id)) }
                } else if style == .partial && packages.currentOutput(record) != nil {
                    Button("查看部分成功产物", systemImage: "exclamationmark.triangle") { openPackage(.record(record.id)) }
                } else {
                    Button("查看处理记录", systemImage: "clock") { openPackage(.record(record.id)) }
                    if packages.listedEncryptionState(for: file, jobID: job.id) != .plain {
                        Button("重新解密", systemImage: "lock.open") { startDecrypt(job) }
                            .accessibilityIdentifier("download.details.decrypt")
                    }
                }
            } else if packages.listedEncryptionState(for: file, jobID: job.id) != .plain {
                Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                    .accessibilityIdentifier("download.details.decrypt")
            }
            Button("查看原始 IPA", systemImage: "shippingbox") { openPackage(.source(job.id)) }
        }
    }
    private func shareAction(_ job: DownloadJob) -> [RevealAction] {
        guard job.status == .completed, manager.fileURL(job) != nil else { return [] }
        return [RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
            if let file = manager.exportURL(job) { share = SharedFile(url: file) }
        }]
    }
    private func downloadUpdate(_ job: DownloadJob) {
        UX.feedback()
        perform { try await store.downloadUpdate(of: job); filter = .all; term = "" }
    }
    private func downloadAllUpdates() {
        let jobs = manager.jobs.filter { updateTargets[$0.id] != nil }
        UX.feedback()
        perform { try await store.downloadAllUpdates(of: jobs); filter = .all; term = "" }
    }
    @ViewBuilder private func selectableRow<Content: View, Active: View>(
        _ item: SelectionItem,
        disabled: Bool,
        identifier: String,
        accessibilityName: String,
        @ViewBuilder content: () -> Content,
        @ViewBuilder active: () -> Active
    ) -> some View {
        if editing {
            let selected = selection.contains(item)
            Button {
                if !selection.insert(item).inserted { selection.remove(item) }
                UX.feedback()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .compatibleSymbolReplacement()
                    content()
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityLabel(selected ? AppText.text("取消选择 \(accessibilityName)") : AppText.text("选择 \(accessibilityName)"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(identifier)
        } else {
            active()
        }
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
            List {
                Section {
                    PageHeader(title: "已下载项目")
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
                        EmptyState(title: !hasAnyDownloads ? "暂无下载任务" : "没有匹配任务", message: !hasAnyDownloads ? "在搜索中获取应用，或点按右上角的 + 导入安装包。" : "试试其他筛选条件。", symbol: !hasAnyDownloads ? "tray.and.arrow.down" : "line.3.horizontal.decrease.circle", actionTitle: !hasAnyDownloads ? "搜索应用" : "显示全部", action: {
                            if !hasAnyDownloads { store.selectTab(.search) } else { term = ""; filter = .all }
                        })
                    }
                } else {
                    Section {
                        ForEach(entries) { entry in
                            switch entry {
                            case .job(let job):
                                let displayName = job.app.name.isEmpty ? job.app.bundleID : job.app.name
                                let blocked = packages.protects(job.id) || job.status == .processing || job.status == .pausing
                                selectableRow(
                                    .job(job.id),
                                    disabled: blocked,
                                    identifier: "download.select." + job.id.uuidString,
                                    accessibilityName: displayName,
                                    content: { taskContent(job, update: updates[job.id], editing: true) }
                                ) {
                                    taskContent(job, update: updates[job.id], editing: false)
                                    .accessibilityElement(children: .contain)
                                    .accessibilityIdentifier("download.task." + job.app.id + "." + job.status.rawValue)
                                    // Swipe for Delete (full swipe) and, with a file, Share: the row keeps its room for the version.
                                    .revealActions(id: "download." + job.id.uuidString,
                                                   enabled: !actionBusy && job.status != .processing && job.status != .pausing,
                                                   restored: manager.recentlyRestoredIDs.contains(job.id),
                                                   [.delete(fills: true) { swipeDelete(job.id) }] + shareAction(job))
                                    .contextMenu {
                                        if let latest = updates[job.id] {
                                            Button("下载新版本 \(latest.version)", systemImage: "arrow.down.circle") { downloadUpdate(job) }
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
                                        Button("任务详情", systemImage: "info.circle") { inspecting = job }
                                        if job.status == .completed, job.rawFormat == nil, let file = manager.fileURL(job) {
                                            Button("安装包信息", systemImage: "doc.text.magnifyingglass") {
                                                inspectingPackage = PackageInspectTarget(file: file, job: job)
                                            }
                                        }
                                        if job.status == .completed, job.rawFormat == nil, let file = manager.fileURL(job), packages.listedEncryptionState(for: file, jobID: job.id) != .plain {
                                            if let record = packageRecord(job) {
                                                let style = DecryptOutcomeStyle(record)
                                                if style == .running {
                                                    Button("查看解密进度", systemImage: "circle.dotted") { openPackage(.record(record.id)) }
                                                } else if style == .success && packages.currentOutput(record) != nil {
                                                    Button("查看解密结果", systemImage: "lock.open") { openPackage(.record(record.id)) }
                                                } else if style == .partial && packages.currentOutput(record) != nil {
                                                    Button("查看部分成功产物", systemImage: "exclamationmark.triangle") { openPackage(.record(record.id)) }
                                                } else {
                                                    Button("重新解密", systemImage: "lock.open") { startDecrypt(job) }
                                                }
                                            } else {
                                                Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                                            }
                                        }
                                        if let file = manager.fileURL(job) {
                                            Button("导出文件", systemImage: "square.and.arrow.up") { share = SharedFile(url: manager.exportURL(job) ?? file) }
                                            if job.canInstallOnCurrentDevice {
                                                Button("安装", systemImage: "square.and.arrow.down") { installing = job }
                                            }
                                            Button("复制本机链接", systemImage: "link") {
                                                perform {
                                                    let url = try await store.installation.localURL(file: file)
                                                    UIPasteboard.general.string = url.absoluteString
                                                    store.infoMessage = AppText.text("已复制链接")
                                                }
                                            }
                                        }
                                        if job.status != .processing && job.status != .pausing {
                                            Button("删除任务及文件", systemImage: "trash", role: .destructive) { askDelete([.job(job.id)]) }
                                        }
                                    }
                                }
                            }
                        }
                    } header: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(headerSummary(totalCount: entries.count, updates: updates))
                            Spacer()
                            // One update has its own button on the row.
                            if !editing && updates.count > 1 {
                                Button("全部更新") { downloadAllUpdates() }
                                    .font(.body.weight(.semibold)).textCase(nil).buttonStyle(.borderless)
                                    .disabled(actionBusy)
                                    .accessibilityIdentifier("downloads.update-all")
                            }
                        }
                    }
                }
            }
    }


    private func importPicked(_ files: [URL]) {
        guard !files.isEmpty else { return }
        perform {
            var imported = 0
            var failures: [String] = []
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            for url in files {
                do { try await manager.importFile(url); imported += 1 }
                catch { failures.append(AppText.text("\(url.lastPathComponent)：\(error.localizedDescription)")) }
                // The picker hands over a private copy; don't leave a second copy of a large IPA behind.
                if url.resolvingSymlinksInPath().path.hasPrefix(temporary) { try? FileManager.default.removeItem(at: url) }
            }
            if imported > 0 { filter = .all; term = ""; store.infoMessage = AppText.text("已导入 \(imported) 个安装包") }
            if !failures.isEmpty { store.errorMessage = failures.joined(separator: "\n") }
        }
    }
    private func packageDisplayApp(_ job: DownloadJob) -> StoreApp {
        var app = job.displayApp(packageIcon: manager.packageIconURL(job))
        app.version = job.userFacingVersion
        return app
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
            let isRetryableOfficialMacPkg = job.rawFormat == "pkg" && UInt64(job.app.id) != nil && store.apple.active != nil
            if job.asset != nil || isRetryableOfficialMacPkg {
                perform { try await store.refreshDownload(job) }
            } else {
                manager.resume(job.id)
            }
        case .completed:
            if job.rawFormat != nil, let file = manager.exportURL(job) {
                share = SharedFile(url: file)
            } else { installing = job }
        default: break
        }
    }
    private func swipeDelete(_ id: UUID) {
        guard !actionBusy, !swipingDelete.contains(id), !packages.protects(id) else { return }
        withAnimation(UX.motion(reduceMotion)) { _ = swipingDelete.insert(id) }
        Task { @MainActor in
            defer { _ = withAnimation(UX.motion(reduceMotion)) { swipingDelete.remove(id) } }
            do {
                try await SAPSigner.$userInitiated.withValue(true) {
                    try await store.removeDownloadWithUndo(id)
                }
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
    private func askDelete(_ items: Set<SelectionItem>) {
        var requestedJobIDs = Set<UUID>()
        for item in items {
            switch item {
            case .job(let id): requestedJobIDs.insert(id)
            }
        }
        pendingDeleteJobs = Set(
            manager.jobs.filter {
                requestedJobIDs.contains($0.id)
                    && !packages.protects($0.id)
                    && $0.status != .processing
                    && $0.status != .pausing
            }.map(\.id)
        )
        if pendingDeleteCount == 0 { store.infoMessage = AppText.text("任务处理完成后才能删除") }
        else { confirmingDelete = true }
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
    /// Kept at this version: no update reminders.
    var kept = false
    var decrypted = false
    var encryptionState: EncryptionState? = nil
    var editing = false
    var inspecting: () -> Void
    var primary: () -> Void
    var updating: () -> Void = {}
    /// The status seen last, so finishing in front of the user can be shown.
    @State private var seenStatus: DownloadStatus?
    /// Just finished: the ring closes into a check before Install appears.
    @State private var celebrating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var displayedApp: StoreApp {
        job.displayApp(packageIcon: manager.packageIconURL(job))
    }
    private var platformSymbol: String {
        switch job.platformLabel {
        case "tvOS": return "appletv"
        case "iPad": return "ipad"
        case "Mac": return "macbook"
        case "iOS": return "iphone"
        default: return "shippingbox"
        }
    }
    /// Platform shown as its device glyph, like the App Store's compatibility icons.
    private var platformIcon: some View {
        Image(systemName: platformSymbol)
            .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            .frame(minWidth: 16)
            .accessibilityLabel(job.platformLabel)
            .accessibilityIdentifier("download.platform." + job.platformLabel)
    }
    private var appHeading: some View {
        let displayedApp = self.displayedApp
        let versionText = job.conciseVersionLabel
        let sizeText = displayedApp.size > 0 ? displayedApp.size.byteLabel : ""
        return HStack(alignment: .center, spacing: 12) {
            AppIcon(url: displayedApp.iconURL, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(displayedApp.name).font(.body.weight(.medium)).lineLimit(2)
                HStack(spacing: 6) {
                    platformIcon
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
                        .font(.subheadline.monospacedDigit())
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
        .contentShape(Rectangle())
    }
    /// Identity of the status line and trailing control: a change swaps them
    /// with the sequential transition below instead of a cross-fade.
    private var controlKey: String {
        "\(job.status.rawValue)-\(manager.cancelling.contains(job.id))"
    }
    @ViewBuilder private var statusLine: some View {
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
            Text(manager.cancelling.contains(job.id) ? AppText.text("正在取消…") : manager.processingDetail[job.id] ?? job.status.title)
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
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.green)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
        default:
            EmptyView()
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
        switch job.status {
        case .running:
            return job.expected > 0 ? .downloading(job.progress) : .loading
        case .queued:
            return .loading
        case .processing where manager.cancelling.contains(job.id):
            return .processing
        case .processing where job.protectedMacPackage == true:
            return .capsule(title: "取消", filled: false, enabled: true)
        case .pausing:
            return .loading
        case .processing:
            return .processing
        case .paused:
            return .capsule(title: "继续", filled: false, enabled: true)
        case .failed:
            return .capsule(title: "重试", filled: false, enabled: true)
        case .completed where celebrating:
            return .completedCheck
        case .completed:
            return job.canInstallOnCurrentDevice ? .capsule(title: "安装", filled: true, enabled: true) : nil
        }
    }
    private var trailingAccessibilityLabel: String {
        switch job.status {
        case .running: return AppText.text("暂停")
        case .queued: return AppText.text("等待下载，点按暂停")
        case .processing where manager.cancelling.contains(job.id): return AppText.text("正在取消")
        case .processing where job.protectedMacPackage == true: return AppText.text("取消处理")
        case .pausing: return job.status.title
        case .processing: return AppText.text("正在处理")
        case .paused: return AppText.text("继续")
        case .failed: return AppText.text("重试")
        case .completed where celebrating: return AppText.text("下载完成")
        case .completed: return AppText.text("安装")
        }
    }
    private var trailingAccessibilityValue: String? {
        job.status == .running && job.expected > 0 ? "\(Int(job.progress * 100))%" : nil
    }
    private func handleTrailingTap() {
        switch job.status {
        case .processing where manager.cancelling.contains(job.id):
            break
        case .processing where job.protectedMacPackage == true:
            manager.cancelProcessing(job.id)
        case .pausing, .processing:
            break
        case .completed where celebrating:
            break
        case .running, .queued, .paused, .failed, .completed:
            primary()
        }
    }
    private var showsTrailingControl: Bool {
        !editing && trailingPhase != nil
    }
    @ViewBuilder private var trailingControls: some View {
        if showsTrailingControl, let phase = trailingPhase {
            AppStoreActionButton(
                phase: phase,
                alignment: .center,
                insideNavigationLink: false,
                showsStopSquare: false,
                ringSymbol: "pause.fill",
                usesSpinningProcessingRing: true,
                accessibilityLabelText: trailingAccessibilityLabel,
                accessibilityValueText: trailingAccessibilityValue,
                action: handleTrailingTap
            )
            .accessibilityIdentifier(
                job.status == .completed && !celebrating && job.canInstallOnCurrentDevice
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
                    Button(action: inspecting) { appHeading }.buttonStyle(RevealRowButtonStyle())
                    trailingControls
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    Button(action: inspecting) { appHeading }.buttonStyle(RevealRowButtonStyle())
                    trailingControls
                }
            }
            if [.running, .pausing, .paused].contains(job.status), job.expected > 0 {
                ProgressView(value: job.progress).tint(job.status == .running ? UX.tint : .secondary)
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: job.progress)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: job.status == .running)
                    .transition(.opacity)
                    .accessibilityLabel("下载进度").accessibilityValue("\(Int(job.progress * 100))%")
            }
            if job.status == .completed && kept {
                Label("已保留此版本，不提醒更新", systemImage: "pin.fill")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityIdentifier("download.kept." + job.app.id)
            } else if job.status == .completed, let update {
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
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: controlKey)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: celebrating)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.error)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.expected > 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: update?.version)
        .onAppear { seenStatus = job.status }
        .compatibleOnChange(of: job.status) { status in
            let before = seenStatus
            seenStatus = status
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

/// "Add download" menu. It owns the document picker itself: a picker presented
/// from the dismissing menu sheet is dropped by SwiftUI, which is why importing
/// and decrypt-import used to do nothing.
private struct AddDownloadSheet: View {
    let hasActiveJobs: Bool
    let canPause: Bool
    let canResume: Bool
    let onImport: ([URL]) -> Void
    let onPackages: () -> Void
    let onLink: () -> Void
    let onPauseAll: () -> Void
    let onResumeAll: () -> Void
    let onError: (String) -> Void

    @State private var picker: PickerKind?

    private enum PickerKind: String, Identifiable {
        case ipa, decrypt
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("添加下载").font(.title3.weight(.semibold)).padding(.bottom, 6)
                Button { picker = .ipa } label: {
                    Label("导入 IPA", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("downloads.import")
                Button(action: onLink) {
                    Label("通过链接下载", systemImage: "link")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
            Button(action: onPackages) {
                Label("管理与解密 IPA", systemImage: "shippingbox")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("downloads.decrypt-import")
                if hasActiveJobs {
                    Divider()
                    Button("暂停全部", systemImage: "pause.circle", action: onPauseAll)
                        .disabled(!canPause)
                        .frame(minHeight: 44)
                    Button("继续全部", systemImage: "play.circle", action: onResumeAll)
                        .disabled(!canResume)
                        .frame(minHeight: 44)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .compatibleScrollBounce()
        .presentationDetents([.height(hasActiveJobs ? 380 : 260), .large])
        .presentationDragIndicator(.visible)
        .sheet(item: $picker) { kind in
            PackageDocumentPicker { result in
                picker = nil
                switch result {
                case .success(let urls):
                    onImport(urls)
                case .failure(let error):
                    onError(error.localizedDescription)
                }
            }
            .ignoresSafeArea()
        }
    }
}
