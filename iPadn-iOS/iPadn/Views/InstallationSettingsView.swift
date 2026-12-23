import SwiftUI
import UniformTypeIdentifiers

struct InstallationSettingsView: View {
    // Encode the fragment explicitly because iOS 16 URL parsing requires it.
    static let helpURL = URL(string: "https://github.com/mengangs/ipadn#%E5%AE%89%E8%A3%85%E4%B8%8B%E8%BD%BD%E7%9A%84%E5%BA%94%E7%94%A8")

    @EnvironmentObject private var store: ToolStore
    @Environment(\.openURL) private var openURL
    @State private var deferredCertificateData: Data?
    @State private var deferredImportIssue: String?
    @State private var hasLocalProfile = false
    @State private var replacingCertificate = false
    @State private var password = ""
    @State private var certificateName = Self.notImported
    /// Stored value, not display text: the certificate is either present or not.
    nonisolated private static let notImported = "未导入"
    @State private var issue: String?
    @State private var busy = false
    /// Which action is running, shown with a spinner on its own row.
    @State private var working: Action?
    @State private var checkTask: Task<Void, Never>?
    @State private var checkGeneration = 0
    private enum Action { case create, profile, connection }
    /// What the file picker is importing.
    private enum ImportKind { case certificate, pairingFile }
    private enum ActiveSheet: Identifiable {
        case pairingGuide
        case installHelp
        case importFile(ImportKind)
        case certificatePassword(Data)

        var id: String {
            switch self {
            case .pairingGuide: return "pairing-guide"
            case .installHelp: return "install-help"
            case .importFile(.certificate): return "import-certificate"
            case .importFile(.pairingFile): return "import-pairing-file"
            case .certificatePassword: return "certificate-password"
            }
        }
    }
    @State private var activeSheet: ActiveSheet?
    @State private var hasRemotePairingFile = NativeInstaller.hasRemotePairingFile
    @State private var hasClassicPairingFile = NativeInstaller.hasClassicPairingFile
    private var hasPairingFile: Bool { hasRemotePairingFile || hasClassicPairingFile }
    private func refreshPairingState() {
        hasRemotePairingFile = NativeInstaller.hasRemotePairingFile
        hasClassicPairingFile = NativeInstaller.hasClassicPairingFile
    }
    @StateObject private var pairing = OnDevicePairing()
    @State private var connectionDiagnostic: NativeInstaller.ConnectionDiagnostic?
    @State private var certificateStatus: CertificateStatus = .checking
    @State private var certificateCheckTask: Task<Void, Never>?
    /// What the 本机证书 page shows in its status capsule, fed by the
    /// same check the old 检查证书 button ran.
    private enum CertificateStatus: Equatable {
        case checking, notImported, valid, untrusted, outdated
        case unavailable(String)
    }
    @ObservedObject private var loopback = LiveLoopbackMonitor.shared
    @Environment(\.scenePhase) private var scenePhase
    private var showingPairingGuide: Bool {
        if case .pairingGuide = activeSheet { return true }
        return false
    }
    private var showingCertificatePassword: Bool {
        if case .certificatePassword = activeSheet { return true }
        return false
    }
    private enum Method: Hashable { case native, automatic, localCertificate, proxy }
    private var method: Binding<Method> {
        Binding(get: {
            store.settings.usesNativeInstallation ? .native
                : store.settings.automaticInstallation ? .automatic
                : store.settings.localInstallation ? .localCertificate : .proxy
        }, set: { value in
            // The other choices are kept, so leaving native returns to them.
            store.settings.nativeInstallation = value == .native
            guard value != .native else { return }
            store.settings.automaticInstallation = value == .automatic
            if value != .automatic { store.settings.localInstallation = value == .localCertificate }
        })
    }
    /// Item 123: four setting rows instead of the segmented pills;
    /// tapping a row opens that method's page and selects it. The
    /// current method carries a checkmark.
    private var methodRows: [(value: Method, title: LocalizedStringKey, icon: String)] {
        var rows: [(value: Method, title: LocalizedStringKey, icon: String)] = [(.automatic, "一键安装", "bolt")]
        if NativeInstaller.isAvailable { rows.append((.native, "原生安装", "iphone")) }
        rows.append((.localCertificate, "本机证书", "lock.shield"))
        rows.append((.proxy, "代理服务", "network"))
        return rows
    }
    var body: some View {
        chrome(Form {
            Section {
                Toggle(isOn: $store.settings.autoInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("免确认安装")
                        Text("开启后点安装、获取、更新、下载都不再弹安装确认框，直接安装。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.auto-install")
                Toggle(isOn: $store.settings.deletePackageAfterInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("原生安装完成后自动删除安装包")
                        Text("仅在原生安装明确成功后自动清理对应下载安装包，节省空间；网页安装与解密导出包不会自动删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.delete-after-install")
            } footer: {
                Text("「免确认安装」开启后不再弹安装确认框：原生安装在后台直接安装（LocalDevVPN 需保持连接），其他安装方式只弹系统安装框。关闭时安装前先弹确认框。")
            }
            Section {
                ForEach(methodRows, id: \.value) { row in
                    NavigationLink {
                        methodPage(row.value, title: row.title)
                    } label: {
                        HStack {
                            Label(row.title, systemImage: row.icon)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            if method.wrappedValue == row.value {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(UX.tint)
                            }
                        }
                    }
                    .accessibilityIdentifier("installation.method.\(row.value)")
                }
            } header: { Text("安装方式") }
        })
    }


    /// One install method's own page (item 123). Opening it selects
    /// the method, exactly like tapping its old pill did.
    private func methodPage(_ selected: Method, title: LocalizedStringKey) -> some View {
        Form {
            if selected == .native {
                Section {
                    if !NativeInstaller.isSystemVersionSupported {
                        InlineIssue(message: AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。"))
                    }
                    Label("App Store 能识别并更新安装的应用", systemImage: "checkmark.seal")
                    Label("可以直接覆盖 App Store 安装的应用，数据保留", systemImage: "arrow.triangle.2.circlepath")
                    if OnDevicePairing.isSupported {
                        Button { UX.tapLight(); pairing.start(); activeSheet = .pairingGuide } label: {
                            actionLabel(hasRemotePairingFile ? "重新本机配对（回环）" : "本机配对（10.7.0.1 回环）", systemImage: "iphone.radiowaves.left.and.right", running: pairing.phase.isActive)
                        }
                        .disabled(pairing.phase.isActive).accessibilityIdentifier("installation.pair-on-device")
                    }
                    pairingRow(kind: .classic, title: "经典配对（免回环直连）", systemImage: "wifi",
                               has: hasClassicPairingFile, identifier: "installation.pairing-classic")
                    pairingRow(kind: .remote, title: "远程配对（10.7.0.1 回环）", systemImage: "link",
                               has: hasRemotePairingFile, identifier: "installation.pairing-remote")
                } header: { Text("原生安装") } footer: {
                    if !hasClassicPairingFile {
                        Text("免回环直连（Wi-Fi / 个人热点）需用电脑 USB 导出一次经典配对文件（如 JitterbugPair、idevicepair 或 pymobiledevice3）并点经典配对行的「导入」；本机 6 位码配对生成的是远程配对，仅用于 10.7.0.1 回环。两种配对可同时保留。")
                    } else if hasRemotePairingFile {
                        Text("已同时具备免回环直连与 10.7.0.1 回环双通道：连接 Wi-Fi 或开启个人热点时优先免回环直连，否则自动回退至本机回环。")
                    } else {
                        Text("已具备免回环直连能力（Wi-Fi / 个人热点）。如需在无 Wi-Fi 且未开热点时使用 10.7.0.1 回环，可再补充一次本机配对或导入远程配对文件。")
                    }
                }
                Section {
                    LabeledContent {
                        pairingCredentialBadge
                    } label: {
                        Label("配对凭证", systemImage: "key")
                    }
                    .accessibilityIdentifier("installation.pairing-credential-status")
                    // The status capsule probes the channel itself: with a
                    // classic pairing it verifies lockdownd answers over
                    // Wi-Fi / hotspot direct; otherwise it reports an
                    // external loopback tool (LocalDevVPN or a proxy tool).
                    // iPadn has no built-in VPN loopback.
                    LabeledContent {
                        liveLoopbackBadge
                    } label: {
                        Label(hasClassicPairingFile ? "本机通道" : "本机回环", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityIdentifier("installation.loopback-live-status")
                    Button { checkConnection(manual: true) } label: {
                        actionLabel(hasPairingFile ? "检查通道与连接" : "前置检查回环",
                                    systemImage: "checkmark.shield", action: .connection)
                    }
                    .foregroundStyle(.primary)
                    .disabled(busy || !NativeInstaller.isSystemVersionSupported)
                    .accessibilityIdentifier("installation.native-check")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let diag = connectionDiagnostic, !diag.isHealthy, !diag.title.isEmpty {
                            Text(verbatim: diag.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                            if !diag.summary.isEmpty {
                                Text(verbatim: diag.summary)
                            }
                        }
                        if let advice = diagnosticAdvice {
                            Text(verbatim: advice)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                Section {
                    Button { activeSheet = .installHelp } label: {
                        HStack {
                            Label("安装帮助", systemImage: "questionmark.circle")
                            Spacer()
                            DisclosureChevron()
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("installation.help")
                }
                if pairing.phase != .idle, !showingPairingGuide {
                    Section {
                        PairingStatusRow(phase: pairing.phase)
                        if pairing.phase.isActive {
                            Button("取消配对", role: .destructive) { pairing.cancel() }
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("installation.pairing-cancel")
                        }
                    }
                }
            } else if selected == .automatic {
                Section {
                    Label("无需描述文件或证书", systemImage: "checkmark.seal")
                    Label("安装包不会离开这台设备", systemImage: "iphone")
                } header: { Text("一键安装（推荐）") } footer: {
                    Text("安装时需要联网。安装完成前请勿退出 iPadn。使用代理工具时，请为 api.palera.in 添加直连（DIRECT）规则。")
                }
            } else if selected == .localCertificate {
                Section {
                    TextField("服务器地址", text: $store.settings.localInstallHost)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    LabeledContent("证书", value: certificateName == Self.notImported ? AppText.text("未导入") : certificateName)
                    Button {
                        if certificateName == Self.notImported { createLocalCertificate() }
                        else { replacingCertificate = true }
                    } label: { actionLabel("创建证书", systemImage: "lock.shield", action: .create) }
                    .disabled(busy).accessibilityIdentifier("installation.create-certificate")
                    if hasLocalProfile {
                        Button { installProfile() } label: {
                            actionLabel("安装描述文件", systemImage: "doc.badge.gearshape", action: .profile)
                        }
                        .disabled(busy).accessibilityIdentifier("installation.local-profile")
                    }
                    Button("导入证书", systemImage: "square.and.arrow.down") { activeSheet = .importFile(.certificate) }
                        .accessibilityIdentifier("installation.certificate")
                    Button { checkCertificate() } label: {
                        HStack {
                            Label("证书状态", systemImage: "checkmark.shield")
                            Spacer()
                            certificateBadge
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("installation.certificate-status")
                } header: { Text("本机证书") } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let advice = certificateAdvice {
                            Text(verbatim: advice)
                        }
                        Text("此证书仅用于本机 HTTPS 安装清单服务，并非企业签名或个人自签的 .p12 签名证书。首次使用直接点「创建证书」并安装描述文件，然后在「设置 › 通用 › 关于本机 › 证书信任设置」中开启信任即可。使用代理工具时，请为 ipadn.localtest.me 添加直连（DIRECT）规则。")
                    }
                }
            } else {
                Section {
                    TextField("清单服务地址", text: $store.settings.plistServer)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: { Text("代理服务") } footer: {
                    Text("适用于已配置 Surge、Loon 等代理规则的用户。")
                }
            }
        }.toolPage().navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if method.wrappedValue != selected { method.wrappedValue = selected }
                // Entering the native page checks the connection by itself;
                // there is no check button any more.
                if selected == .native && NativeInstaller.isSystemVersionSupported {
                    checkConnection(manual: false)
                }
                // Entering the certificate page checks by itself; the
                // capsule shows the result instead of an alert.
                if selected == .localCertificate {
                    checkCertificate()
                }
            }
            // Same alert/confirmation as the root page, attached here too:
            // attached only at the root they were covered by this pushed
            // page and appeared only after going back. Both share the same
            // state, so dismissing clears it and nothing presents twice.
            .actionConfirmation(isPresented: $replacingCertificate, title: "重新创建证书？", message: "需要重新安装并信任新的描述文件。", confirmTitle: "重新创建", destructive: false) { createLocalCertificate() }
            .alert("安装设置", isPresented: Binding(get: { issue != nil && !showingCertificatePassword }, set: { if !$0 { issue = nil } })) {
                Button("知道了", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
    }

    /// Sheets, alerts and lifecycle for the whole install-settings
    /// stack, attached at the root so they present over method pages.
    private func chrome<Content: View>(_ content: Content) -> some View {
        content.toolPage().navigationTitle("安装设置").navigationBarTitleDisplayMode(.inline)
            .task {
                let tryImportPairing = store.settings.usesNativeInstallation && NativeInstaller.isSystemVersionSupported && !hasPairingFile
                async let certLoad = refreshCertificate()
                loopback.startLiveMonitoring()
                async let pairingImported = Task.detached(priority: .userInitiated) { () -> Result<Bool, Error> in
                    guard tryImportPairing else { return .success(false) }
                    return Result { try NativeInstaller.importPairingFileFromDocuments() }
                }.value
                await certLoad
                if case .success(true) = await pairingImported {
                    refreshPairingState()
                    store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件。可点按「检查通道与连接」确认。")
                }
            }
            .onDisappear {
                checkTask?.cancel(); checkTask = nil
                loopback.stopLiveMonitoring()
            }
            .compatibleOnChange(of: loopback.liveState) { state in
                guard let result = connectionDiagnostic else { return }
                switch (state, result.status) {
                case (.disconnected, .loopbackUnreachable), (.disconnected, .systemUnsupported),
                     (.disconnected, .directNeedsWiFi), (.connectedDirect, .directPairingInvalid): break
                case (.checking, _), (.disconnected, _), (_, .loopbackUnreachable): connectionDiagnostic = nil
                default: break
                }
            }
            .compatibleOnChange(of: scenePhase) { phase in
                if phase != .active, working == .profile { working = nil }
                if phase == .active {
                    refreshPairingState()
                    if store.settings.usesNativeInstallation && NativeInstaller.isSystemVersionSupported && !hasPairingFile {
                        Task {
                            let imported = (try? await Task.detached(priority: .userInitiated) {
                                try NativeInstaller.importPairingFileFromDocuments()
                            }.value) ?? false
                            if imported {
                                refreshPairingState()
                                store.pairingFileRevision &+= 1
                                store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件。可点按「检查通道与连接」确认。")
                            }
                        }
                    }
                }
            }
            .compatibleOnChange(of: store.pairingFileRevision) { _ in
                connectionDiagnostic = nil
                if working == .connection { checkTask?.cancel() }
                refreshPairingState()
            }
            .compatibleOnChange(of: pairing.phase) { phase in
                if phase == .finished {
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    store.infoMessage = AppText.text("配对完成。安装前请在 LocalDevVPN 中连接。")
                }
            }
            .sheet(item: $activeSheet, onDismiss: {
                if !showingCertificatePassword { password = "" }
                scheduleImportPresentation()
            }) { sheet in
                switch sheet {
                case .pairingGuide:
                    PairingGuideView(pairing: pairing)
                        .presentationDetents([.medium, .large])
                        .compatibleFormSheetSizing()
                        .interactiveDismissDisabled(pairing.phase.isActive)
                case .installHelp:
                    NativeInstallHelpSheet(helpURL: Self.helpURL)
                        .presentationDetents([.large])
                        .compatibleFormSheetSizing()
                case .importFile(let kind):
                    // Pairing files come as .plist, .mobiledevicepairing, .rppairing or no extension at all.
                    // UIKit UIDocumentPickerViewController(asCopy: true) works reliably in self-signed & LiveContainer environments.
                    DocumentImportPicker(
                        contentTypes: kind == .pairingFile
                            ? [.propertyList, .xml, .data, .item]
                            : [.pkcs12, .data, .item]
                    ) { urls in
                        handlePickedFile(urls.first, kind: kind)
                    }
                    .ignoresSafeArea()
                case .certificatePassword(let data):
                    NavigationStack {
                        Form {
                            Section { SecureField("证书密码（可留空）", text: $password) } footer: {
                                Text("仅用于本机 HTTPS 安装清单服务（并非企业/个人签名证书），仅保存在这台设备上。")
                            }
                            if let issue { Section { Text(issue).foregroundStyle(.secondary) } }
                        }.navigationTitle("导入证书").navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("取消") { activeSheet = nil; password = ""; issue = nil } }
                                ToolbarItem(placement: .confirmationAction) { Button("导入") { saveCertificate(data) } }
                            }
                    }.presentationDetents([.medium, .large])
                }
            }
            .actionConfirmation(isPresented: $replacingCertificate, title: "重新创建证书？", message: "需要重新安装并信任新的描述文件。", confirmTitle: "重新创建", destructive: false) { createLocalCertificate() }
            .alert("安装设置", isPresented: Binding(get: { issue != nil && !showingCertificatePassword }, set: { if !$0 { issue = nil } })) {
                Button("知道了", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
    }
    private func handlePickedFile(_ url: URL?, kind: ImportKind) {
        activeSheet = nil
        guard let url else { return }
        Task {
            do {
                if kind == .pairingFile {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try DocumentImportReader.readData(
                            from: url,
                            maxBytes: 64 * 1024,
                            tooLargeError: ToolError.message(AppText.text("这不是有效的配对文件。"))
                        )
                    }.value
                    let kind = try NativeInstaller.importPairingFile(data)
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    store.infoMessage = kind == .classic
                        ? AppText.text("已导入经典配对文件（Wi-Fi / 个人热点免回环直连可用），可点按「检查通道与连接」。")
                        : AppText.text("已导入远程配对文件。请先连接本机回环，再点按「检查通道与连接」。")
                    return
                }
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: url,
                        maxBytes: 2 * 1024 * 1024,
                        tooLargeError: ToolError.message(AppText.text("请选择 .p12 或 .pfx 证书文件"))
                    )
                }.value
                deferredCertificateData = data
                scheduleImportPresentation()
            } catch {
                deferredImportIssue = error.localizedDescription
                scheduleImportPresentation()
            }
        }
    }
    private func scheduleImportPresentation() {
        guard activeSheet == nil, (deferredCertificateData != nil || deferredImportIssue != nil) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard activeSheet == nil else { return }
            if let data = deferredCertificateData {
                deferredCertificateData = nil
                deferredImportIssue = nil
                password = ""
                issue = nil
                activeSheet = .certificatePassword(data)
            } else if let pendingIssue = deferredImportIssue {
                deferredImportIssue = nil
                issue = pendingIssue
            }
        }
    }
    /// One status capsule for the native/certificate pages: checking
    /// spinner, green check, orange warning, or a grey neutral label.
    private struct StatusBadge: View {
        enum Kind { case checking, ok, warning, neutral }
        let kind: Kind
        let text: LocalizedStringKey
        var body: some View {
            Group {
            switch kind {
            case .checking:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("检测中…").font(.footnote).foregroundStyle(.secondary)
                }
            case .ok, .warning, .neutral:
                HStack(spacing: 5) {
                    if kind != .neutral {
                        Image(systemName: kind == .ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    Text(text).font(.caption.weight(.semibold))
                }
                .foregroundStyle(kind == .ok ? Color.green : kind == .warning ? Color.orange : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background((kind == .ok ? Color.green : kind == .warning ? Color.orange : Color.secondary)
                    .opacity(kind == .warning ? 0.16 : 0.14), in: Capsule())
            }
            }
            // Fixed height so checking -> result never moves the rows.
            .frame(height: 22)
        }
    }

    private var liveLoopbackBadge: some View {
        switch loopback.liveState {
        case .checking:
            StatusBadge(kind: .checking, text: "检测中…")
        case .connectedDirect(let viaHotspot):
            StatusBadge(kind: .ok, text: viaHotspot ? "已连通（热点直连）" : "已连通（Wi-Fi 直连）")
        case .connectedExternal:
            StatusBadge(kind: .ok, text: "已连通（外部工具）")
        case .disconnected:
            StatusBadge(kind: .warning, text: "未连通")
        }
    }

    /// One pairing kind's row: its name, whether it is imported, and its
    /// own import / remove action. The two kinds coexist; importing one
    /// never replaces the other, and the file picker auto-recognises the
    /// kind by content.
    private func pairingRow(kind: NativeInstaller.PairingKind, title: LocalizedStringKey,
                            systemImage: String, has: Bool, identifier: String) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
            if has {
                StatusBadge(kind: .ok, text: "已导入")
                Button("移除", role: .destructive) {
                    do {
                        try NativeInstaller.removePairingFile(kind)
                        refreshPairingState()
                        store.pairingFileRevision &+= 1
                    } catch { issue = error.localizedDescription }
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityIdentifier("\(identifier)-remove")
            } else {
                StatusBadge(kind: .neutral, text: "未导入")
                Button("导入") { importPairingFile(kind: kind) }
                    .buttonStyle(.borderless)
                    .disabled(busy || !NativeInstaller.isSystemVersionSupported)
                    .accessibilityIdentifier("\(identifier)-import")
            }
        }
        .accessibilityIdentifier(identifier)
    }

    /// The pairing credential's own verdict, in order: no pairing
    /// file yet means not paired at all; with a file, only a ready
    /// connection diagnostic means it passed the check.
    private var pairingCredentialBadge: some View {
        if !hasPairingFile {
            StatusBadge(kind: .warning, text: "未配对")
        } else if !NativeInstaller.isSystemVersionSupported {
            StatusBadge(kind: .warning, text: "未通过检验")
        } else if let diag = connectionDiagnostic {
            if diag.isHealthy {
                StatusBadge(kind: .ok, text: "已配对（检验成功）")
            } else if case .loopbackUnreachable = diag.status {
                // The channel never answered, so the pairing was not tested.
                StatusBadge(kind: .neutral, text: "已导入（未检验）")
            } else if case .directNeedsWiFi = diag.status {
                StatusBadge(kind: .neutral, text: "已导入（未检验）")
            } else {
                StatusBadge(kind: .warning, text: "未通过检验")
            }
        } else {
            StatusBadge(kind: .checking, text: "检测中…")
        }
    }

    /// What to do about a failed diagnostic, kept as small footer text
    /// under the status rows instead of the old diagnostic card.
    private var diagnosticAdvice: String? {
        guard NativeInstaller.isSystemVersionSupported else {
            return AppText.text("请改用「一键安装」或「本机证书」。")
        }
        guard let diag = connectionDiagnostic, !diag.isHealthy else { return nil }
        // 2.5.6: always show the diagnostic's own advice; the old
        // hardcoded cellular text masked the refined three-combination
        // guidance (hotspot/classic-pairing states).
        return diag.advice.isEmpty ? nil : diag.advice
    }

    private var certificateBadge: some View {
        switch certificateStatus {
        case .checking:
            StatusBadge(kind: .checking, text: "检测中…")
        case .notImported:
            StatusBadge(kind: .neutral, text: "未导入")
        case .valid:
            StatusBadge(kind: .ok, text: "证书有效")
        case .untrusted:
            // Not installed and installed-but-untrusted look the same
            // to SecTrust, so the capsule names both.
            StatusBadge(kind: .warning, text: "未安装或未信任")
        case .outdated:
            StatusBadge(kind: .warning, text: "已过期")
        case .unavailable:
            StatusBadge(kind: .warning, text: "无法检查")
        }
    }

    /// Guidance for a certificate that needs action, under its row.
    private var certificateAdvice: String? {
        switch certificateStatus {
        case .untrusted:
            return InstallationCertificate.CheckFailure.untrusted.errorDescription
        case .outdated:
            return InstallationCertificate.CheckFailure.outdated.errorDescription
        case .unavailable(let message):
            return message
        case .checking, .notImported, .valid:
            return nil
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String, action: Action) -> some View {
        actionLabel(title, systemImage: systemImage, running: working == action)
    }
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String, running: Bool) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            if running { ProgressView().transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.15), value: running)
    }
    private func refreshCertificate() async {
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                (try InstallationCertificate.load()?.name ?? Self.notImported,
                 try InstallationCertificate.localProfile() != nil)
            }.value
            certificateName = loaded.0
            hasLocalProfile = loaded.1
        }
        catch { issue = error.localizedDescription }
    }
    private func createLocalCertificate() {
        guard !busy else { return }; busy = true; working = .create
        UX.feedback()
        Task {
            defer { busy = false; working = nil }
            do {
                let material = try await Task.detached(priority: .userInitiated) { try LocalInstallationIdentityFactory.create() }.value
                try await Task.detached(priority: .userInitiated) {
                    try InstallationCertificate.save(data: material.pkcs12, password: material.password,
                        localRoot: material.rootCertificate, localIdentifier: material.identifier)
                }.value
                store.installation.stopHosting(); store.settings.localInstallation = true; store.settings.localInstallHost = ManifestBuilder.defaultLocalHost
                ManifestBuilder.invalidateLoopbackHostCache()
                await refreshCertificate(); checkCertificate()
                store.infoMessage = AppText.text("证书已创建，请安装描述文件。")
            } catch { issue = error.localizedDescription }
        }
    }
    private func installProfile() {
        guard !busy else { return }; busy = true; working = .profile
        UX.feedback()
        Task {
            // The spinner stays until Settings opens with the profile (the app
            // leaves the screen) or a few seconds pass.
            defer { busy = false; Task { try? await Task.sleep(for: .seconds(8)); if working == .profile { working = nil } } }
            do {
                guard let profile = try await Task.detached(priority: .userInitiated, operation: {
                    try InstallationCertificate.localProfile()
                }).value else { throw ToolError.message(AppText.text("请先创建证书")) }
                let url = try await store.installation.profileURL(data: profile)
                openURL(url) { accepted in
                    if accepted { store.infoMessage = AppText.text("请在「设置」中安装描述文件，然后在「通用 › 关于本机 › 证书信任设置」中开启信任。") }
                    else { issue = AppText.text("无法打开描述文件，请稍后重试。"); working = nil }
                }
            } catch { issue = error.localizedDescription; working = nil }
        }
    }
    private func saveCertificate(_ data: Data) {
        guard !busy else { return }
        let password = self.password
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try InstallationCertificate.save(data: data, password: password)
                }.value
                store.installation.stopHosting()
                ManifestBuilder.invalidateLoopbackHostCache()
                activeSheet = nil; self.password = ""; issue = nil
                await refreshCertificate(); checkCertificate(); store.infoMessage = AppText.text("证书已导入。")
            } catch { issue = error.localizedDescription }
        }
    }
    /// Takes a pairing file from iPadn's own folder first; the system file
    /// picker is the fallback for files kept elsewhere.
    private func importPairingFile(kind: NativeInstaller.PairingKind? = nil) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try NativeInstaller.importPairingFileFromDocuments()
                }.value
                if imported {
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    // The folder may have held only the other kind; then
                    // fall through to the picker for the row that was tapped.
                    if kind == nil || NativeInstaller.hasPairingFile(of: kind!) {
                        store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件。可点按「检查通道与连接」确认。")
                        return
                    }
                }
            } catch {
                issue = error.localizedDescription
                return
            }
            activeSheet = .importFile(.pairingFile)
        }
    }
    /// Goes through the VPN, the pairing and the tunnel, then asks the system
    /// about iPadn itself: a full rehearsal without installing anything.
    private func checkConnection(manual: Bool = true) {
        // Re-entering the page re-checks even if the previous check is
        // still running; other actions still block a check.
        guard !busy || working == .connection else { return }
        busy = true; working = .connection
        if manual { UX.feedback() }
        checkTask?.cancel()
        checkGeneration += 1
        let generation = checkGeneration
        connectionDiagnostic = nil
        loopback.beginLiveCheck()
        checkTask = Task {
            defer {
                if generation == checkGeneration {
                    busy = false; working = nil; checkTask = nil
                }
            }
            let diagnostic = await NativeInstaller.diagnoseConnection()
            guard !Task.isCancelled else { return }
            connectionDiagnostic = diagnostic
            loopback.applyDiagnosticResult(diagnostic)
            if diagnostic.isHealthy, manual { UX.success() }
        }
    }
    /// Checks the local certificate and feeds the status capsule;
    /// runs on entering the page and again when its row is tapped.
    private func checkCertificate() {
        certificateStatus = .checking
        certificateCheckTask?.cancel()
        let rawHost = store.settings.localInstallHost
        certificateCheckTask = Task {
            do {
                let host = try ManifestBuilder.localHost(rawHost)
                guard let certificate = try await Task.detached(priority: .userInitiated, operation: {
                    try InstallationCertificate.load()
                }).value else {
                    certificateStatus = .notImported
                    return
                }
                try await certificate.validateAsync(host: host)
                guard !Task.isCancelled else { return }
                certificateStatus = .valid
            } catch is CancellationError {
            } catch InstallationCertificate.CheckFailure.untrusted {
                certificateStatus = .untrusted
            } catch InstallationCertificate.CheckFailure.outdated {
                certificateStatus = .outdated
            } catch {
                certificateStatus = .unavailable(error.localizedDescription)
            }
        }
    }
}

extension OnDevicePairing.Phase {
    var isActive: Bool {
        switch self {
        case .waiting, .connected, .code: return true
        default: return false
        }
    }
}

/// Where on-device pairing is, with the code to type once there is one.
private struct PairingStatusRow: View {
    let phase: OnDevicePairing.Phase
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch phase {
            case .waiting:
                Label("请打开「设置 › 隐私与安全性 › 开发者模式」，点按「与 iPadn 配对」（注意不是设置首页的「开发者」）。", systemImage: "gear")
                    .fixedSize(horizontal: false, vertical: true)
            case .connected:
                Label("设备已连接，正在开始配对…", systemImage: "iphone.radiowaves.left.and.right")
                    .fixedSize(horizontal: false, vertical: true)
            case .code(let code):
                Text("在「设置」中输入配对码").font(.subheadline).foregroundStyle(.secondary)
                Text(code).font(.system(size: 40, weight: .bold, design: .rounded)).monospacedDigit().tracking(6)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .textSelection(.enabled).frame(maxWidth: .infinity)
                    .accessibilityIdentifier("installation.pairing-code")
            case .finished:
                Label("配对完成", systemImage: "checkmark.circle.fill")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            case .idle:
                EmptyView()
            }
        }
        .font(.subheadline)
        .padding(.vertical, 4)
        .accessibilityIdentifier("installation.pairing-status")
    }
}

/// Shown as soon as pairing starts: what to do next, where pairing is, and
/// the code once the device asks for it.
private struct PairingGuideView: View {
    @ObservedObject var pairing: OnDevicePairing
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private var step: Int {
        switch pairing.phase {
        case .waiting: return 1
        case .connected: return 2
        case .code: return 3
        case .finished: return 4
        default: return 0
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    guideRow(1, "打开「设置」前往开发者模式", "点右上角「打开设置」会打开本应用设置页，请点左上角「< 设置」返回首页 ›「隐私与安全性」›「开发者模式」› 选「iPadn」（注意：不是设置首页里的「开发者」）")
                    guideRow(2, "输入锁屏密码并等待连接", "点击 iPadn 后，如有验证弹窗请先输入锁屏密码并稍候建立连接")
                    guideRow(3, "输入 6 位配对码", "配对码会在灵动岛、锁屏或此处显示，填入系统弹窗即可")
                } footer: {
                    Text("看不到「开发者模式」时，需要先在该页面开启并按提示重启设备。配对期间 iPadn 会在后台保持运行，完成后自动停止。")
                }
                // Nothing to show once pairing is cancelled; an empty card would remain.
                if pairing.phase != .idle {
                    Section { PairingStatusRow(phase: pairing.phase) }
                }
            }
            .navigationTitle("在本机配对").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if pairing.phase.isActive {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消配对", role: .destructive) {
                            pairing.cancel()
                            dismiss()
                        }
                        .accessibilityIdentifier("installation.pairing-cancel")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if pairing.phase.isActive {
                        Button("打开设置") { openSettings() }.accessibilityIdentifier("installation.pairing-open-settings")
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }
    // Keys, not Strings: Text(String) is shown verbatim and never translated.
    private func guideRow(_ number: Int, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        let done = step > number && step != 0
        let current = step == number
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done || current ? UX.tint : Color(.tertiarySystemFill))
                    .frame(width: 26, height: 26)
                if done {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(UX.onAccent)
                } else {
                    Text("\(number)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(current ? UX.onAccent : Color(.label).opacity(0.75))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(current ? .semibold : .regular))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("installation.pairing-step.\(number)")
    }
    /// The Developer Mode page when the system allows it, else Settings.
    private func openSettings() {
        pairing.notifyHandoffIfWaiting()
        let candidates = ["App-prefs:Privacy&path=DEVELOPER_MODE", "App-prefs:Privacy", UIApplication.openSettingsURLString]
        func attempt(_ index: Int) {
            guard index < candidates.count, let url = URL(string: candidates[index]) else { return }
            openURL(url) { accepted in if !accepted { attempt(index + 1) } }
        }
        attempt(0)
    }
}

private struct NativeInstallHelpSheet: View {
    let helpURL: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("免回环直连") {
                    helpTopic("经典配对文件", detail: "在电脑通过 USB 信任本机后导出经典配对文件（.plist / .mobiledevicepairing），导入 iPadn 即可在 Wi-Fi 下或蜂窝开启「个人热点」时免 VPN / 免回环直连安装，不中断代理工具，也不需要网络扩展权限。")
                    helpTopic("如何导出经典配对文件", detail: "Windows / macOS 连接 USB 并点击「信任此电脑」后，使用 JitterbugPair、idevicepair 或 pymobiledevice3（lockdown save-pair-record）导出一次即可；如手机「文件」中已保存过 SideStore / Jitterbug 的经典配对文件，直接导入即可复用。本机 6 位码配对生成的是远程配对，仅用于 10.7.0.1 回环。")
                    helpTopic("自动回退", detail: "可同时保留经典配对与远程配对：连接 Wi-Fi 或开启个人热点时优先走免回环直连；纯蜂窝且未开热点或直连不可用时自动切换至 10.7.0.1 本机回环（需远程配对与回环工具）。")
                }
                Section("10.7.0.1 本机回环") {
                    helpTopic("网络条件", detail: "需要连接 Wi-Fi；无 Wi-Fi 时无需开飞行模式，下完安装包后先开启回环，再下拉控制中心临时关闭「蜂窝数据」即可原生安装（通话与蓝牙不受影响），装完再打开即可。")
                    helpTopic("外部代理", detail: "使用 LocalDevVPN，或在代理工具中设置回环地址 10.7.0.1。Egern 在「设置 › 虚拟接口 › 回流地址」，Stash 在「设置 › 隧道」。")
                }
                Section("本机配对") {
                    if OnDevicePairing.isSupported {
                        helpTopic("本机配对（10.7.0.1 回环）", detail: "无需电脑即可生成 10.7.0.1 回环专用的远程配对文件。点按「本机配对（10.7.0.1 回环）」后，前往「设置 › 隐私与安全性 › 开发者模式」（不是设置首页里的「开发者」），选择「与 iPadn 配对」并输入配对码。修改锁屏密码或系统还原后需要重新配对。")
                    }
                    helpTopic("导入配对文件", detail: "在电脑上为这台设备生成远程配对（RPPairing）或经典配对（Lockdown）文件，放进「文件 › 我的 iPhone › iPadn」后点按对应配对行的「导入」即可，iPadn 会按内容自动识别种类。系统更新、修改锁屏密码或还原后可能需要重新生成。")
                }
                Section("原生安装说明") {
                    Text("通过系统自带的安装服务直接安装，效果与用电脑安装相同：App Store 可识别并正常更新，可直接覆盖同应用且保留数据，安装包不会离开这台设备。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let helpURL {
                    Section {
                        Link(destination: helpURL) {
                            HStack {
                                Text("在线安装文档")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            .toolPage()
            .navigationTitle("安装帮助")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func helpTopic(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
