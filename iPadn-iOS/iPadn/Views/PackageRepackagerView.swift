import SwiftUI

/// Lightweight IPA trimming and Info.plist customization tool for unencrypted / decrypted packages.
struct PackageRepackagerView: View {
    let sourceURL: URL
    var displayName: String
    var iconURL: URL? = nil

    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager

    @State private var summary: PackageRepackagerService.Summary?
    @State private var loadError: String?
    @State private var options = PackageRepackagerService.Options()
    @State private var showingIconPicker = false
    @State private var loadingPickedIcon = false
    @State private var customIconPreview: UIImage?
    @State private var running = false
    @State private var progressValue: Double = 0
    @State private var progressText = ""
    @State private var result: PackageRepackagerService.Result?
    @State private var runError: String?
    @State private var presentation: PackageFilePresentation?
    @State private var importedToLibrary = false
    @State private var workTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    if let customIconPreview {
                        Image(uiImage: customIconPreview)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 54, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
                    } else {
                        AppIcon(url: iconURL, size: 54)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: summary?.displayName ?? displayName)
                            .font(UX.Fonts.bodySemibold)
                            .lineLimit(1)
                        if let summary {
                            let meta = [
                                summary.version.isEmpty ? "" : "v\(summary.version)",
                                summary.sourceBytes > 0 ? summary.sourceBytes.byteLabel : ""
                            ].filter { !$0.isEmpty }.joined(separator: " · ")
                            if !meta.isEmpty {
                                Text(verbatim: meta)
                                    .font(UX.Fonts.note.monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                            }
                            if !summary.bundleID.isEmpty {
                                Text(verbatim: summary.bundleID)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(UX.Palette.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if let loadError {
                Section { InlineIssue(message: loadError) }
            } else if let summary {
                Section {
                    Toggle(isOn: $options.removeExtensions) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("移除应用扩展（PlugIns）")
                            Text(summary.extensionCount > 0
                                 ? AppText.text("共 \(summary.extensionCount) 个扩展（约 \(summary.extensionBytes.byteLabel)），可节省免费个人签名 App ID 配额")
                                 : AppText.text("当前安装包不包含应用扩展"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running || summary.extensionCount == 0)
                    .accessibilityIdentifier("repack.remove-extensions")

                    Toggle(isOn: $options.removeWatchOrClip) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("移除 Watch 与 App Clip")
                            Text(summary.hasWatchOrClip
                                 ? AppText.text("约 \(summary.watchOrClipBytes.byteLabel)，移除后可缩减包体积")
                                 : AppText.text("当前安装包不包含 Watch 或 App Clip"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running || !summary.hasWatchOrClip)
                    .accessibilityIdentifier("repack.remove-watch")

                    Toggle(isOn: $options.enableFileSharing) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开启「文件」文档共享")
                            Text(summary.fileSharingEnabled
                                 ? AppText.text("此包已开启，勾选后将同时启用就地文档访问")
                                 : AppText.text("写入 UIFileSharingEnabled，自签安装后可在系统「文件」中访问文稿目录"))
                                .font(UX.Fonts.capsule)
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running)
                    .accessibilityIdentifier("repack.file-sharing")
                } header: {
                    Text("精简与增强")
                }

                Section {
                    Toggle(isOn: $options.disableLiquidGlass) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("禁用 iOS 26 液态玻璃（兼容外观）")
                            Text(summary.liquidGlassDisabled
                                 ? AppText.text("此包已声明 UIDesignRequiresCompatibility")
                                 : AppText.text("写入 UIDesignRequiresCompatibility，修复旧版界面在 iOS 26/27 的毛玻璃错位"))
                                .font(UX.Fonts.capsule)
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running)
                    .accessibilityIdentifier("repack.disable-liquid-glass")

                    Toggle(isOn: $options.removeSupportedDevices) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("移除机型限制（UISupportedDevices）")
                            Text(summary.hasSupportedDevices
                                 ? AppText.text("移除设备白名单限制，便于在更多机型或 iPad 上安装")
                                 : AppText.text("当前安装包未设置机型限制"))
                                .font(UX.Fonts.capsule)
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running || !summary.hasSupportedDevices)
                    .accessibilityIdentifier("repack.remove-supported-devices")

                    Toggle(isOn: $options.enableIPadMultitasking) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("支持 iPad 分屏与多任务")
                            Text(summary.requiresFullScreen
                                 ? AppText.text("将 UIRequiresFullScreen 改为 false，解锁 iPad 分屏与台前调度")
                                 : AppText.text("写入 UIRequiresFullScreen = false，确保允许 iPad 分屏"))
                                .font(UX.Fonts.capsule)
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running)
                    .accessibilityIdentifier("repack.ipad-multitasking")

                    Toggle(isOn: $options.enableHighRefreshRate) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开启 120Hz 高刷新率支持")
                            Text(summary.highRefreshEnabled
                                 ? AppText.text("此包已声明 ProMotion 高刷新率")
                                 : AppText.text("写入 CADisableMinimumFrameDurationOnPhone，在支持 ProMotion 的设备上启用高刷"))
                                .font(UX.Fonts.capsule)
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    .disabled(running)
                    .accessibilityIdentifier("repack.high-refresh")
                } header: {
                    Text("兼容与显示")
                }

                Section {
                    HStack(spacing: 12) {
                        Button {
                            UX.tapLight()
                            showingIconPicker = true
                        } label: {
                            HStack(spacing: 8) {
                                if loadingPickedIcon {
                                    ProgressView().controlSize(.small)
                                }
                                Label(customIconPreview == nil ? "替换应用图标" : "更换已选图标", systemImage: "app.badge")
                            }
                        }
                        .disabled(running || loadingPickedIcon)
                        .accessibilityIdentifier("repack.pick-icon")
                        Spacer(minLength: 4)
                        if customIconPreview != nil {
                            Button("清除", role: .destructive) {
                                UX.tapLight()
                                customIconPreview = nil
                                options.customIconData = nil
                            }
                            .font(UX.Fonts.value)
                            .buttonStyle(.borderless)
                            .disabled(running || loadingPickedIcon)
                        }
                    }
                    LabeledContent("显示名称") {
                        TextField(summary.displayName, text: $options.customDisplayName)
                            .multilineTextAlignment(.trailing)
                            .disabled(running)
                    }
                    LabeledContent("Bundle ID") {
                        TextField(summary.bundleID, text: $options.customBundleID)
                            .font(.system(size: 13, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(running)
                    }
                    LabeledContent("版本号") {
                        TextField(summary.version.isEmpty ? "1.0" : summary.version, text: $options.customVersion)
                            .font(.body.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(running)
                    }
                    LabeledContent("构建号") {
                        TextField(summary.buildVersion.isEmpty ? "1" : summary.buildVersion, text: $options.customBuildVersion)
                            .font(.body.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(running)
                    }
                    LabeledContent("最低系统") {
                        TextField(summary.minimumOS.isEmpty ? "16.0" : summary.minimumOS, text: $options.customMinimumOS)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                            .disabled(running)
                    }
                } header: {
                    Text("自定义信息（留空保持不变）")
                } footer: {
                    Text("修改后将生成全新的未签名 IPA 副本，原始安装包不会被修改。生成的副本需使用签名工具重签后方可安装。")
                }

                if let runError {
                    Section { InlineIssue(message: runError) }
                }

                if running {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: progressValue)
                            HStack {
                                Text(verbatim: progressText.isEmpty ? AppText.text("正在处理…") : progressText)
                                    .font(UX.Fonts.note.monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                                Spacer()
                                Button("取消", role: .destructive) {
                                    workTask?.cancel()
                                }
                                .font(UX.Fonts.note)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Section {
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                startRepackage()
                            } label: {
                                Text("生成定制 IPA")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .frame(maxWidth: 420)
                            .disabled(!options.hasAnyModification)
                            .accessibilityIdentifier("repack.run")
                            Spacer(minLength: 0)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                }

                if let result {
                    Section {
                        LabeledContent("新文件名") {
                            Text(verbatim: result.outputFilename)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        LabeledContent("体积变化") {
                            let saved = result.sourceBytes - result.outputBytes
                            let delta = saved > 0 ? " (-\(saved.byteLabel))" : ""
                            Text(verbatim: "\(result.outputBytes.byteLabel)\(delta)")
                                .font(UX.Fonts.note.monospacedDigit())
                                .foregroundStyle(saved > 0 ? UX.Semantic.positiveText : .secondary)
                        }
                        if result.removedEntryCount > 0 {
                            LabeledContent("已移除条目") {
                                Text(verbatim: "\(result.removedEntryCount)")
                                    .monospacedDigit()
                                    .foregroundStyle(UX.Palette.secondaryText)
                            }
                        }
                        Button {
                            importResultIntoLibrary(result)
                        } label: {
                            Label(importedToLibrary ? "已导入到「下载」" : "导入到「下载」",
                                  systemImage: importedToLibrary ? "checkmark.circle.fill" : "tray.and.arrow.down")
                        }
                        .disabled(importedToLibrary)
                        .accessibilityIdentifier("repack.import-library")
                        Button("保存定制 IPA", systemImage: "folder") {
                            export(result, kind: .save)
                        }
                        Button("分享定制 IPA", systemImage: "square.and.arrow.up") {
                            export(result, kind: .share)
                        }
                        SideloadHandoffMenu(fileURL: result.outputURL, style: .formRow)
                    } header: {
                        Text("生成结果")
                    }
                }
            } else {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在分析安装包…").foregroundStyle(UX.Palette.secondaryText)
                    }
                }
            }
        }
        .toolPage()
        .navigationTitle("裁剪与定制 IPA")
        .navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardOnOutsideTap()
        .packageFilePresenter($presentation)
        .sheet(isPresented: $showingIconPicker) {
            PhotoLibraryImagePicker { provider in
                showingIconPicker = false
                guard let provider else { return }
                loadCustomIcon(from: provider)
            }
            .ignoresSafeArea()
        }
        .task(id: sourceURL) {
            let url = sourceURL
            do {
                summary = try await Task.detached(priority: .userInitiated) {
                    try PackageRepackagerService.inspect(url)
                }.value
            } catch {
                loadError = error.localizedDescription
            }
        }
        .onDisappear {
            workTask?.cancel()
            if let old = result?.outputURL.deletingLastPathComponent() {
                try? FileManager.default.removeItem(at: old)
            }
        }
    }

    private func loadCustomIcon(from provider: NSItemProvider) {
        guard !loadingPickedIcon else { return }
        loadingPickedIcon = true
        runError = nil
        Task {
            do {
                let data = try await PhotoLibraryImagePicker.loadImageData(
                    from: provider,
                    maxBytes: 25 * 1024 * 1024,
                    tooLargeError: ToolError.message(AppText.text("图片文件过大，请选择小于 25 MB 的图片。")),
                    unreadableError: ToolError.message(AppText.text("无法读取所选图片，请换一张重试。"))
                )
                guard let image = UIImage(data: data) else {
                    throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试。"))
                }
                await MainActor.run {
                    loadingPickedIcon = false
                    customIconPreview = image
                    options.customIconData = data
                    UX.feedback()
                }
            } catch {
                await MainActor.run {
                    loadingPickedIcon = false
                    runError = error.localizedDescription
                    UX.warning()
                }
            }
        }
    }

    private func startRepackage() {
        guard !running else { return }
        if let old = result?.outputURL.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: old)
        }
        result = nil
        runError = nil
        importedToLibrary = false
        running = true
        progressValue = 0
        progressText = AppText.text("正在准备…")
        let url = sourceURL
        let currentOptions = options
        workTask = Task {
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try PackageRepackagerService.repackage(sourceURL: url, options: currentOptions) { value, label in
                        Task { @MainActor in
                            progressValue = value
                            progressText = label
                        }
                    }
                }.value
                await MainActor.run {
                    running = false
                    result = output
                    UX.success()
                }
            } catch is CancellationError {
                await MainActor.run {
                    running = false
                    progressText = ""
                }
            } catch {
                await MainActor.run {
                    running = false
                    runError = error.localizedDescription
                    UX.error()
                }
            }
        }
    }

    private func importResultIntoLibrary(_ output: PackageRepackagerService.Result) {
        guard !importedToLibrary else { return }
        Task { @MainActor in
            do {
                try await manager.importFile(output.outputURL)
                FairPlayPresentation.shared.markFilesChanged()
                importedToLibrary = true
                UX.success()
                store.infoMessage = AppText.text("定制 IPA 已导入到「下载」")
            } catch {
                UX.error()
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func export(_ output: PackageRepackagerService.Result, kind: PackageFilePresentation.Kind) {
        Task { @MainActor in
            do {
                presentation = try await PackageFileActions.prepareAsync(output.outputURL, name: output.outputFilename, kind: kind)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
}
