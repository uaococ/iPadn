import SwiftUI

/// Everything a downloaded package declares, on one page.
struct PackageInfoView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    let file: URL
    /// The download it belongs to; other downloads of the same app can then
    /// be compared with it in Pro mode.
    var job: DownloadJob? = nil
    /// Set when opened from the decrypted list: the card above 概览 is
    /// then the decrypted-list card instead of the download card.
    var decryptRecord: DecryptRecord? = nil
    /// Set from the downloads list: jump to the store detail page.
    var onViewStoreApp: (() -> Void)? = nil
    @State private var info: PackageInfo?
    @State private var issue: String?
    @State private var extractingIcon = false
    @State private var iconShare: SharedFile?
    @State private var iconError: String?


    var body: some View {
        Form {
            if let job {
                Section {
                    DownloadJobCard(jobID: job.id, fallback: job)
                    if let onViewStoreApp {
                        Button {
                            UX.tapLight()
                            onViewStoreApp()
                        } label: {
                            Label("查看应用详情", systemImage: "arrow.up.right.square")
                        }
                        .accessibilityIdentifier("download.detail.open-app")
                    }
                }
            } else if let decryptRecord {
                Section { DecryptProductRow(record: decryptRecord) }
            }
            if let info {
                Section("概览") {
                    LabeledContent("客户端") {
                        HStack(spacing: 6) {
                            PlatformGlyph(platform: info.platformKey, size: 14)
                            Text(verbatim: PlatformGlyph.displayName(for: info.platformKey))
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    row("Bundle ID", info.bundleID, monospaced: true)
                    row("绑定账号", PackageService.boundAccount(of: file) ?? AppText.text("无"), small: true)
                    if let marketing = job?.resolvedMarketingVersion, !marketing.isEmpty, marketing != info.version {
                        row("商店版本", marketing)
                        row("包内版本", info.version)
                    } else {
                        row("版本", info.version)
                    }
                    row("构建号", info.build)
                    if let extID = job?.resolvedExternalVersionID {
                        row("商店版本 ID", extID, monospaced: true)
                    }
                    row("最低系统", info.formattedMinimumOS)
                    row("编译 SDK", info.formattedSDK)
                    row("Xcode 版本", info.formattedXcode)
                    row("适用设备", info.devices)
                    if let profile = info.embeddedProfile {
                        LabeledContent("签名描述文件") {
                            VStack(alignment: .trailing, spacing: 2) {
                                if let exp = profile.expirationDate {
                                    let expired = exp.timeIntervalSinceReferenceDate < Date().timeIntervalSinceReferenceDate
                                    Text(exp.formatted(date: .abbreviated, time: .omitted))
                                        .font(.body.monospacedDigit())
                                        .foregroundStyle(expired ? UX.Semantic.dangerText : .secondary)
                                }
                                let meta = [profile.teamName, profile.teamID].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !meta.isEmpty {
                                    Text(verbatim: meta)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(UX.Palette.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    if !info.languages.isEmpty {
                        NavigationLink {
                            List(info.languages, id: \.self) { code in
                                LabeledContent(Locale.current.localizedString(forIdentifier: code) ?? code, value: code)
                            }
                            .toolPage().navigationTitle("支持的语言").navigationBarTitleDisplayMode(.inline)
                        } label: {
                            LabeledContent("支持的语言") {
                                Text(verbatim: "\(info.languages.count)").monospacedDigit()
                            }
                        }
                    }
                }
                let permissions = PackageInfoService.groupedPermissions(info.permissions)
                Section {
                    if permissions.isEmpty {
                        Text("这个安装包没有声明需要用户授权的权限。").foregroundStyle(UX.Palette.secondaryText)
                    }
                    ForEach(permissions, id: \.name) { permission in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: permission.name)
                            ForEach(permission.reasons, id: \.self) { reason in
                                Text(verbatim: reason).font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    (Text("权限") + Text(verbatim: permissions.isEmpty ? "" : " · \(permissions.count)")).monospacedDigit()
                } footer: {
                    if !info.permissions.isEmpty { Text("说明文字由开发者填写，申请时系统会显示给你。") }
                }
                if !info.extensions.isEmpty {
                    Section {
                        ForEach(info.extensions) { item in
                            LabeledContent(item.name, value: PackageInfoService.extensionKind(item.point) ?? item.point)
                        }
                    } header: {
                        (Text("扩展") + Text(verbatim: " · \(info.extensions.count)")).monospacedDigit()
                    }
                }
                Section("其他") {
                    LabeledContent("Apple Watch 版", value: info.hasWatchApp ? AppText.text("包含") : AppText.text("不包含"))
                    LabeledContent("App Clip", value: info.hasAppClip ? AppText.text("包含") : AppText.text("不包含"))
                    LabeledContent("文件共享", value: info.fileSharingEnabled ? AppText.text("已开启") : AppText.text("未开启"))
                    LabeledContent("内置框架") {
                        Text(verbatim: "\(info.frameworks)").monospacedDigit()
                    }
                    if !info.backgroundModes.isEmpty {
                        LabeledContent("后台运行", value: info.backgroundModes
                            .map { PackageInfoService.backgroundModeName($0) ?? $0 }
                            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                            .joined(separator: AppText.text("、")))
                    }
                    if !info.urlSchemes.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("URL Scheme")
                            Text(verbatim: info.urlSchemes.joined(separator: "\n"))
                                .font(.system(size: 13, design: .monospaced)).foregroundStyle(UX.Palette.secondaryText).textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
                Section("检查与提取") {
                    Button {
                        extractIcon(info: info)
                    } label: {
                        HStack {
                            Label("提取高清应用图标", systemImage: "photo")
                            Spacer()
                            if extractingIcon { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(extractingIcon)
                    .accessibilityIdentifier("package-info.extract-icon")
                    if let iconError {
                        Text(verbatim: iconError)
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Semantic.warningText)
                    }
                    if !info.sizeBreakdown.isEmpty {
                        NavigationLink {
                            PackageSizeBreakdownView(info: info)
                        } label: {
                            LabeledContent {
                                Text(verbatim: info.uncompressedSize.byteLabel)
                                    .monospacedDigit()
                                    .foregroundStyle(UX.Palette.secondaryText)
                            } label: {
                                Label("体积占用分布", systemImage: "chart.pie")
                            }
                        }
                        .accessibilityIdentifier("package-info.size-breakdown")
                    }
                    if !info.rawInfoPlistXML.isEmpty {
                        NavigationLink {
                            PackageRawPlistView(xml: info.rawInfoPlistXML)
                        } label: {
                            Label("查看原始 Info.plist", systemImage: "doc.text")
                        }
                        .accessibilityIdentifier("package-info.raw-plist")
                    }
                }
                if let job, !otherVersions(of: job).isEmpty {
                    Section {
                        ForEach(otherVersions(of: job)) { other in
                            NavigationLink { compare(job, other) } label: {
                                // Several downloads can share a version number; the
                                // version ID and date tell them apart.
                                LabeledContent {
                                    Text(verbatim: other.createdAt.formatted(date: .abbreviated, time: .omitted))
                                        .monospacedDigit()
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: AppText.text("与版本 \(other.app.version.isEmpty ? "–" : other.app.version) 对比"))
                                            .monospacedDigit()
                                        if let id = other.app.externalVersionID, !id.isEmpty {
                                            Text(verbatim: AppText.text("版本 ID \(id)")).font(.caption.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText)
                                        }
                                    }
                                }
                            }
                            .accessibilityIdentifier("package-info.compare." + other.id.uuidString)
                        }
                    } header: { Text("版本对比") } footer: {
                        Text("对比两个已下载安装包的版本、权限、扩展、框架等变化。")
                    }
                }
            } else if let issue {
                Section { InlineIssue(message: issue) }
            } else {
                Section { HStack(spacing: 10) { ProgressView(); Text("正在读取…").foregroundStyle(UX.Palette.secondaryText) } }
            }
        }
        .toolPage().navigationTitle("安装包信息").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $iconShare) { shared in
            ShareSheet(items: [shared.url])
        }
        .task(id: file) {
            let url = file
            do { info = try await Task.detached(priority: .userInitiated) { try PackageInfoService.read(url) }.value }
            catch { issue = error.localizedDescription }
        }
    }

    private func extractIcon(info: PackageInfo) {
        guard !extractingIcon else { return }
        extractingIcon = true
        iconError = nil
        let ipaURL = file
        let fallbackURL = job.flatMap { manager.packageIconURL($0) }
        let stem = PackageService.safeName(info.name.isEmpty ? file.deletingPathExtension().lastPathComponent : info.name)
        Task { @MainActor in
            defer { extractingIcon = false }
            do {
                let outputURL: URL? = try await Task.detached(priority: .userInitiated) {
                    let pngData: Data?
                    if let extracted = try PackageIconService.fullResolutionPNG(from: ipaURL) {
                        pngData = extracted
                    } else if let fallbackURL, let cached = try? Data(contentsOf: fallbackURL), !cached.isEmpty {
                        pngData = cached
                    } else {
                        pngData = nil
                    }
                    guard let pngData else { return nil }
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ExtractedIcons", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let target = folder.appendingPathComponent("\(stem)_icon.png")
                    try pngData.write(to: target, options: .atomic)
                    return target
                }.value
                if let outputURL {
                    UX.success()
                    iconShare = SharedFile(url: outputURL)
                } else {
                    UX.error()
                    iconError = AppText.text("此安装包仅包含编译后的资源目录（Assets.car），未找到可直接提取的 PNG 图标。")
                }
            } catch {
                UX.error()
                iconError = error.localizedDescription
            }
        }
    }

    /// Other finished downloads of the same app.
    private func otherVersions(of job: DownloadJob) -> [DownloadJob] {
        manager.jobs.filter {
            $0.id != job.id && $0.status == .completed && $0.rawFormat == nil
                && !$0.app.bundleID.isEmpty && $0.app.bundleID == job.app.bundleID && manager.fileURL($0) != nil
        }
    }

    /// Older on the left, newer on the right.
    @ViewBuilder private func compare(_ job: DownloadJob, _ other: DownloadJob) -> some View {
        if let otherFile = manager.fileURL(other) {
            let mine = (version: job.app.version, file: file), theirs = (version: other.app.version, file: otherFile)
            if VersionOrder.isNewer(job.app.version, than: other.app.version) {
                PackageCompareView(older: theirs, newer: mine)
            } else {
                PackageCompareView(older: mine, newer: theirs)
            }
        }
    }

    @ViewBuilder private func row(_ title: LocalizedStringKey, _ value: String, monospaced: Bool = false, small: Bool = false) -> some View {
        if !value.isEmpty {
            LabeledContent(title) {
                Text(verbatim: value).font(small ? .caption.monospacedDigit() : monospaced ? .footnote.monospaced() : .body.monospacedDigit())
                    .foregroundStyle(UX.Palette.secondaryText).textSelection(.enabled).lineLimit(1).minimumScaleFactor(small ? 1.0 : 0.7)
            }
        }
    }
}

/// Fast inline rows showing an IPA's build SDK and Xcode version off the main thread.
struct PackageBuildInfoRows: View {
    let file: URL
    var preloaded: QuickBuildInfo? = nil
    var preloadedReady: Bool = false
    @State private var buildInfo: QuickBuildInfo?
    @State private var loaded = false

    private var effectiveInfo: QuickBuildInfo? { preloaded ?? buildInfo }
    private var effectiveLoaded: Bool { preloaded != nil || preloadedReady || loaded }

    var body: some View {
        Group {
            if let info = effectiveInfo {
                if !info.sdk.isEmpty {
                    LabeledContent("编译 SDK") {
                        Text(verbatim: info.sdk)
                            .monospacedDigit()
                            .foregroundStyle(UX.Palette.secondaryText)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .accessibilityIdentifier("package.build-sdk")
                }
                if !info.xcode.isEmpty {
                    LabeledContent("Xcode 版本") {
                        Text(verbatim: info.xcode)
                            .monospacedDigit()
                            .foregroundStyle(UX.Palette.secondaryText)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .accessibilityIdentifier("package.build-xcode")
                }
            } else if !effectiveLoaded {
                LabeledContent("编译 SDK", value: "…")
            }
        }
        .task(id: file) {
            guard preloaded == nil && !preloadedReady else { return }
            loaded = false
            let url = file
            let result = await Task.detached(priority: .utility) {
                PackageInfoService.quickBuildInfo(url)
            }.value
            if !Task.isCancelled {
                buildInfo = result
                loaded = true
            }
        }
    }
}

private struct PackageSizeBreakdownView: View {
    let info: PackageInfo

    private var total: Int64 { max(info.uncompressedSize, 1) }

    var body: some View {
        List {
            Section {
                LabeledContent("安装包体积（压缩后）") {
                    Text(verbatim: info.packageSize.byteLabel).monospacedDigit().foregroundStyle(UX.Palette.secondaryText)
                }
                LabeledContent("解包后总大小") {
                    Text(verbatim: info.uncompressedSize.byteLabel).monospacedDigit().foregroundStyle(UX.Palette.secondaryText)
                }
            } header: {
                Text("总览")
            }

            Section("分类占比") {
                ForEach(info.sizeBreakdown) { category in
                    let ratio = min(max(Double(category.uncompressedBytes) / Double(total), 0), 1)
                    let percent = Int((ratio * 100).rounded())
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: category.title)
                                .font(UX.Fonts.bodyMedium)
                            Spacer(minLength: 8)
                            Text(verbatim: "\(category.uncompressedBytes.byteLabel) (\(percent)%)")
                                .font(UX.Fonts.note.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color(.tertiarySystemFill))
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.85))
                                    .frame(width: max(4, proxy.size.width * ratio))
                            }
                        }
                        .frame(height: 6)
                        Text("\(category.fileCount) 个文件 · 压缩后 \(category.compressedBytes.byteLabel)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(UX.Palette.secondaryText)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !info.largestFiles.isEmpty {
                Section("体积最大的文件") {
                    ForEach(info.largestFiles) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: (item.path as NSString).lastPathComponent)
                                    .font(UX.Fonts.body)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text(verbatim: item.uncompressedBytes.byteLabel)
                                    .font(.footnote.weight(.medium).monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                            }
                            Text(verbatim: item.path)
                                .font(.caption.monospaced())
                                .foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .toolPage()
        .navigationTitle("体积占用分布")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PackageRawPlistView: View {
    let xml: String
    @State private var query = ""
    @State private var copied = false

    private var displayedText: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PackageRawPlistView.truncated(xml)
        }
        let lines = xml.split(separator: "\n", omittingEmptySubsequences: false)
        var matched: [String] = []
        for idx in lines.indices where lines[idx].localizedCaseInsensitiveContains(trimmed) {
            let start = max(0, idx - 1)
            let end = min(lines.count - 1, idx + 1)
            let block = lines[start...end].map(String.init).joined(separator: "\n")
            if matched.last != block { matched.append(block) }
            if matched.count >= 80 { break }
        }
        if matched.isEmpty { return AppText.text("没有找到匹配的内容。") }
        return matched.joined(separator: "\n---\n")
    }

    private static func truncated(_ raw: String) -> String {
        let limit = 40_000
        guard raw.count > limit else { return raw }
        return String(raw.prefix(limit)) + AppText.text("\n\n…（仅显示前 \(limit) 个字符，可搜索关键字或复制完整原文）")
    }

    var body: some View {
        ScrollView {
            Text(verbatim: displayedText)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .background(UX.Palette.pageBackground)
        .toolPage()
        .navigationTitle("Info.plist")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索键名或值")
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                Button {
                    UIPasteboard.general.string = xml
                    copied = true
                    UX.feedback()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copied = false
                    }
                } label: {
                    CopyFeedbackIcon(copied: copied, font: .body, idleColor: .accentColor)
                }
                .accessibilityLabel("复制 Info.plist")
            }
        }
    }
}
