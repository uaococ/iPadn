import SwiftUI

struct PackagesView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var ui = FairPlayPresentation.shared
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var records = DecryptRecordStore.shared
    @ObservedObject private var packageRemovals = PackageFileRemovalStore.shared

    @State private var picking = false
    @State private var importing = false
    @State private var term = ""
    @State private var headerAway = false
    @State private var sort = 0
    @State private var standalone: [URL] = []
    @State private var orphanedOutputs: [URL] = []
    @State private var importedIDs: Set<UUID> = []
    @State private var importTotal = 0
    @State private var importProcessed = 0
    @State private var importSucceeded = 0
    @State private var importAllowsAutoOpen = false
    @State private var pendingImport: [URL] = []
    @State private var importIssue: String?
    @State private var presentation: PackageFilePresentation?
    @State private var pendingDelete: PendingDelete?
    @State private var swipingDeleteJobs = Set<UUID>()
    @State private var editing = false
    @State private var selection = Set<SelectionItem>()
    @State private var confirmingBatchDelete = false
    #if canImport(TestFlightKit)
    @ObservedObject private var tfProducts = TFProductIndex.shared
    @ObservedObject private var tfModel = TFHomeModel.shared
    @State private var installingTFItem: TFProductItem?
    #endif

    private enum SelectionItem: Hashable {
        case job(UUID)
        case standalone(URL)
        case output(UUID)
        case orphan(URL)
        #if canImport(TestFlightKit)
        case tf(String)
        #endif
    }

    private enum PendingDelete: Identifiable {
        case originalJob(DownloadJob)
        case standaloneFile(URL)
        case outputRecord(DecryptRecord, URL)
        case unlinkedFile(URL)
        #if canImport(TestFlightKit)
        case tfProduct(TFProductItem)
        #endif

        var id: String {
            switch self {
            case .originalJob(let job): return "job-\(job.id.uuidString)"
            case .standaloneFile(let url): return "file-\(url.path)"
            case .outputRecord(let record, _): return "rec-\(record.id.uuidString)"
            case .unlinkedFile(let url): return "orphan-\(url.path)"
            #if canImport(TestFlightKit)
            case .tfProduct(let item): return "tf-\(item.id)"
            #endif
            }
        }
    }

    private var importFailures: [DownloadJob] {
        manager.jobs.filter { job in importedIDs.contains(job.id) && job.status == .failed }
    }

    private var allOriginals: [DownloadJob] {
        manager.jobs.filter { $0.rawFormat == nil && $0.status == .completed && manager.fileURL($0) != nil }
    }

    private var originals: [DownloadJob] {
        allOriginals.filter {
            matches([$0.app.name, $0.app.version, $0.app.bundleID, $0.localFilename ?? ""])
        }.sorted {
            sort == 1 ? $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending
                : sort == 2 ? $0.app.size > $1.app.size
                : $0.createdAt > $1.createdAt
        }
    }

    private var allOutputs: [DecryptRecord] {
        records.records.filter { ui.currentOutput($0) != nil && $0.state != .plain }
    }

    private var outputs: [DecryptRecord] {
        allOutputs.filter { record in
            #if canImport(TestFlightKit)
            let source = ui.source(for: record, manager: manager)
            let tfItem = source.flatMap { tfProducts.item(forFile: $0) }
            let isTF = record.isTestFlight == true || tfItem != nil || source?.path.contains("/TestFlight/") == true
            var fields = [record.appName, tfItem?.displayName ?? "", record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
            if isTF { fields.append(contentsOf: ["TestFlight", "TF"]) }
            return matches(fields)
            #else
            var fields = [record.appName, record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
            if record.isTestFlight == true { fields.append(contentsOf: ["TestFlight", "TF"]) }
            return matches(fields)
            #endif
        }.sorted {
            sort == 1 ? $0.appName.localizedStandardCompare($1.appName) == .orderedAscending
                : sort == 2 ? ($0.outputBytes ?? 0) > ($1.outputBytes ?? 0)
                : $0.startedAt > $1.startedAt
        }
    }

    private var filteredOrphans: [URL] {
        orphanedOutputs.filter { matches([$0.lastPathComponent]) }
    }

    private var outputCount: Int { allOutputs.count + orphanedOutputs.count }
    private var allEmpty: Bool { outputCount == 0 && !service.isRunning && !importing && importedIDs.isEmpty }
    private var hasVisibleItems: Bool {
        return !(outputs.isEmpty && filteredOrphans.isEmpty)
    }
    private var selectableItems: [SelectionItem] {
        return outputs.compactMap { !service.isRunning ? .output($0.id) : nil }
            + filteredOrphans.compactMap { !service.isRunning ? .orphan($0) : nil }
    }

    var body: some View {
        library
            .toolPage()
            .rootTabBar("解密", headerScrolledAway: headerAway)
            .toolbar { libraryToolbar }
            .packageFilePresenter($presentation)
            #if canImport(TestFlightKit)
            .sheet(item: $installingTFItem) { item in
                PackageInstallationView(
                    job: item.makeInstallJob(),
                    packageFileURL: item.fileURL,
                    packageIconURL: item.iconURL,
                    isTestFlight: true
                )
                .sheetNotice()
                .environmentObject(store)
                .environmentObject(store.downloads)
            }
            #endif
            .sheet(isPresented: $picking, onDismiss: {
                let urls = pendingImport
                pendingImport = []
                if !urls.isEmpty { importFiles(urls) }
            }) {
                PackageDocumentPicker { result in
                    switch result {
                    case .success(let urls): pendingImport = urls
                    case .failure(let error): importIssue = error.localizedDescription
                    }
                    picking = false
                }.ignoresSafeArea()
            }
            .actionConfirmation(
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                title: deleteTitle,
                message: deleteMessage,
                confirmTitle: deleteConfirmTitle
            ) {
                if let item = pendingDelete { executeDelete(item) }
                pendingDelete = nil
            }
            .actionConfirmation(
                isPresented: $confirmingBatchDelete,
                title: "删除 \(selection.count) 个安装包？",
                message: "只删除所选产物和未关联文件，原始 IPA 和处理记录保留。",
                confirmTitle: "删除所选"
            ) {
                executeBatchDelete()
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

                        Text("已选 \(selection.count) 项")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button("删除所选", systemImage: "trash", role: .destructive) {
                            confirmingBatchDelete = true
                        }
                        .fontWeight(.semibold)
                        .disabled(selection.isEmpty)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(.regularMaterial)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .compatibleOnChange(of: term) { _ in
                guard !selection.isEmpty else { return }
                selection.formIntersection(Set(selectableItems))
            }
            .compatibleOnChange(of: sort) { _ in UX.feedback() }
            .task { await refreshFiles() }
            .task(id: completionKey) { await refreshFiles(); finishImports() }
            .task(id: ui.fileRevision) { await refreshFiles() }
            .compatibleOnChange(of: service.phase) { _ in Task { await refreshFiles() } }
            .compatibleOnChange(of: outputRevision) { _ in Task { await refreshFiles() } }
            .compatibleOnChange(of: scenePhase) { phase in if phase == .active { Task { await refreshFiles() } } }
            .refreshable { await refreshFiles() }
    }

    private var completionKey: [String] { manager.jobs.map { "\($0.id):\($0.status.rawValue)" } }
    private var outputRevision: [String] {
        records.records.map { "\($0.id):\($0.state.rawValue):\($0.outputName ?? ""):\($0.outputIdentity ?? "")" }
    }

    private var library: some View {
        List {
            Section {
                PageHeader(title: "已解密项目")
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 16))
                if !allEmpty || !term.isEmpty {
                    SearchInput(text: $term, placeholder: "搜索名称、版本或 Bundle ID", capsule: true)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
            DecryptLiveSummary()
            if importing || !importedIDs.isEmpty { importProgress }
            if let importIssue {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        InlineIssue(message: importIssue)
                        Spacer(minLength: 4)
                        Button {
                            withAnimation(UX.motion(reduceMotion)) {
                                self.importIssue = nil
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭错误提示")
                    }
                }
            }
            if allEmpty && term.isEmpty {
                Section {
                    VStack(spacing: 4) {
                        EmptyState(
                            title: "还没有解密产物",
                            message: "在下载页长按已下载的安装包，选择解密，完成后产物会出现在这里。",
                            symbol: "lock.open",
                            actionTitle: "前往下载"
                        ) { store.selectTab(.downloads) }
                        Button("前往下载") { store.selectTab(.downloads) }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                    }
                    .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.clear)
            } else {
                productSections
            }
        }
    }

    private var importProgress: some View {
        Section {
            HStack(spacing: 10) {
                ProgressView()
                if importTotal > 1 {
                    Text("正在添加安装包（\(min(importProcessed, importTotal))/\(importTotal)）…")
                        .monospacedDigit()
                } else {
                    Text("正在添加安装包…")
                }
            }
            ForEach(importFailures) { job in
                Text(verbatim: job.error ?? AppText.text("安装包未能添加"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ToolbarContentBuilder private var libraryToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
            if editing {
                Button("完成") {
                    withAnimation(UX.motion(reduceMotion)) {
                        editing = false
                        selection.removeAll()
                    }
                }
            } else {
                moreMenu
            }
        }
    }

    private var sortSubtitle: String {
        switch sort {
        case 1: return AppText.text("名称")
        case 2: return AppText.text("大小")
        default: return AppText.text("添加时间")
        }
    }

    private var moreMenu: some View {
        Menu {
            Section {
                Button {
                    withAnimation(UX.motion(reduceMotion)) {
                        editing = true
                        selection.removeAll()
                    }
                    UX.feedback()
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }
                .disabled(allEmpty || !hasVisibleItems)
            }

            Section {
                Button { ui.push(.history) } label: {
                    Label(
                        records.records.isEmpty
                            ? AppText.text("处理记录")
                            : AppText.text("处理记录（\(records.records.count)）"),
                        systemImage: "clock"
                    )
                }
                Button { ui.push(.options) } label: {
                    Label("处理选项", systemImage: "slider.horizontal.3")
                }
                Button { ui.push(.help) } label: {
                    Label("使用说明与兼容性", systemImage: "questionmark.circle")
                }
            }

            Section {
                Menu {
                    Picker("排序", selection: $sort) {
                        Text("添加时间").tag(0)
                        Text("名称").tag(1)
                        Text("大小").tag(2)
                    }
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                    Text(verbatim: sortSubtitle)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多操作")
    }

    private func finishImports() {
        let existingIDs = Set(manager.jobs.map(\.id))
        importedIDs.formIntersection(existingIDs)
        var finished = Set<UUID>()
        var singleCompletedID: UUID?
        for job in manager.jobs {
            guard importedIDs.contains(job.id) else { continue }
            if job.status == .completed {
                importSucceeded += 1
                if !importing && importAllowsAutoOpen && importedIDs.count == 1,
                   store.tabs.id == .packages, ui.path.isEmpty {
                    singleCompletedID = job.id
                }
                finished.insert(job.id)
            } else if job.status == .failed {
                importIssue = (importIssue.map { $0 + "\n" } ?? "") + (job.error ?? AppText.text("安装包未能添加"))
                finished.insert(job.id)
            }
        }
        importedIDs.subtract(finished)
        if let singleCompletedID {
            importAllowsAutoOpen = false
            importTotal = 0
            importProcessed = 0
            importSucceeded = 0
            ui.navigate(.source(singleCompletedID))
            return
        }
        if !importing && importedIDs.isEmpty && importTotal > 0 {
            let total = importTotal
            let succeeded = importSucceeded
            importTotal = 0
            importProcessed = 0
            importSucceeded = 0
            importAllowsAutoOpen = false
            if total > 1 && succeeded > 0 {
                store.infoMessage = AppText.text("已添加 \(succeeded) 个安装包")
            }
        }
    }

    private enum UnifiedOriginalEntry: Identifiable {
        case job(DownloadJob)
        #if canImport(TestFlightKit)
        case tf(TFProductItem)
        #endif

        var id: String {
            switch self {
            case .job(let job): return "job:" + job.id.uuidString
            #if canImport(TestFlightKit)
            case .tf(let item): return "tf:" + item.id
            #endif
            }
        }

        var sortName: String {
            switch self {
            case .job(let job): return job.app.name
            #if canImport(TestFlightKit)
            case .tf(let item): return item.displayName
            #endif
            }
        }

        var sortSize: Int64 {
            switch self {
            case .job(let job): return job.app.size
            #if canImport(TestFlightKit)
            case .tf(let item): return item.fileSize
            #endif
            }
        }

        var sortDate: Date {
            switch self {
            case .job(let job): return job.createdAt
            #if canImport(TestFlightKit)
            case .tf(let item): return item.modifiedAt
            #endif
            }
        }
    }

    private func packageNavRow<Content: View>(route: PackageRoute, @ViewBuilder content: () -> Content) -> some View {
        Button {
            ui.push(route)
        } label: {
            HStack(spacing: 10) {
                content()
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RevealRowButtonStyle())
    }

    @ViewBuilder private func selectableRow<Content: View, Active: View>(
        _ item: SelectionItem,
        disabled: Bool,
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
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(disabled)
        } else {
            active()
        }
    }

    @ViewBuilder private var productSections: some View {
        let currentOutputs = outputs
        let currentOrphans = filteredOrphans
        let partitioned: (verified: [DecryptRecord], review: [DecryptRecord]) = {
            var verified: [DecryptRecord] = []
            var review: [DecryptRecord] = []
            for record in currentOutputs {
                if DecryptOutcomeStyle(record) == .success { verified.append(record) }
                else { review.append(record) }
            }
            return (verified, review)
        }()
        let verified = partitioned.verified
        let review = partitioned.review
        if verified.isEmpty && review.isEmpty && currentOrphans.isEmpty {
            Section {
                if term.isEmpty {
                    EmptyState(
                        title: "还没有解密产物",
                        message: "在下载页长按已下载的安装包，选择解密，完成后产物会出现在这里。",
                        symbol: "lock.open",
                        actionTitle: "前往下载"
                    ) { store.selectTab(.downloads) }
                } else {
                    EmptyState(
                        title: "没有匹配的安装包",
                        message: "试试换个关键词，或清除搜索条件。",
                        symbol: "magnifyingglass",
                        actionTitle: "清除搜索"
                    ) { term = "" }
                }
            }.listRowBackground(Color.clear)
        } else {
            if !verified.isEmpty {
                Section("校验通过") {
                    ForEach(verified) { record in productRow(record) }
                }
            }
            if !review.isEmpty {
                Section("需要检查") {
                    ForEach(review) { record in productRow(record) }
                }
            }
            if !currentOrphans.isEmpty {
                Section {
                    ForEach(currentOrphans, id: \.self) { url in
                        let row = PackageLibraryRow(
                            name: url.deletingPathExtension().lastPathComponent,
                            icon: nil,
                            metadata: AppText.text("缺少处理记录"),
                            status: AppText.text("尚未确认校验结果"),
                            symbol: "questionmark.circle"
                        )
                        selectableRow(.orphan(url), disabled: service.isRunning, content: { row }) {
                            packageNavRow(route: .unlinked(url)) { row }
                                .revealActions(
                                    id: "pkg.orphan." + PackageOutputPolicy.canonicalPath(url),
                                    enabled: !service.isRunning,
                                    restored: packageRemovals.recentlyRestoredPaths.contains(PackageOutputPolicy.canonicalPath(url)),
                                    [
                                        .delete(fills: true) { swipeDeleteUnlinkedFile(url) },
                                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                                            exportFile(url, suggestedName: url.lastPathComponent, kind: .share)
                                        }
                                    ]
                                )
                                .contextMenu {
                                    Button("保存未验证的 IPA…", systemImage: "folder") { exportFile(url, suggestedName: url.lastPathComponent, kind: .save) }
                                    Button("分享未验证的 IPA…", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: url.lastPathComponent, kind: .share) }
                                    Button("删除文件", systemImage: "trash", role: .destructive) { pendingDelete = .unlinkedFile(url) }
                                        .disabled(service.isRunning)
                                }
                        }
                    }
                } header: { Text("未关联文件") } footer: { Text("记录移除后文件仍会保留，不能据此确认过去的解密和校验结果。") }
            }
        }
    }

    private func productRow(_ record: DecryptRecord) -> some View {
        let style = DecryptOutcomeStyle(record)
        let job = ui.job(for: record, manager: manager)
        let source = ui.source(for: record, manager: manager)
        #if canImport(TestFlightKit)
        let tfItem = source.flatMap { tfProducts.item(forFile: $0) }
        let resolvedName = job?.app.name ?? tfItem?.displayName ?? record.appName
        let isTF = record.isTestFlight == true || tfItem != nil || source?.path.contains("/TestFlight/") == true
        let tfVersionLabel = tfItem?.versionBuildLabel ?? ""
        #else
        let resolvedName = job?.app.name ?? record.appName
        let isTF = record.isTestFlight == true
        let tfVersionLabel = ""
        #endif
        let cleanName = PackageStage.displayName(resolvedName)
        let rawVersion = (record.version ?? job?.app.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel = !tfVersionLabel.isEmpty ? tfVersionLabel : (rawVersion.isEmpty ? "" : "v\(rawVersion)")
        let sizeText = record.outputBytes.map { Int64($0).byteLabel } ?? ""
        let metadata = [versionLabel, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        let outputURL = ui.currentOutput(record)
        let suggestedName = [cleanName, record.version].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "_")
            + (record.verification == .clean ? "_decrypted.ipa" : "_PARTIAL.ipa")
        let productPlatform: String? = {
            #if canImport(TestFlightKit)
            if let badge = tfItem?.nonPhonePlatformBadge { return badge }
            #endif
            if let label = job?.platformLabel, label == "tvOS" || label == "iPad" { return label }
            return nil
        }()
        let row = PackageLibraryRow(
            name: cleanName,
            icon: ui.iconURL(for: record, manager: manager),
            metadata: metadata,
            status: style.title,
            symbol: style.symbol,
            color: style.color,
            trailingNote: record.finishedAt?.formatted(date: .omitted, time: .shortened),
            isTestFlight: isTF,
            platform: productPlatform
        )

        return selectableRow(.output(record.id), disabled: service.isRunning, content: { row }) {
            packageNavRow(route: .record(record.id)) { row }
                .revealActions(
                    id: "pkg.out." + record.id.uuidString,
                    enabled: !service.isRunning && outputURL != nil,
                    restored: packageRemovals.recentlyRestoredRecordIDs.contains(record.id),
                    [
                        .delete(fills: true) {
                            if let url = outputURL { swipeDeleteOutput(record: record, url: url) }
                        },
                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                            if let url = outputURL, style == .success {
                                exportFile(url, suggestedName: suggestedName, kind: .share)
                            } else {
                                ui.navigate(.record(record.id))
                            }
                        }
                    ]
                )
                .contextMenu {
                    if let url = outputURL {
                        if style == .success {
                            Button("保存到文件", systemImage: "folder") { exportFile(url, suggestedName: suggestedName, kind: .save) }
                            Button("分享 IPA", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: suggestedName, kind: .share) }
                        } else {
                            Button("查看详情并导出…", systemImage: "exclamationmark.triangle") { ui.navigate(.record(record.id)) }
                        }
                    }
                    if let source {
                        Button("重新解密", systemImage: "arrow.clockwise") { ui.requestStart(url: source, job: job) }
                    }
                    Button("删除产物文件", systemImage: "trash", role: .destructive) {
                        if let url = outputURL { pendingDelete = .outputRecord(record, url) }
                    }.disabled(service.isRunning || outputURL == nil)
                    Button("移除处理记录", systemImage: "clock.badge.xmark", role: .destructive) {
                        records.remove(id: record.id)
                        ui.markFilesChanged()
                    }.disabled(service.activeRecordID == record.id && service.isRunning)
                }
        }
    }

    // MARK: - Deletion & Export Helpers

    private var deleteTitle: LocalizedStringKey {
        switch pendingDelete {
        case .originalJob: return "删除原始 IPA？"
        case .standaloneFile, .unlinkedFile: return "删除这个文件？"
        case .outputRecord: return "删除产物文件？"
        #if canImport(TestFlightKit)
        case .tfProduct: return "删除 TestFlight 安装包？"
        #endif
        case nil: return "删除？"
        }
    }

    private var deleteMessage: LocalizedStringKey? {
        switch pendingDelete {
        case .originalJob: return "对应下载任务和原始文件会一并移除。解密产物和处理记录保留。"
        case .standaloneFile: return "将从设备删除这个 IPA 文件，处理记录保留。"
        case .outputRecord: return "只删除当前产物，原始 IPA 和处理记录保留。"
        case .unlinkedFile: return "将从设备删除这个未关联文件。"
        #if canImport(TestFlightKit)
        case .tfProduct: return "已下载的 TestFlight 安装包会被删除，TestFlight 页对应应用将同步恢复为「获取」。"
        #endif
        case nil: return nil
        }
    }

    private var deleteConfirmTitle: LocalizedStringKey {
        switch pendingDelete {
        case .originalJob: return "删除原始 IPA"
        case .outputRecord: return "删除产物文件"
        #if canImport(TestFlightKit)
        case .tfProduct: return "删除文件"
        #endif
        case .standaloneFile, .unlinkedFile, nil: return "删除文件"
        }
    }

    private func swipeDeleteOriginalJob(_ job: DownloadJob) {
        guard !swipingDeleteJobs.contains(job.id) else { return }
        guard !ui.protects(job.id) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        withAnimation(UX.motion(reduceMotion)) { _ = swipingDeleteJobs.insert(job.id) }
        Task { @MainActor in
            defer { _ = withAnimation(UX.motion(reduceMotion)) { swipingDeleteJobs.remove(job.id) } }
            do {
                try await SAPSigner.$userInitiated.withValue(true) {
                    try await store.removeDownloadWithUndo(job.id, fromPackages: true)
                }
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func swipeDeleteStandaloneFile(_ url: URL) {
        guard !ui.protects(url: url) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removePackageFileWithUndo(url)
            let target = PackageOutputPolicy.canonicalPath(url)
            withAnimation(UX.motion(reduceMotion)) {
                standalone.removeAll { PackageOutputPolicy.canonicalPath($0) == target }
            }
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func swipeDeleteOutput(record: DecryptRecord, url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removeDecryptOutputWithUndo(recordID: record.id, fileURL: url)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func swipeDeleteUnlinkedFile(_ url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removePackageFileWithUndo(url)
            let target = PackageOutputPolicy.canonicalPath(url)
            withAnimation(UX.motion(reduceMotion)) {
                orphanedOutputs.removeAll { PackageOutputPolicy.canonicalPath($0) == target }
            }
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func requestDeleteOriginalJob(_ job: DownloadJob) {
        guard !ui.protects(job.id) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        pendingDelete = .originalJob(job)
    }

    private func requestDeleteStandaloneFile(_ url: URL) {
        guard !ui.protects(url: url) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        pendingDelete = .standaloneFile(url)
    }

    private func executeDelete(_ item: PendingDelete) {
        switch item {
        case .originalJob(let job):
            guard !ui.protects(job.id) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                do {
                    _ = try await manager.removeBatch([job.id])
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除原始 IPA")
                } catch { store.errorMessage = error.localizedDescription }
            }
        case .standaloneFile(let url):
            guard !ui.protects(url: url) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            do {
                try FileManager.default.removeItem(at: url)
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除文件")
            } catch { store.errorMessage = error.localizedDescription }
        case .outputRecord(let record, let url):
            guard !service.isRunning else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            do {
                try FileManager.default.removeItem(at: url)
                records.update(id: record.id) { $0.outputIdentity = "removed" }
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除产物文件")
            } catch { store.errorMessage = error.localizedDescription }
        case .unlinkedFile(let url):
            guard !service.isRunning else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            do {
                try FileManager.default.removeItem(at: url)
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除文件")
            } catch { store.errorMessage = error.localizedDescription }
        #if canImport(TestFlightKit)
        case .tfProduct(let item):
            guard !ui.protects(url: item.fileURL) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            tfProducts.delete(item)
            ui.markFilesChanged()
            store.infoMessage = AppText.text("已删除原始 IPA")
        #endif
        }
    }

    private func executeBatchDelete() {
        let targets = selection
        selection.removeAll()
        editing = false
        guard !targets.isEmpty else { return }

        var jobIDs: [UUID] = []
        var fileURLs: [URL] = []
        var outputRecordIDs: [UUID] = []
        #if canImport(TestFlightKit)
        var tfBundles: [String] = []
        #endif
        for item in targets {
            switch item {
            case .job(let id):
                if !ui.protects(id) { jobIDs.append(id) }
            case .standalone(let url):
                if !ui.protects(url: url) { fileURLs.append(url) }
            case .output(let id):
                if !service.isRunning { outputRecordIDs.append(id) }
            case .orphan(let url):
                if !service.isRunning { fileURLs.append(url) }
            #if canImport(TestFlightKit)
            case .tf(let bundle):
                tfBundles.append(bundle)
            #endif
            }
        }

        Task { @MainActor in
            var removed = 0
            var firstError: Error?
            if !jobIDs.isEmpty {
                do { removed += try await manager.removeBatch(Set(jobIDs)) }
                catch { firstError = firstError ?? error }
            }
            #if canImport(TestFlightKit)
            for tfID in tfBundles {
                if let item = tfProducts.items.first(where: { $0.id == tfID }),
                   !ui.protects(url: item.fileURL) {
                    tfProducts.delete(item)
                    removed += 1
                }
            }
            #endif
            for url in fileURLs {
                do {
                    try FileManager.default.removeItem(at: url)
                    removed += 1
                } catch { firstError = firstError ?? error }
            }
            for id in outputRecordIDs {
                guard !service.isRunning,
                      let record = records.records.first(where: { $0.id == id }),
                      let url = ui.currentOutput(record) else { continue }
                do {
                    try FileManager.default.removeItem(at: url)
                    records.update(id: id) { $0.outputIdentity = "removed" }
                    removed += 1
                } catch { firstError = firstError ?? error }
            }
            if removed > 0 {
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除 \(removed) 个安装包")
            }
            if let firstError {
                store.errorMessage = firstError.localizedDescription
            }
        }
    }

    private func exportFile(_ url: URL, suggestedName: String, kind: PackageFilePresentation.Kind) {
        do { presentation = try PackageFileActions.prepare(url, name: suggestedName, kind: kind) }
        catch { store.errorMessage = error.localizedDescription }
    }

    // MARK: - Search & Scanning

    private func matches(_ values: [String]) -> Bool {
        term.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    private func refreshFiles() async {
        records.invalidateFileCaches()
        let sourcePaths = Set(manager.jobs.compactMap { manager.fileURL($0).map(PackageOutputPolicy.canonicalPath) })
        let knownOutputPaths = Set(records.records.compactMap { ui.currentOutput($0).map(PackageOutputPolicy.canonicalPath) })
        let docs = FairPlayEnvironment.documentsDirectory
        let output = records.outputDirectory
        let scanned = await Task.detached(priority: .utility) { () -> ([URL], [URL]) in
            let fm = FileManager.default
            let sources = [docs, docs.appendingPathComponent("Packages")].flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
            }.filter {
                $0.pathExtension.lowercased() == "ipa"
                    && !sourcePaths.contains(PackageOutputPolicy.canonicalPath($0))
            }
            let outputs = PackageOutputPolicy.unlinkedOutputs(in: output, knownOutputPaths: knownOutputPaths, fileManager: fm)
            return (sources.sorted { $0.lastPathComponent < $1.lastPathComponent }, outputs)
        }.value
        standalone = scanned.0
        orphanedOutputs = scanned.1
        #if canImport(TestFlightKit)
        tfProducts.refresh()
        #endif
        for job in allOriginals {
            if let url = manager.fileURL(job) { await ui.detect(url) }
        }
        #if canImport(TestFlightKit)
        for item in tfProducts.items {
            await ui.detect(item.fileURL)
        }
        #endif
        for url in standalone {
            await ui.loadMetadata(for: url)
            await ui.detect(url)
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        importing = true
        importTotal = urls.count
        importProcessed = 0
        importSucceeded = 0
        importAllowsAutoOpen = urls.count == 1
        term = ""
        importIssue = nil
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        Task { @MainActor in
            for url in urls {
                let before = Set(manager.jobs.map(\.id))
                do {
                    try await manager.importFile(url)
                    importedIDs.formUnion(Set(manager.jobs.map(\.id)).subtracting(before))
                } catch {
                    importIssue = (importIssue.map { $0 + "\n" } ?? "") + url.lastPathComponent + ": " + error.localizedDescription
                }
                importProcessed += 1
                if url.resolvingSymlinksInPath().path.hasPrefix(temporary) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            importing = false
            finishImports()
            await refreshFiles()
        }
    }
}

struct DecryptOptionsView: View {
    @ObservedObject private var service = FairPlayHub.shared.service
    var body: some View {
        Form {
            Section {
                Toggle("下载完成后自动解密", isOn: $service.autoDecryptOnComplete)
            } footer: {
                Text("同一时间处理一份 IPA；已有产物或其他任务正在运行时不会自动开始，也不会排队或覆盖文件。")
            }
            Section {
                NavigationLink {
                    FairPlayModelManagerView()
                } label: {
                    Label("SINF 授权模型管理", systemImage: "key.horizontal")
                }
            } footer: {
                Text("导入 Mac 上由 unfairplay 提取的 FPSENR2 账号模型后，可在原始 IPA 详情页一键将 SINF 授权转移至其他 Apple 账号，无需解密即可原生安装。")
            }
        }
        .toolPage()
        .navigationTitle("处理选项")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct UnlinkedPackageView: View {
    let url: URL
    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var ui = FairPlayPresentation.shared
    @State private var presentation: PackageFilePresentation?
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                Text(verbatim: url.lastPathComponent).font(.body.weight(.medium)).textSelection(.enabled)
                Text("缺少处理记录，尚未确认校验结果。").foregroundStyle(.secondary)
            }
            Section {
                NavigationLink { PackageInfoView(file: url) } label: { Label("安装包信息", systemImage: "info.circle") }
                Button("保存未验证的 IPA…", systemImage: "folder") { export(.save) }.disabled(service.isRunning)
                Button("分享未验证的 IPA…", systemImage: "square.and.arrow.up") { export(.share) }.disabled(service.isRunning)
            }
            Section {
                Button("删除文件", systemImage: "trash", role: .destructive) { deleting = true }.disabled(service.isRunning)
            }
        }
        .toolPage()
        .navigationTitle("未关联文件")
        .navigationBarTitleDisplayMode(.inline)
        .packageFilePresenter($presentation)
        .actionConfirmation(isPresented: $deleting, title: "删除这个文件？", message: "将从设备删除这个未关联文件。", confirmTitle: "删除文件") {
            guard !service.isRunning else { return }
            do {
                try FileManager.default.removeItem(at: url)
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除文件")
                dismiss()
            } catch { store.errorMessage = error.localizedDescription }
        }
    }
    private func export(_ kind: PackageFilePresentation.Kind) {
        do { presentation = try PackageFileActions.prepare(url, kind: kind) }
        catch { store.errorMessage = error.localizedDescription }
    }
}
