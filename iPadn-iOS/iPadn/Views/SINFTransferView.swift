import SwiftUI
import UniformTypeIdentifiers

/// Manages imported `FPSENR2` (v2) FairPlay enrollment models for offline SINF transfer.
struct FairPlayModelManagerView: View {
    @ObservedObject private var modelStore = FairPlayModelStore.shared
    @EnvironmentObject private var store: ToolStore

    private enum ActiveSheet: Identifiable {
        case picker
        var id: Int { 0 }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var pendingImportData: Data?
    @State private var pendingImportDefaultLabel = ""
    @State private var importLabelInput = ""
    @State private var showingLabelPrompt = false
    @State private var renamingModel: FairPlayModelRecord?
    @State private var renameInput = ""
    @State private var deletingModel: FairPlayModelRecord?

    var body: some View {
        Form {
            Section {
                if modelStore.models.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("尚未导入任何 SINF 授权模型")
                            .font(.subheadline.weight(.medium))
                        Text("导入源账号与目标账号的 FPSENR2 模型（.bin）后，即可在原始 IPA 详情页一键转移 SINF 授权。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(modelStore.models) { model in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: model.label)
                                    .font(.body.weight(.medium))
                                Spacer()
                                Text(verbatim: model.selectorSummary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: AppText.text("指纹 \(model.identityFingerprint) · \(model.importedAt.formatted(date: .abbreviated, time: .shortened))"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("删除", role: .destructive) {
                                deletingModel = model
                            }
                            Button("重命名") {
                                renamingModel = model
                                renameInput = model.label
                            }
                            .tint(.orange)
                        }
                        .contextMenu {
                            Button("重命名", systemImage: "pencil") {
                                renamingModel = model
                                renameInput = model.label
                            }
                            Button("删除模型", systemImage: "trash", role: .destructive) {
                                deletingModel = model
                            }
                        }
                    }
                }
                Button {
                    activeSheet = .picker
                } label: {
                    Label("导入 FPSENR2 模型（.bin）", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("已导入的账号模型")
            } footer: {
                Text("模型文件仅加密存放在本机应用受保护目录，不会参与 iCloud 或电脑备份。左滑条目可重命名或删除。")
            }

            Section {
                DisclosureGroup("使用前提与提取说明") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. 未越狱 iPhone 沙盒无法直接读取系统 FairPlay 密钥，需先在登录过对应 Apple 账号的 M 系列 Mac（Apple Silicon）或旧版越狱设备上使用开源工具 unfairplay 提取一次 FPSENR2（4184 字节）模型文件：")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text(verbatim: "sudo ./unfairplay setup --app /Applications/App.app")
                            .font(.caption.monospaced())
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .textSelection(.enabled)
                        Text("2. 将源账号与目标账号各自的 model.bin 导入本页后，后续转移完全在 iPhone 离线完成，无需再连电脑，也不需要 App Group 权限。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("3. 转移仅替换 SC_Info 授权并移除源账号 iTunesMetadata.plist，保留 100% 苹果原版代码签名与权限；目标账号需在本机系统 App Store 登录过一次即可直接原生安装运行。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("前置条件")
            }
        }
        .toolPage()
        .navigationTitle("SINF 授权模型")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .picker:
                DocumentImportPicker(contentTypes: [.data, .item]) { urls in
                    activeSheet = nil
                    guard let picked = urls.first else { return }
                    handlePickedFile(picked)
                }
                .ignoresSafeArea()
            }
        }
        .alert("设置账号备注名", isPresented: $showingLabelPrompt) {
            TextField("例如：美区主号 / 国区账号", text: $importLabelInput)
            Button("取消", role: .cancel) {
                pendingImportData = nil
            }
            Button("导入") {
                commitPendingImport()
            }
        } message: {
            Text("备注名仅用于在转移 SINF 时区分不同 Apple 账号模型。")
        }
        .alert("重命名模型", isPresented: Binding(get: { renamingModel != nil }, set: { if !$0 { renamingModel = nil } })) {
            TextField("账号备注名", text: $renameInput)
            Button("取消", role: .cancel) { renamingModel = nil }
            Button("保存") {
                if let target = renamingModel {
                    do {
                        try modelStore.rename(target, to: renameInput)
                        store.infoMessage = AppText.text("已更新模型备注名")
                    } catch {
                        store.errorMessage = error.localizedDescription
                    }
                }
                renamingModel = nil
            }
        }
        .actionConfirmation(
            isPresented: Binding(get: { deletingModel != nil }, set: { if !$0 { deletingModel = nil } }),
            title: "删除此 SINF 模型？",
            message: "将从本机受保护目录永久移除该 FPSENR2 模型文件，后续如需使用可重新导入。",
            confirmTitle: "删除模型"
        ) {
            if let target = deletingModel {
                do {
                    try modelStore.remove(target)
                    store.infoMessage = AppText.text("已删除 SINF 模型")
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
            deletingModel = nil
        }
    }

    private func handlePickedFile(_ url: URL) {
        let defaultName = url.deletingPathExtension().lastPathComponent
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: url,
                        maxBytes: 64 * 1024,
                        tooLargeError: FairPlayEnrollmentModel.ValidationError.invalidSize(64 * 1024 + 1)
                    )
                }.value
                let parsed = try FairPlayEnrollmentModel(data: data)
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled else { return }
                pendingImportData = data
                pendingImportDefaultLabel = defaultName.isEmpty ? "Account 0x\(parsed.userIDHex)" : defaultName
                importLabelInput = pendingImportDefaultLabel
                showingLabelPrompt = true
            } catch {
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled else { return }
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func commitPendingImport() {
        guard let data = pendingImportData else { return }
        let label = importLabelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = label.isEmpty ? pendingImportDefaultLabel : label
        pendingImportData = nil
        do {
            let saved = try modelStore.importModel(data: data, label: finalLabel)
            UX.feedback()
            store.infoMessage = AppText.text("已导入模型：\(saved.label)（\(saved.selectorSummary)）")
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }
}

/// Transfers an encrypted IPA's FairPlay SINF license from one enrolled Apple account
/// (`source-model.bin`) to another (`destination-model.bin`) while keeping Apple's
/// original Mach-O binaries and code signature byte-for-byte intact.
struct SINFTransferView: View {
    let sourceURL: URL
    var displayName: String? = nil
    var iconURL: URL? = nil

    @ObservedObject private var modelStore = FairPlayModelStore.shared
    @EnvironmentObject private var store: ToolStore

    @State private var inspecting = true
    @State private var inspection: SINFTransferService.IPAInspection?
    @State private var inspectError: String?
    @State private var sourceModelID: UUID?
    @State private var destModelID: UUID?
    @State private var running = false
    @State private var progressFraction: Double = 0
    @State private var progressDetail = ""
    @State private var outcome: SINFTransferService.TransferOutcome?
    @State private var transferError: String?
    @State private var presentation: PackageFilePresentation?
    @State private var installJob: DownloadJob?

    private var selectedSourceModel: FairPlayModelRecord? {
        modelStore.models.first { $0.id == sourceModelID }
    }

    private var destinationCandidates: [FairPlayModelRecord] {
        modelStore.models.filter { $0.id != sourceModelID }
    }

    private var selectedDestModel: FairPlayModelRecord? {
        destinationCandidates.first { $0.id == destModelID }
    }

    private var canRunTransfer: Bool {
        !running && inspection != nil && selectedSourceModel != nil && selectedDestModel != nil
    }

    var body: some View {
        Form {
            sourceSection
            if inspection != nil {
                modelsSection
                actionSection
            }
            if let outcome {
                resultSection(outcome)
            }
            overviewSection
        }
        .toolPage()
        .navigationTitle("转移 SINF 授权")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: sourceURL) {
            await inspectSource()
        }
        .compatibleOnChange(of: modelStore.models) { _ in
            reconcileSelections()
        }
        .packageFilePresenter($presentation)
        .sheet(item: $installJob) { job in
            if let outURL = outcome?.outputURL {
                PackageInstallationView(
                    job: job,
                    packageFileURL: outURL,
                    packageIconURL: iconURL,
                    isTestFlight: false,
                    supportsUpdateBlocking: false
                )
            }
        }
    }

    private var sourceSection: some View {
        Section("源安装包") {
            if inspecting {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取源 SINF 授权信息…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let inspection {
                LabeledContent("应用", value: displayName ?? inspection.appName)
                if !inspection.version.isEmpty {
                    LabeledContent("版本", value: inspection.version)
                }
                LabeledContent("源 SINF 选择器") {
                    Text(verbatim: inspection.selector.summary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("授权条目", value: "\(inspection.sinfPathsInArchive.count)")
            } else {
                Label(inspectError ?? AppText.text("无法读取该 IPA 的 SINF 授权"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var modelsSection: some View {
        Section {
            if modelStore.models.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("尚未导入 FPSENR2 账号模型")
                        .font(.subheadline.weight(.medium))
                    Text("需要先导入源账号与目标账号的 FPSENR2 模型（.bin）才能执行授权转移。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            } else {
                if let inspection, let matched = modelStore.matchingModel(userID: inspection.selector.userID, keyIndex: inspection.selector.keyIndex) {
                    LabeledContent("源账号模型") {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(verbatim: matched.label)
                                .foregroundStyle(.primary)
                        }
                    }
                } else if let inspection {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("未找到匹配的源账号模型", systemImage: "exclamationmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                        Text(verbatim: AppText.text("此安装包需要 \(inspection.selector.summary) 对应的 FPSENR2 模型。"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                if !destinationCandidates.isEmpty {
                    Picker("目标账号模型", selection: $destModelID) {
                        ForEach(destinationCandidates) { item in
                            Text(verbatim: "\(item.label) (\(item.selectorSummary))")
                                .tag(Optional(item.id))
                        }
                    }
                    .disabled(running)
                } else {
                    Text("请再导入至少一个目标账号的 FPSENR2 模型。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                FairPlayModelManagerView()
            } label: {
                Label("管理 / 导入 SINF 模型", systemImage: "key.horizontal")
            }
            .disabled(running)
        } header: {
            Text("账号模型匹配")
        } footer: {
            Text("转移过程不修改任何二进制密文页，完整保留苹果原版签名，并自动移除源账号 iTunesMetadata.plist 与 META-INF。")
        }
    }

    private var overviewSection: some View {
        Section {
            DisclosureGroup("什么是 SINF 授权转移？") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("• 免越狱、免证书、免重签，将源账号下载的本地加密 IPA 中的 SC_Info FairPlay 授权离线转移给目标账号，以便目标账号直接原生安装运行。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("• 仅作用于本地 IPA 副本并移除源账号元数据，不会迁移 Apple 服务器上的已购记录，也不影响源账号继续正常下载或使用该应用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("• 需先使用开源工具 unfairplay（M 系列 Mac 或旧版越狱设备）为源账号与目标账号各提取一次 model.bin 并导入，之后即可在 iPhone 离线完成转移。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var actionSection: some View {
        Section {
            if running {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: progressFraction)
                    Text(verbatim: progressDetail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    startTransfer()
                } label: {
                    Text("开始转移 SINF 授权")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canRunTransfer)
            }

            if let transferError {
                Label(transferError, systemImage: "xmark.octagon.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private func resultSection(_ outcome: SINFTransferService.TransferOutcome) -> some View {
        Section {
            Label("SINF 授权已成功转移并通过双向自校验", systemImage: "checkmark.seal.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
            LabeledContent("目标选择器") {
                Text(verbatim: outcome.destinationSelector.summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            LabeledContent("输出大小", value: "\(outcome.outputBytes.byteLabel) · \(String(format: "%.1fs", outcome.elapsed))")
            Button {
                let app = StoreApp(
                    id: UUID().uuidString,
                    name: displayName ?? outcome.appName,
                    bundleID: outcome.bundleID,
                    version: outcome.version,
                    size: outcome.outputBytes,
                    minimumOS: ""
                )
                installJob = DownloadJob(app: app, localFilename: outcome.outputURL.lastPathComponent)
            } label: {
                Label("安装到本机", systemImage: "square.and.arrow.down")
            }
            Button {
                export(outcome.outputURL, kind: .save)
            } label: {
                Label("保存到文件", systemImage: "folder")
            }
            Button {
                export(outcome.outputURL, kind: .share)
            } label: {
                Label("分享转移后的 IPA", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("转移结果")
        } footer: {
            Text("产物已保存到「应用包 › 原始 IPA」。若目标账号已在系统 App Store 登录过一次，安装后可直接打开，无需重签。")
        }
    }

    private func inspectSource() async {
        inspecting = true
        inspectError = nil
        let targetURL = sourceURL
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try SINFTransferService.inspectIPA(targetURL)
            }.value
            inspection = result
            reconcileSelections()
        } catch {
            inspection = nil
            inspectError = error.localizedDescription
        }
        inspecting = false
    }

    private func reconcileSelections() {
        guard let inspection else { return }
        if let matched = modelStore.matchingModel(userID: inspection.selector.userID, keyIndex: inspection.selector.keyIndex) {
            sourceModelID = matched.id
        } else {
            sourceModelID = nil
        }
        let candidates = modelStore.models.filter { $0.id != sourceModelID }
        if destModelID == nil || !candidates.contains(where: { $0.id == destModelID }) {
            destModelID = candidates.first?.id
        }
    }

    private func startTransfer() {
        guard let srcRecord = selectedSourceModel,
              let dstRecord = selectedDestModel else { return }
        running = true
        transferError = nil
        outcome = nil
        progressFraction = 0.02
        progressDetail = AppText.text("正在加载账号模型…")

        let url = sourceURL
        let dstLabel = dstRecord.label
        Task {
            do {
                let srcModel = try modelStore.loadModel(srcRecord)
                let dstModel = try modelStore.loadModel(dstRecord)
                let result = try await Task.detached(priority: .userInitiated) {
                    try SINFTransferService.transferIPA(
                        sourceURL: url,
                        sourceModel: srcModel,
                        destinationModel: dstModel,
                        destinationLabel: dstLabel,
                        progress: { frac, msg in
                            Task { @MainActor in
                                progressFraction = frac
                                progressDetail = msg
                            }
                        }
                    )
                }.value
                running = false
                outcome = result
                FairPlayPresentation.shared.markFilesChanged()
                UX.feedback()
            } catch {
                running = false
                transferError = error.localizedDescription
                UX.warning()
            }
        }
    }

    private func export(_ file: URL, kind: PackageFilePresentation.Kind) {
        do {
            presentation = try PackageFileActions.prepare(file, name: file.lastPathComponent, kind: kind)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }
}
