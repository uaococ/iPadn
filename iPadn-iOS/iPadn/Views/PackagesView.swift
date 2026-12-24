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

    @State private var picking = false
    @State private var importing = false
    @State private var term = ""
    @State private var headerAway = false
    @State private var standalone: [URL] = []
    @State private var orphanedOutputs: [URL] = []
    @State private var canonicalPaths: [URL: String] = [:]
    private func canonicalPath(for url: URL) -> String {
        canonicalPaths[url] ?? url.standardizedFileURL.path
    }
    @State private var importedIDs: Set<UUID> = []
    @State private var importTotal = 0
    @State private var importProcessed = 0
    @State private var importSucceeded = 0
    @State private var importAllowsAutoOpen = false
    @State private var importIssue: String?
    @State private var presentation: PackageFilePresentation?
    private struct PackageInspectTarget: Identifiable {
        let id = UUID()
        let file: URL
        let record: DecryptRecord
    }
    @State private var inspectingPackage: PackageInspectTarget?
    private struct RepackageTarget: Identifiable {
        let id = UUID()
        let file: URL
        let name: String
        let iconURL: URL?
    }
    @State private var repackaging: RepackageTarget?

    private enum PendingDelete: Identifiable {
        case outputRecord(DecryptRecord, URL)
        case unlinkedFile(URL)

        var id: String {
            switch self {
            case .outputRecord(let record, _): return "rec-\(record.id.uuidString)"
            case .unlinkedFile(let url): return "orphan-\(url.path)"
            }
        }
    }

    /// Unified list entries, same construction as the Downloads page:
    /// one ForEach over entries with a switch per row.
    private enum PackageEntry: Identifiable {
        case record(DecryptRecord)
        case orphan(URL)

        var id: String {
            switch self {
            case .record(let record): return "rec-" + record.id.uuidString
            case .orphan(let url): return "orphan-" + url.path
            }
        }
    }

    private var importFailures: [DownloadJob] {
        manager.jobs.filter { job in importedIDs.contains(job.id) && job.status == .failed }
    }

    private var allOriginals: [DownloadJob] {
        manager.jobs.filter { $0.rawFormat == nil && $0.status == .completed && manager.fileURL($0) != nil }
    }

    private var allOutputs: [DecryptRecord] {
        records.records.filter { ui.currentOutput($0) != nil && $0.state != .plain }
    }

    /// One pass over the outputs per render (official 2.4.8 snapshot
    /// merge, adapted to this page's decrypted-only list): the empty
    /// check and the entries share the same filtered copy instead of
    /// recomputing allOutputs / outputs / filteredOrphans per access.
    private struct LibrarySnapshot {
        let allEmpty: Bool
        let entries: [PackageEntry]
    }

    private func buildLibrarySnapshot() -> LibrarySnapshot {
        let allOutputsList = allOutputs
        let empty = allOutputsList.isEmpty && orphanedOutputs.isEmpty && !service.isRunning && !importing && importedIDs.isEmpty
        let filteredOutputs = allOutputsList.filter { record in
            matches([record.appName, record.version ?? "", record.bundleID ?? "", record.outputName ?? ""])
        }.sorted { $0.startedAt > $1.startedAt }
        var verified: [PackageEntry] = []
        var review: [PackageEntry] = []
        for record in filteredOutputs {
            if DecryptOutcomeStyle(record) == .success { verified.append(.record(record)) }
            else { review.append(.record(record)) }
        }
        let orphans = orphanedOutputs.filter { matches([$0.lastPathComponent]) }
        return LibrarySnapshot(allEmpty: empty, entries: verified + review + orphans.map { PackageEntry.orphan($0) })
    }
    var body: some View {
        let snapshot = buildLibrarySnapshot()
        library(snapshot: snapshot)
            .dismissKeyboardOnOutsideTap()
            .toolPage()
            .rootTabBar("解密", headerScrolledAway: headerAway)
            .packageFilePresenter($presentation)
            .sheet(item: $inspectingPackage) { target in
                NavigationStack {
                    PackageInfoView(file: target.file, decryptRecord: target.record)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { inspectingPackage = nil }
                            }
                        }
                }
                .presentationDetents([.fraction(0.75), .large])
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
                .presentationDragIndicator(.visible)
            }
            .background {
                PackageDocumentPicker(isPresented: $picking) { result in
                    switch result {
                    case .success(let urls): importFiles(urls)
                    case .failure(let error): importIssue = error.localizedDescription
                    }
                }.frame(width: 0, height: 0)
            }
            .task { await refreshFiles() }
            .task(id: completionKey) { await refreshFiles(); finishImports() }
            .task(id: ui.fileRevision) { await refreshFiles() }
            .compatibleOnChange(of: service.phase) { _ in Task { await refreshFiles() } }
            .compatibleOnChange(of: outputRevision) { _ in Task { await refreshFiles() } }
            .compatibleOnChange(of: scenePhase) { phase in if phase == .active { Task { await refreshFiles() } } }
            .refreshable {
                // Background installed-list re-query (item 110).
                Task { await store.refreshInstalledApps() }
                await refreshFiles()
            }
    }

    private var completionKey: Int {
        var hasher = Hasher()
        for job in manager.jobs {
            hasher.combine(job.id)
            hasher.combine(job.status)
        }
        return hasher.finalize()
    }
    private var outputRevision: Int {
        var hasher = Hasher()
        for record in records.records {
            hasher.combine(record.id)
            hasher.combine(record.state)
            hasher.combine(record.outputName)
            hasher.combine(record.outputIdentity)
        }
        return hasher.finalize()
    }

    @ViewBuilder private func library(snapshot: LibrarySnapshot) -> some View {
            let entries = snapshot.entries
            List {
                Section {
                    PageHeader(title: "解密")
                        .onScrolledUnderBar { headerAway = $0 }
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 16))
                    if !snapshot.allEmpty || !term.isEmpty {
                        SearchInput(text: $term, placeholder: "搜索名称、版本或 Bundle ID", capsule: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                if service.isRunning && service.activeRecordID != nil { DecryptLiveSummary() }
                if importing || !importedIDs.isEmpty { importProgress }
                if let importIssue {
                    Section {
                        importIssueRow(importIssue)
                    }
                }
                if entries.isEmpty {
                    Section {
                        if !term.isEmpty {
                            // Search with no matches.
                            EmptyState(
                                title: "没有匹配的安装包",
                                message: "试试换个关键词，或清除搜索条件。",
                                symbol: "magnifyingglass",
                                actionTitle: "清除搜索"
                            ) { term = "" }
                                .listRowBackground(Color.clear)
                        } else if !(service.isRunning && service.activeRecordID != nil) {
                            // No products and idle: the same white-card empty state as
                            // the Downloads page, with an unlocked lock.
                            EmptyState(title: "暂无已解密项目", symbol: "lock.open")
                        }
                        // Otherwise decrypting with no products yet: the running card
                        // above is the content, so nothing is shown here.
                    } header: {
                        HStack(alignment: .center) {
                            Text(AppText.text("\(entries.count) 个项目")).monospacedDigit().padding(.leading, 8)
                            Spacer()
                        }
                        .frame(height: 28)
                        .cardAlignedHeader()
                    }
                } else {
                    Section {
                        ForEach(entries) { entry in
                            switch entry {
                            case .record(let record):
                                let job = ui.job(for: record, manager: manager)
                                let cleanName = PackageStage.displayName(job?.app.name ?? record.appName)
                                let outputURL = ui.currentOutput(record)
                                let suggestedName = [cleanName, record.version].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "_")
                                    + (record.verification == .clean ? "_decrypted.ipa" : "_PARTIAL.ipa")
                                // Button construction (not a plain view) keeps the
                                // card arc matching Downloads; a tap does nothing,
                                // package info lives in the long-press menu.
                                Button {
                                } label: {
                                    DecryptProductRow(record: record)
                                        .padding(.vertical, 3)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(RevealRowButtonStyle())
                                    .revealActions(
                                        id: "pkg.out." + record.id.uuidString,
                                        enabled: !service.isRunning && outputURL != nil,
                                        restored: false,
                                        contentVerticalPadding: 6,
                                        [.delete(fills: true) {
                                            if let url = outputURL { swipeDeleteOutput(record: record, url: url) }
                                        }] + ((outputURL != nil) ? [
                                            RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                                                if let url = outputURL {
                                                    exportFile(url, suggestedName: suggestedName, kind: .share)
                                                }
                                            },
                                        ] : [])
                                    )
                                    .contextMenu {
                                        if let url = outputURL {
                                            Button("安装包信息", systemImage: "doc.text.magnifyingglass") {
                                                inspectingPackage = PackageInspectTarget(file: url, record: record)
                                            }
                                            // Only a verified decrypted (unencrypted)
                                            // product can be repackaged; partial or
                                            // failed outputs stay hidden.
                                            if DecryptOutcomeStyle(record) == .success {
                                                Button("裁剪与定制 IPA", systemImage: "scissors") {
                                                    repackaging = RepackageTarget(
                                                        file: url,
                                                        name: cleanName,
                                                        iconURL: ui.iconURL(for: record, manager: manager)
                                                    )
                                                }
                                                .accessibilityIdentifier("decrypt.repackage")
                                            }
                                            Button("保存到文件", systemImage: "folder") { exportFile(url, suggestedName: suggestedName, kind: .save) }
                                            Button("分享 IPA", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: suggestedName, kind: .share) }
                                            SideloadHandoffContextMenu(fileURL: url)
                                        }
                                        // 删除文件 (item 97): file and its decrypt record
                                        // go together, immediately, no confirmation.
                                        Button("删除文件", systemImage: "trash", role: .destructive) {
                                            if let url = outputURL { swipeDeleteOutput(record: record, url: url) }
                                        }.disabled(service.isRunning || outputURL == nil)
                                    }
                            case .orphan(let url):
                                let canonical = canonicalPath(for: url)
                                let row = PackageLibraryRow(
                                    name: url.deletingPathExtension().lastPathComponent,
                                    icon: nil,
                                    metadata: AppText.text("缺少处理记录"),
                                    status: AppText.text("尚未确认校验结果"),
                                    symbol: "questionmark.circle"
                                )
                                packageNavRow(route: .unlinked(url)) { row.padding(.vertical, 3) }
                                    .revealActions(
                                        id: "pkg.orphan." + canonical,
                                        enabled: !service.isRunning,
                                        restored: false,
                                        contentVerticalPadding: 6,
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
                                        Button("删除文件", systemImage: "trash", role: .destructive) { swipeDeleteUnlinkedFile(url) }
                                            .disabled(service.isRunning)
                                    }
                            }
                        }
                    } header: {
                        HStack(alignment: .center) {
                            Text(AppText.text("\(entries.count) 个项目")).monospacedDigit().padding(.leading, 8)
                            Spacer()
                        }
                        .frame(height: 28)
                        .cardAlignedHeader()
                    }
                }
            }
    }

    private var importProgress: some View {
        Section {
            importProgressContent
        }
    }

    private var importProgressContent: some View {
        Group {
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
                    .font(UX.Fonts.note)
                    .foregroundStyle(UX.Palette.secondaryText)
            }
        }
    }

    private func importIssueRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            InlineIssue(message: message)
            Spacer(minLength: 4)
            Button {
                withAnimation(UX.motion(reduceMotion)) {
                    self.importIssue = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(UX.Palette.tertiaryText)
                    .frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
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
        if singleCompletedID != nil {
            importAllowsAutoOpen = false
            let succeeded = importSucceeded
            importTotal = 0
            importProcessed = 0
            importSucceeded = 0
            if succeeded > 0 {
                store.infoMessage = AppText.text("已添加 \(succeeded) 个安装包")
            }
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

    private func packageNavRow<Content: View>(route: PackageRoute, @ViewBuilder content: () -> Content) -> some View {
        Button {
            ui.push(route)
        } label: {
            HStack(spacing: 10) {
                content()
                DisclosureChevron()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RevealRowButtonStyle())
    }

    private func swipeDeleteOutput(record: DecryptRecord, url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        // Immediate delete, like the long-press menu: executeDelete removes
        // the file and its record, and reports errors itself.
        executeDelete(.outputRecord(record, url))
    }

    private func swipeDeleteUnlinkedFile(_ url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        executeDelete(.unlinkedFile(url))
        let target = PackageOutputPolicy.canonicalPath(url)
        withAnimation(UX.motion(reduceMotion)) {
            orphanedOutputs.removeAll { PackageOutputPolicy.canonicalPath($0) == target }
        }
    }

    private func executeDelete(_ item: PendingDelete) {
        switch item {
        case .outputRecord(let record, let url):
            guard !service.isRunning else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            do {
                try FileManager.default.removeItem(at: url)
                records.remove(id: record.id)
                ui.markFilesChanged()
                UX.success()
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
                UX.success()
                store.infoMessage = AppText.text("已删除文件")
            } catch { store.errorMessage = error.localizedDescription }
        }
    }

    private func exportFile(_ url: URL, suggestedName: String, kind: PackageFilePresentation.Kind) {
        Task { @MainActor in
            do { presentation = try await PackageFileActions.prepareAsync(url, name: suggestedName, kind: kind) }
            catch { store.errorMessage = error.localizedDescription }
        }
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
        let scanned = await Task.detached(priority: .utility) { () -> ([URL], [URL], [URL: String]) in
            let fm = FileManager.default
            var resolvedPaths: [URL: String] = [:]
            let sources = [docs, docs.appendingPathComponent("Packages")].flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
            }.filter { url in
                guard url.pathExtension.lowercased() == "ipa" else { return false }
                let canonical = PackageOutputPolicy.canonicalPath(url)
                guard !sourcePaths.contains(canonical) else { return false }
                resolvedPaths[url] = canonical
                return true
            }
            let outputs = PackageOutputPolicy.unlinkedOutputs(in: output, knownOutputPaths: knownOutputPaths, fileManager: fm)
            for url in outputs {
                resolvedPaths[url] = PackageOutputPolicy.canonicalPath(url)
            }
            return (sources.sorted { $0.lastPathComponent < $1.lastPathComponent }, outputs, resolvedPaths)
        }.value
        guard !Task.isCancelled else { return }
        if canonicalPaths != scanned.2 { canonicalPaths = scanned.2 }
        if standalone != scanned.0 { standalone = scanned.0 }
        if orphanedOutputs != scanned.1 { orphanedOutputs = scanned.1 }
        var detectTargets: [URL] = []
        detectTargets.reserveCapacity(allOriginals.count + scanned.0.count + 8)
        for job in allOriginals {
            if let url = manager.fileURL(job) { detectTargets.append(url) }
        }
        detectTargets.append(contentsOf: scanned.0)
        await ui.detectBatch(detectTargets, loadMetadataFor: scanned.0)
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
                DocumentImportReader.cleanupImportedCopyIfTemporary(url)
            }
            importing = false
            finishImports()
            await refreshFiles()
        }
    }
}

struct UnlinkedPackageView: View {
    let url: URL
    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var ui = FairPlayPresentation.shared
    @State private var presentation: PackageFilePresentation?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                Text(verbatim: url.lastPathComponent).font(UX.Fonts.bodyMedium).textSelection(.enabled)
                Text("缺少处理记录，尚未确认校验结果。").foregroundStyle(UX.Palette.secondaryText)
            }
            Section {
                NavigationLink { PackageInfoView(file: url) } label: { Label("安装包信息", systemImage: "info.circle") }
                Button("保存未验证的 IPA…", systemImage: "folder") { export(.save) }.disabled(service.isRunning)
                Button("分享未验证的 IPA…", systemImage: "square.and.arrow.up") { export(.share) }.disabled(service.isRunning)
            }
            Section {
                Button("删除文件", systemImage: "trash", role: .destructive) {
                    guard !service.isRunning else { return }
                    do {
                        try FileManager.default.removeItem(at: url)
                        ui.markFilesChanged()
                        dismiss()
                    } catch { store.errorMessage = error.localizedDescription }
                }.disabled(service.isRunning)
            }
        }
        .toolPage()
        .navigationTitle("未关联文件")
        .navigationBarTitleDisplayMode(.inline)
        .packageFilePresenter($presentation)
    }
    private func export(_ kind: PackageFilePresentation.Kind) {
        Task { @MainActor in
            do { presentation = try await PackageFileActions.prepareAsync(url, kind: kind) }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}

/// The decrypted list card, shared with PackageInfo (item 126) so the
/// card above 概览 is the same component reading the live record.
struct DecryptProductRow: View {
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject private var ui = FairPlayPresentation.shared
    @ObservedObject private var records = DecryptRecordStore.shared
    let record: DecryptRecord

    var body: some View {
        let live = records.records.first { $0.id == record.id } ?? record
        let style = DecryptOutcomeStyle(live)
        let job = ui.job(for: live, manager: manager)
        let source = ui.source(for: live, job: job, manager: manager)
        let cleanName = PackageStage.displayName(job?.app.name ?? live.appName)
        let rawVersion = (live.version ?? job?.app.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel = rawVersion.isEmpty ? "" : AppVersionLabel.of(rawVersion)
        let sizeText = live.outputBytes.map { Int64($0).byteLabel } ?? ""
        let metadata = [versionLabel, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        let platform: String? = {
            if let label = job?.platformLabel, label == "tvOS" || label == "iPad" { return label }
            return nil
        }()
        PackageLibraryRow(
            name: AppShortName.of(cleanName),
            icon: ui.iconURL(for: live, job: job, source: source, manager: manager),
            metadata: metadata,
            status: style.title,
            symbol: style.symbol,
            color: style.color,
            platform: platform
        )
    }
}
