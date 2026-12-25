import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

struct SettingsView: View {
    /// Settings are grouped into pages, like the system's Settings app, so
    /// the first screen stays short.
    enum Page: String, Hashable, Codable {
        case downloads, notifications, follow, sources, translation, maintenance
        var title: LocalizedStringKey {
            switch self {
            case .downloads: return "下载"
            case .notifications: return "通知"
            case .follow: return "关注"
            case .sources: return "历史版本来源"
            case .translation: return "翻译语言包"
            case .maintenance: return "备份与恢复"
            }
        }
    }
    var page = Page.downloads
    @EnvironmentObject private var store: ToolStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("ui.hasRegularCanvas") private var hasRegularCanvas = false
    /// Results of the last "check all sources", by source.
    @State private var sourceChecks: [UUID: SourceCheckState] = [:]
    private enum ActiveSheet: Identifiable {
        case addSource
        case exportBackup
        case importBackup
        case encryptedBackup(UUID, Data)
        case backupPreview(UUID, UnifiedBackupPreview)
        case share(SharedFile)

        var id: String {
            switch self {
            case .addSource: return "add-source"
            case .exportBackup: return "export-backup"
            case .importBackup: return "import-backup"
            case .encryptedBackup(let id, _): return "encrypted-\(id.uuidString)"
            case .backupPreview(let id, _): return "preview-\(id.uuidString)"
            case .share(let file): return "share-\(file.id.uuidString)"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var presentedShareURL: URL?
    @State private var resetSettings = false
    @State private var pendingExportURL: URL?
    @State private var deferredBackupImport: Result<BackupInspectResult, Error>?
    @State private var pendingBackup: Data?
    @State private var pendingDecryptedPreview: UnifiedBackupPreview?
    @State private var backupConflictPolicy: AccountBackupConflictPolicy = .skipExisting
    @State private var restoreDeviceIdentity = true
    @State private var backupPresentationTask: Task<Void, Never>?
    private var supportsContinuedProcessingDownloadActivity: Bool {
        if #available(iOS 26.0, *), !InstallLog.insideLiveContainer {
            return DownloadActivity.supportsContinuedProcessingTask
        }
        return false
    }
    var body: some View {
        Form {
            if page == .notifications {
            Section {
                Toggle("下载完成与失败通知", isOn: $store.settings.notifications)
                    .compatibleOnChange(of: store.settings.notifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.downloads")
                Toggle("已下载应用新版本提醒", isOn: $store.settings.updateNotifications)
                    .compatibleOnChange(of: store.settings.updateNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.updates")
                Toggle("关注应用动态提醒", isOn: $store.settings.watchNotifications)
                    .compatibleOnChange(of: store.settings.watchNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.watch")
            } header: { Group {
                Text("通知类别")
            }.font(UX.Fonts.section) } footer: { Group {
                Text("可按需单独开启或关闭各类本地通知。安装时启用「阻止 App Store 更新」的应用会自动静音该版本的新版本提醒。")
            }.font(UX.Fonts.note) }
            Section {
                Button {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开系统通知设置", systemImage: "gear")
                }
            }
            }
            if page == .downloads {
            Section {
                Stepper("同时下载：\(store.settings.maxConcurrentDownloads)", value: $store.settings.maxConcurrentDownloads, in: 1...6)
                Stepper("等待任务上限：\(store.settings.maxQueuedDownloads)", value: $store.settings.maxQueuedDownloads, in: 1...100)
                Toggle("实时活动显示下载进度", isOn: $store.settings.downloadLiveActivity)
                    .accessibilityIdentifier("settings.download-activity")
                if store.settings.downloadLiveActivity && supportsContinuedProcessingDownloadActivity {
                    Picker("灵动岛样式", selection: $store.settings.downloadLiveActivityStyle) {
                        Text("系统进度环（推荐）").tag("system")
                        Text("数字百分比").tag("percent")
                    }
                    .accessibilityIdentifier("settings.download-activity-style")
                }
                Toggle("搜索时优先显示已下架应用", isOn: $store.settings.prioritizeDelistedSearchResults)
                    .accessibilityIdentifier("settings.prioritize-delisted-search")
                Toggle("兼容下载模式", isOn: $store.settings.compatibleDownloadMode)
                Toggle(isOn: $store.settings.autoInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("免确认安装")
                        Text("开启后点安装、获取、更新、下载都不再弹安装确认框，直接安装。")
                            .font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
                    }
                }
                .accessibilityIdentifier("settings.auto-install")
                Toggle(isOn: $store.settings.deletePackageAfterInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("原生安装完成后自动删除安装包")
                        Text("仅在原生安装明确成功后自动清理对应下载安装包，节省空间；网页安装与解密导出包不会自动删除。")
                            .font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
                    }
                }
                .accessibilityIdentifier("settings.delete-after-install")
                if store.downloads.backgroundDownloadsUnavailable && !store.settings.compatibleDownloadMode && !InstallLog.insideLiveContainer {
                    Button(AppText.text("重新尝试后台下载")) { UX.feedback(); store.downloads.retryBackgroundDownloads(); store.infoMessage = AppText.text("下一个下载任务会重新尝试后台下载") }
                }
            } header: { Group {
                Text("下载")
            }.font(UX.Fonts.section) } footer: { Group {
                VStack(alignment: .leading, spacing: 6) {
                    Text("关闭「新版本提醒」后，下载页不再显示新版本提示，也不发送通知。")
                    Text("「系统进度环」使用 iOS 26 系统持续后台任务，后台不限时长不卡顿，展开或锁屏显示百分比与体积；「数字百分比」可在灵动岛收起态直接看百分比，但后台超过约 30 秒后受系统限制会暂停刷新。")
                    Text("开启「搜索时优先显示已下架应用」后，关键词搜索会优先将已确认下架并匹配关键词的应用排在结果前排；关闭后恢复原有搜索排序。")
                    if InstallLog.insideLiveContainer {
                        Text("在 LiveContainer 中运行时已自动改用应用内下载，下载时请保持 iPadn 在前台。")
                    } else if store.downloads.backgroundDownloadsUnavailable && !store.settings.compatibleDownloadMode {
                        Text("当前签名下系统后台下载无法保存文件，已自动改用应用内下载，下载时请保持 iPadn 在前台。更换签名后可以点按「重新尝试后台下载」。")
                    } else {
                        Text("如在企业证书重签或特定环境下遇到“无法创建文件”报错，请开启兼容下载模式（使用应用前台直接下载，下载时请保持应用在前台）。")
                    }
                }
            }.font(UX.Fonts.note) }
            }
            if page == .follow {
            Section {
                Toggle("目标价提醒", isOn: $store.settings.targetPrices)
                    .accessibilityIdentifier("settings.target-prices")
            } header: { Group { Text("关注") }.font(UX.Fonts.section) } footer: { Group {
                Text("关注的应用有新版本、降价、限免或下架时通知你。后台检查的时间由系统决定，打开 iPadn 时也会检查。")
            }.font(UX.Fonts.note) }
            }
            if page == .sources {
            ForEach($store.settings.versionSources) { $source in
                Section {
                    NavigationLink(value: AccountRoute.versionSource(source.id)) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.name).foregroundStyle(UX.Palette.primaryText)
                                Text(source.urlTemplate).font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText).lineLimit(1)
                                if let check = sourceChecks[source.id] { SourceCheckLabel(state: check) }
                            }
                            Spacer()
                            Text(source.enabled ? "已启用" : "已停用").font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .accessibilityIdentifier("settings.source." + source.name)
                    .revealDelete(id: "source." + source.id.uuidString, title: "移除", fills: true) {
                        let id = source.id
                        withAnimation { store.settings.versionSources.removeAll { $0.id == id } }
                    }
                } header: { Group { if source.id == store.settings.versionSources.first?.id { Text("历史版本来源") } }.font(UX.Fonts.section) }
            }
            Section {
                Button { checkSources() } label: {
                    HStack {
                        Label("检测全部来源", systemImage: "checkmark.circle")
                        Spacer()
                        if sourceChecks.values.contains(.checking) { ProgressView() }
                    }
                }
                .disabled(sourceChecks.values.contains(.checking) || store.settings.versionSources.isEmpty)
                .accessibilityIdentifier("settings.sources.check")
                Button("添加版本来源", systemImage: "plus") { activeSheet = .addSource }
            } footer: { Group {
                Text("用于查询应用的历史版本。检测会用微信的版本记录逐个请求每个来源，显示是否可用、返回的版本数和耗时。")
            }.font(UX.Fonts.note) }
            }
            if page == .translation {
            TranslationSettingsSections()
            }
            if page == .maintenance {
            Section {
                Button {
                    UX.feedback()
                    activeSheet = .exportBackup
                } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("settings.export-backup")
                Button {
                    activeSheet = .importBackup
                } label: {
                    Label("导入备份", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("settings.import-backup")
                Button("恢复默认设置", role: .destructive) { resetSettings = true }
            } header: { Group { Text("备份") }.font(UX.Fonts.section) } footer: { Group {
                Text("导出或恢复应用设置、版本来源、关注与应用记录、最近搜索，以及全部 Apple 账号资料、自定义头像、Cookie、登录令牌、密码与设备凭证。导出时可设置密码加密或直接明文导出，不包含已下载的安装包。")
            }.font(UX.Fonts.note) }
            if UIDevice.current.userInterfaceIdiom == .pad || hasRegularCanvas || (sizeClass == .regular && verticalSizeClass == .regular) {
                Section {
                    let navLabel: LocalizedStringKey = UIDevice.current.userInterfaceIdiom == .pad ? "iPad 导航栏" : "大屏导航栏"
                    Picker(navLabel, selection: $store.settings.iPadNavigationStyle) {
                        ForEach(IPadNavigationStyle.allCases) { option in
                            Text(verbatim: option.title).tag(option)
                        }
                    }
                    .accessibilityIdentifier("settings.ipad-navigation-style")
                } header: { Group { Text("维护") }.font(UX.Fonts.section) }
            }
            }
        }
        .toolPage().navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
        .compatibleOnChange(of: sizeClass) { _ in
            if sizeClass == .regular && verticalSizeClass == .regular { hasRegularCanvas = true }
        }
        .onAppear {
            if sizeClass == .regular && verticalSizeClass == .regular { hasRegularCanvas = true }
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let url = presentedShareURL {
                presentedShareURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
            if let url = pendingExportURL {
                pendingExportURL = nil
                presentSheetWhenReady(.share(SharedFile(url: url)))
            } else if let preview = pendingDecryptedPreview {
                pendingDecryptedPreview = nil
                presentImportPreview(preview)
            } else if deferredBackupImport != nil {
                scheduleBackupImportPresentation()
            }
        }) { sheet in
            switch sheet {
            case .addSource:
                AddVersionSourceView()
            case .exportBackup:
                BackupExportSheet(
                    accountCount: store.apple.accounts.count,
                    signedInCount: store.apple.accounts.filter(\.hasValidSession).count,
                    deviceGUID: store.apple.guid,
                    onExport: { password in
                        try store.exportBackup(password: password)
                    },
                    onPreparedFile: { url in
                        pendingExportURL = url
                        activeSheet = nil
                    },
                    onCancel: {
                        if let url = pendingExportURL {
                            try? FileManager.default.removeItem(at: url)
                            pendingExportURL = nil
                        }
                        activeSheet = nil
                    }
                )
            case .importBackup:
                DocumentImportPicker(contentTypes: [.json, .plainText, .data, .item]) { urls in
                    activeSheet = nil
                    guard let url = urls.first else { return }
                    Task {
                        let outcome: Result<BackupInspectResult, Error>
                        do {
                            let data = try await Task.detached(priority: .userInitiated) {
                                try Self.readPickedBackupData(from: url)
                            }.value
                            outcome = .success(try store.previewBackup(data: data))
                        } catch {
                            outcome = .failure(error)
                        }
                        deferredBackupImport = outcome
                        scheduleBackupImportPresentation()
                    }
                }
                .ignoresSafeArea()
            case .encryptedBackup(_, let encryptedData):
                EncryptedBackupPasswordSheet(
                    onUnlock: { password in
                        let preview = try store.decryptAndPreviewBackup(data: encryptedData, password: password)
                        pendingDecryptedPreview = preview
                        activeSheet = nil
                    },
                    onCancel: {
                        pendingDecryptedPreview = nil
                        activeSheet = nil
                    }
                )
            case .backupPreview(_, let preview):
                UnifiedBackupImportSheet(
                    preview: preview,
                    existingAccounts: store.apple.accounts,
                    policy: $backupConflictPolicy,
                    restoreDeviceIdentity: $restoreDeviceIdentity,
                    onConfirm: {
                        let data = preview.data
                        let policy = backupConflictPolicy
                        let restoreGUID = restoreDeviceIdentity
                        activeSheet = nil
                        Task {
                            do {
                                try await store.importBackup(
                                    data,
                                    accountPolicy: policy,
                                    restoreDeviceIdentity: restoreGUID
                                )
                                UX.success()
                            } catch {
                                store.errorMessage = error.localizedDescription
                            }
                        }
                    },
                    onCancel: { activeSheet = nil }
                )
            case .share(let file):
                ShareSheet(items: [file.url])
                    .onAppear { presentedShareURL = file.url }
            }
        }
        .actionConfirmation(isPresented: Binding(get: { pendingBackup != nil }, set: { if !$0 { pendingBackup = nil } }),
                            title: "导入这个备份？", message: "当前设置会被备份中的设置替换，关注的应用会合并。账号和已下载的安装包不受影响。",
                            confirmTitle: "导入", destructive: false) {
            guard let data = pendingBackup else { return }
            Task { do { try await store.importBackup(data) } catch { store.errorMessage = error.localizedDescription } }
        }
        .actionConfirmation(isPresented: $resetSettings, title: "恢复默认设置？", message: "账号、已下载的安装包和已购记录不受影响。", confirmTitle: "恢复默认设置") {
            Task {
                store.settings = ToolSettings()
            }
        }
        .onDisappear {
            backupPresentationTask?.cancel()
            backupPresentationTask = nil
        }
    }
}

extension SettingsView {
    /// Reads a picked backup file URL via `DocumentImportReader` (handling both
    /// `asCopy: true` local copies and security-scoped FileProvider URLs, then removing temp copies).
    nonisolated static func readPickedBackupData(from url: URL) throws -> Data {
        try DocumentImportReader.readData(
            from: url,
            maxBytes: AccountProfileBackup.maxImportBytes,
            tooLargeError: AccountBackupError.fileTooLarge
        )
    }

    private static var hasActiveModalPresentation: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController?
            .presentedViewController != nil
    }

    private func waitUntilModalDismissedThen(_ action: @escaping @MainActor () -> Void) {
        backupPresentationTask?.cancel()
        backupPresentationTask = Task { @MainActor in
            // Let SwiftUI/UIKit finish dismissing UIDocumentPickerViewController or the previous sheet
            // (especially on iOS 16 where overlapping presentations are silently dropped).
            try? await Task.sleep(nanoseconds: 180_000_000)
            for _ in 0..<24 {
                if Task.isCancelled { return }
                if activeSheet == nil && !Self.hasActiveModalPresentation { break }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            guard !Task.isCancelled else { return }
            action()
        }
    }

    private func presentSheetWhenReady(_ sheet: ActiveSheet) {
        waitUntilModalDismissedThen {
            activeSheet = sheet
        }
    }

    private func scheduleBackupImportPresentation() {
        guard activeSheet == nil, deferredBackupImport != nil else { return }
        waitUntilModalDismissedThen {
            guard activeSheet == nil, let outcome = deferredBackupImport else { return }
            deferredBackupImport = nil
            switch outcome {
            case .success(.needsPassword(let encryptedData)):
                pendingDecryptedPreview = nil
                activeSheet = .encryptedBackup(UUID(), encryptedData)
            case .success(.ready(let preview)):
                presentImportPreview(preview)
            case .failure(let error):
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func presentImportPreview(_ preview: UnifiedBackupPreview) {
        if !preview.wasEncrypted && preview.accountEntries.isEmpty && preview.deviceGUID == nil && !preview.hasStoreProofs {
            waitUntilModalDismissedThen {
                pendingBackup = preview.data
            }
        } else {
            backupConflictPolicy = .skipExisting
            restoreDeviceIdentity = preview.deviceGUID != nil || preview.hasStoreProofs
            presentSheetWhenReady(.backupPreview(UUID(), preview))
        }
    }

    /// Checks every source at once, enabled or not, and shows each result
    /// under its row as it arrives.
    private func checkSources() {
        let sources = store.settings.versionSources
        UX.feedback()
        for source in sources { sourceChecks[source.id] = .checking }
        for source in sources {
            Task {
                let result: SourceCheckState
                do {
                    let check = try await VersionService.check(source)
                    result = .available(versions: check.versions, seconds: check.seconds)
                } catch { result = .unavailable(error.localizedDescription) }
                sourceChecks[source.id] = result
            }
        }
    }
}

enum SourceCheckState: Equatable {
    case checking
    case available(versions: Int, seconds: Double)
    case unavailable(String)
}

/// One line under a version source: whether it answered, and how.
struct SourceCheckLabel: View {
    let state: SourceCheckState
    var body: some View {
        Group {
            switch state {
            case .checking:
                Label("正在检测…", systemImage: "clock").foregroundStyle(UX.Palette.secondaryText)
            case .available(let versions, let seconds):
                Label("可用 · \(versions) 个版本 · \(String(format: "%.1f", seconds)) 秒", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(UX.Semantic.positiveText)
            case .unavailable(let reason):
                Label("不可用：\(reason)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(UX.Semantic.warningText).lineLimit(2)
            }
        }
        .font(UX.Fonts.capsule)
        .accessibilityIdentifier("settings.sourceCheckResult")
    }
}

struct VersionSourceEditor: View {
    @Binding var source: VersionSource
    var body: some View {
        Form {
            Section("来源设置") {
                Toggle("启用", isOn: $source.enabled)
                TextField("来源名称", text: $source.name)
                TextField("接口地址，用 {id} 或 {appId} 代表 App ID", text: $source.urlTemplate)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("列表字段名（可留空）", text: $source.containerKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("倒序显示", isOn: $source.reverse)
            }
            Section("接口格式") {
                Text("[{\"external_identifier\":\"123\",\"bundle_version\":\"1.0\"}]")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text("若返回 {\"data\":[…]}，列表容器键填写 data。")
                    .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
            }
        }.navigationTitle(source.name).navigationBarTitleDisplayMode(.inline)
    }
}

struct AddVersionSourceView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss
    @State private var source = VersionSource(name: AppText.text("新来源"), urlTemplate: "https://", containerKey: "data", reverse: false)
    @State private var error: String?
    var body: some View {
        NavigationStack {
            VersionSourceEditor(source: $source)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            guard !source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                  source.url(for: "123") != nil else { error = AppText.text("请填写名称，以及包含 {id} 或 {appId} 的 https 接口地址"); return }
                            store.settings.versionSources.append(source); dismiss()
                        }
                    }
                }
                .alert("无法添加", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("好", role: .cancel) { error = nil }
                } message: { Text(error ?? "") }
        }
    }
}
