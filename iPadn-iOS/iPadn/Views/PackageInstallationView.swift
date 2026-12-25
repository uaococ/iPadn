import SwiftUI

/// Compact install sheet (item 122): one download-list style row,
/// the update-blocking toggle for native installation only, and
/// the install-method capsule. No descriptions. The sheet is only
/// as tall as its content, and dismisses itself once installing
/// finishes.
struct PackageInstallationView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let job: DownloadJob
    /// Opened from an 更新 button: title and main button read 更新.
    var isUpdate = false
    /// Optional explicit IPA file URL for external packages
    /// that live outside `DownloadManager`'s managed jobs directory.
    var packageFileURL: URL? = nil
    /// Optional explicit icon URL for external packages.
    var packageIconURL: URL? = nil
    /// False for SINF-transferred IPAs that intentionally omit `iTunesMetadata.plist`.
    var supportsUpdateBlocking = true
    /// Called when native installation completes successfully.
    var onInstalled: (() -> Void)? = nil
    @State private var busy = false
    /// The link is open and the system is loading the install details: the
    /// button keeps showing progress until its prompt actually appears.
    @State private var openingSystem = false
    @State private var message: String?
    @State private var issue: String?
    /// The system took the install link; show how far it has got.
    @State private var started = false
    @State private var attempted = false
    /// Which request the delayed connection check belongs to.
    @State private var attempt = 0
    private let proxied = LocalHostRecord.proxyOrVPNActive
    /// How far a native installation has got; nil when none is running.
    @State private var nativePhase: NativeInstaller.Phase?
    @State private var cancelling = false
    @State private var installTask: Task<Void, Never>?
    @State private var followUpTask: Task<Void, Never>?
    /// Native installation only: keep the App Store from offering updates.
    @State private var blockUpdates = false
    @ObservedObject private var loopbackMonitor = LiveLoopbackMonitor.shared
    /// The downloaded package was auto-deleted after native install (2.4.6).
    @State private var packageDeletedAfterInstall = false
    /// Structured Code 46 conflict surfaced by the last native install attempt.
    @State private var code46Conflict: NativeInstaller.Code46Conflict?
    @State private var confirmingCode46Reset = false
    @State private var resettingCode46 = false
    private var native: Bool { store.settings.usesNativeInstallation }
    private var resolvedFileURL: URL? { packageFileURL ?? manager.fileURL(job) }
    private var resolvedIconURL: URL? { packageIconURL ?? job.displayApp(packageIcon: manager.packageIconURL(job)).iconURL }
    private var isNativeCancellable: Bool { nativePhase?.isCancellable == true }
    private var isLockedInSystemInstall: Bool { nativePhase?.isCancellable == false }
    private var canCancel: Bool { busy || isNativeCancellable }
    private var canResetConflictingApp: Bool {
        guard NativeInstaller.uninstallIsAvailable else { return false }
        let target = job.app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selfID = Bundle.main.bundleIdentifier?.lowercased()
        return !target.isEmpty && target != "app.local.ipadn" && target != selfID
    }
    private var appStoreDirectURL: URL? {
        let digits = job.app.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return URL(string: "itms-apps://itunes.apple.com/app/id\(digits)")
        }
        return URL(string: "itms-apps://")
    }
    private var showsCode46Recovery: Bool {
        code46Conflict != nil && native && nativePhase == nil && !busy && !resettingCode46
    }
    /// 2.5.0 item 7: native install of a known proxy/VPN app while an
    /// external loopback is connected — overwriting it may kill the
    /// extension providing 10.7.0.1 mid-install.
    private var isLoopbackSelfUpdateRisk: Bool {
        guard native, NativeInstaller.isSystemVersionSupported else { return false }
        guard loopbackMonitor.loopbackState == .connected, loopbackMonitor.directState == .disconnected else { return false }
        return NativeInstaller.isKnownLoopbackVPNApp(bundleID: job.app.bundleID, name: job.app.name)
    }
    /// Loopback-free direct is verified ready (lockdownd answered over
    /// Wi-Fi / Personal Hotspot): say so instead of implying a loopback
    /// tool must be running. Hidden once installing starts.
    /// Pure cellular with a classic pairing but hotspot off: guide the
    /// user to turn Personal Hotspot on for loopback-free direct (2.5.6).
    private var showsCellularHotspotGuide: Bool {
        native && nativePhase == nil && !busy && directReadyHotspot == nil
            && loopbackMonitor.isCellularOnly && NativeInstaller.hasClassicPairingFile
    }
    private var directReadyHotspot: Bool? {
        guard native, nativePhase == nil, !busy,
              loopbackMonitor.directState == .connected else { return nil }
        return loopbackMonitor.directViaHotspot
    }
    private var actionTitle: String { isUpdate ? "更新" : "安装" }
    /// Item 123: only the account the IPA file itself is bound to,
    /// never the currently signed-in account or the download record.
    private var boundAccount: String {
        resolvedFileURL.flatMap { PackageService.boundAccount(of: $0) } ?? ""
    }
    private enum Method: Hashable { case automatic, native, localCertificate, proxy }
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
    private var methodOptions: [(value: Method, title: LocalizedStringKey)] {
        var options: [(value: Method, title: LocalizedStringKey)] = [(.automatic, "一键安装")]
        if NativeInstaller.isAvailable { options.append((.native, "原生安装")) }
        options.append((.localCertificate, "本机证书"))
        options.append((.proxy, "代理服务"))
        return options
    }
    private var showsProgress: Bool { nativePhase != nil || started || message != nil || resettingCode46 }
    private var isInstallWorking: Bool { busy || openingSystem || cancelling || resettingCode46 || nativePhase != nil }
    private var sheetHeight: CGFloat {
        // Item 130: the update-blocking row space is always reserved
        // (blank for non-native methods), so the sheet height never
        // changes when switching methods. No expand animation.
        var height: CGFloat = 224 + (supportsUpdateBlocking ? 68 : 0)
        if directReadyHotspot != nil { height += 64 }
        if showsCellularHotspotGuide { height += 64 }
        if isLoopbackSelfUpdateRisk { height += 112 }
        if showsProgress { height += 76 }
        if showsCode46Recovery { height += 176 }
        if canCancel || isLockedInSystemInstall || (!native && (attempted || InstallLog.insideLiveContainer)) { height += 44 }
        return height
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                rowCard
                if isLoopbackSelfUpdateRisk {
                    // Item 7 (2.5.0): proxy/VPN self-update warning, between
                    // the app card and the update-blocking toggle card.
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(UX.Fonts.body)
                            .foregroundStyle(UX.Semantic.warningText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("代理软件自更新提醒")
                                .font(UX.Fonts.valueSemibold)
                                .foregroundStyle(Color(red: 0.35, green: 0.22, blue: 0.05))
                            Text("若当前正用 \(AppShortName.of(job.app.name)) 提供本机回环，覆盖更新会中断回环并导致安装失败。请先改用 LocalDevVPN 或其他回环工具，再安装。")
                                .font(UX.Fonts.note)
                                .foregroundStyle(Color(red: 0.35, green: 0.22, blue: 0.05))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .background(Color.orange.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .accessibilityIdentifier("installation.loopback-self-update-warning")
                }
                if supportsUpdateBlocking {
                    // Item 130: always reserve this row's space; the
                    // toggle is only visible for native installation,
                    // blank otherwise. No animation on switch.
                    Group {
                        if native {
                            Toggle("阻止 App Store 更新", isOn: $blockUpdates)
                                .disabled(nativePhase != nil)
                                .accessibilityIdentifier("installation.block-updates")
                        } else {
                            Color.clear
                        }
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 56)
                    .background(native ? UX.Palette.card : Color.clear,
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
                // Item 128: no white card around the capsule; it spans
                // the same width as the cards above at its own height.
                SegmentedBar(options: methodOptions, selection: method.wrappedValue, expands: true) { next in
                    guard nativePhase == nil else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { method.wrappedValue = next }
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("installation.method")
                if let viaHotspot = directReadyHotspot {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Semantic.positiveText)
                            .accessibilityHidden(true)
                        Text(viaHotspot
                             ? "当前已通过个人热点免回环直连就绪，无需开启 VPN 或回环，完成前请勿退出 iPadn。\n安装后 App Store 能识别并更新这个应用；设备上已有的 App Store 版本会被直接覆盖，数据保留。"
                             : "当前已通过 Wi-Fi 免回环直连就绪，无需开启 VPN 或回环，完成前请勿退出 iPadn。\n安装后 App Store 能识别并更新这个应用；设备上已有的 App Store 版本会被直接覆盖，数据保留。")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("installation.direct-ready")
                }
                if showsCellularHotspotGuide {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "personalhotspot")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Semantic.warningText)
                            .accessibilityHidden(true)
                        Text("当前为纯蜂窝网络：推荐直接开启「个人热点」即可免回环直连安装；若不开热点且已配置远程配对，可先开启回环工具再临时关闭「蜂窝数据」安装。\n安装后 App Store 能识别并正常更新，同应用会直接覆盖且保留数据。")
                            .font(UX.Fonts.note)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("installation.cellular-hotspot-guide")
                }
                if let nativePhase {
                    NativeProgressRow(phase: nativePhase, cancelling: cancelling)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if started {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        InstallProgressRow(progress: InstallLog.shared.currentProgress, note: message)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if resettingCode46 {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在清除冲突任务并准备重装…")
                            .font(UX.Fonts.value)
                            .foregroundStyle(UX.Palette.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let message {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .font(UX.Fonts.value).foregroundStyle(UX.Palette.primaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let conflict = code46Conflict, showsCode46Recovery {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(UX.Fonts.body)
                                .foregroundStyle(UX.Semantic.warningText)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(code46Headline(for: conflict))
                                    .font(UX.Fonts.valueSemibold)
                                    .foregroundStyle(UX.Palette.primaryText)
                                Text(code46Summary(for: conflict))
                                    .font(UX.Fonts.note)
                                    .foregroundStyle(UX.Palette.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let storeURL = appStoreDirectURL, conflict.creator != .mobileBackup {
                            Button {
                                UX.tapLight()
                                openURL(storeURL)
                            } label: {
                                Label("前往 App Store 查看", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("installation.code46-open-appstore")
                        }
                        if canResetConflictingApp {
                            Button(role: conflict.mayEraseUserData ? .destructive : nil) {
                                UX.tapLight()
                                confirmingCode46Reset = true
                            } label: {
                                Label(
                                    conflict.mayEraseUserData ? "卸载旧应用并重新安装" : "清除冲突占位并重新安装",
                                    systemImage: conflict.mayEraseUserData ? "trash" : "arrow.clockwise"
                                )
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("installation.code46-reset-reinstall")
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .background(UX.Palette.card,
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .accessibilityIdentifier("installation.code46-recovery")
                }
                if canCancel || isLockedInSystemInstall {
                    Button {
                        cancelInstallation()
                    } label: {
                        Label(isLockedInSystemInstall ? "系统安装阶段无法取消" : cancelling ? "正在取消…" : "取消安装",
                              systemImage: isLockedInSystemInstall ? "lock.fill" : "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(isLockedInSystemInstall || cancelling ? Color.secondary : Color.primary)
                    .disabled(isLockedInSystemInstall || cancelling)
                    .accessibilityIdentifier("installation.cancel")
                }
                if !native, attempted || InstallLog.insideLiveContainer {
                    Button { requestInstallation(viaBrowser: true) } label: {
                        Label("在 Safari 中安装", systemImage: "safari")
                    }
                    .buttonStyle(.borderless).disabled(busy || openingSystem || cancelling)
                    .accessibilityIdentifier("installation.browser")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 12)
            .background(UX.Palette.pageBackground)
            .navigationTitle(actionTitle).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") {
                cancelInstallation(silent: true)
                dismiss()
            }.disabled(isLockedInSystemInstall || cancelling || resettingCode46) } }
            .interactiveDismissDisabled(isLockedInSystemInstall || cancelling || resettingCode46)
            .compatibleOnChange(of: scenePhase) { phase in if phase != .active { openingSystem = false } }
            .onAppear { loopbackMonitor.startLiveMonitoring(); loopbackMonitor.beginLiveCheck() }
            .onDisappear { loopbackMonitor.stopLiveMonitoring(); cancelInstallation(silent: true) }
            .actionConfirmation(
                isPresented: $confirmingCode46Reset,
                title: code46Conflict?.mayEraseUserData == true ? "确认卸载并重新安装？" : "确认清除冲突占位并重装？",
                message: code46Conflict?.mayEraseUserData == true
                    ? "此操作会卸载设备上的现有应用并清空其本地数据，随后重新发起安装。如需保留数据，请先在 App Store 取消队列或重启手机后再试。"
                    : "将先清除系统为此应用保留的异常安装占位（不会影响正常本地数据），随后立即重新安装。",
                detail: job.userFacingTitle,
                confirmTitle: code46Conflict?.mayEraseUserData == true ? "卸载并重装" : "清除并重装",
                destructive: code46Conflict?.mayEraseUserData == true
            ) {
                resetCode46AndReinstall()
            }
            .alert(attempted && native ? "安装失败" : "安装未开始", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("知道了", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
        }
        .presentationDetents([.height(sheetHeight)])
        .presentationDragIndicator(.visible)
    }
    /// Download-list row format: icon, name, version · size, and
    /// the bound account instead of the encryption line, with the
    /// install/update capsule on the right.
    private var rowCard: some View {
        HStack(alignment: .center, spacing: 12) {
            AppIcon(url: resolvedIconURL, size: 54)
            VStack(alignment: .leading, spacing: 3) {
                Text(AppShortName.of(job.app.name)).font(UX.Fonts.bodyMedium).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                let facts = [job.userFacingVersion.isEmpty ? "" : AppVersionLabel.of(job.userFacingVersion),
                             job.app.size > 0 ? job.app.size.byteLabel : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !facts.isEmpty {
                    Text(facts).font(.caption.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText).lineLimit(1)
                }
                if !boundAccount.isEmpty {
                    Text("绑定账号：\(boundAccount)")
                        .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                requestInstallation()
            } label: {
                HStack(spacing: 6) {
                    if busy || openingSystem { ProgressView() }
                    Text(cancelling ? "正在取消…"
                         : isLockedInSystemInstall ? "系统正在安装…"
                         : nativePhase != nil ? "正在安装…"
                         : busy ? "正在准备…"
                         : openingSystem ? "正在打开安装…" : actionTitle)
                        .contentTransition(.opacity)
                }
                .animation(.easeOut(duration: 0.15), value: busy || openingSystem || cancelling || nativePhase != nil)
            }
            .buttonStyle(CapsuleButtonStyle())
            .disabled(packageDeletedAfterInstall || boundAccount.isEmpty || busy || openingSystem || cancelling || resettingCode46 || nativePhase != nil)
            .accessibilityIdentifier("installation.request")
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(UX.Palette.card,
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
    private func cancelInstallation(silent: Bool = false) {
        followUpTask?.cancel(); followUpTask = nil
        openingSystem = false
        if isLockedInSystemInstall {
            cancelling = false
            if !silent {
                message = AppText.text("已进入系统安装阶段，无法中断，请等待完成。")
            }
            return
        }
        guard busy || isNativeCancellable || installTask != nil else {
            if !silent, attempted { message = AppText.text("已取消安装。") }
            return
        }
        UX.feedback()
        if nativePhase != nil {
            cancelling = true
            NativeInstaller.cancel()
            installTask?.cancel()
            return
        }
        attempt += 1
        installTask?.cancel(); installTask = nil
        store.installation.stopHosting()
        busy = false
        cancelling = false
        started = false
        message = silent ? nil : AppText.text("已取消安装。")
    }

    /// Hands the package to the system installer and waits for it to finish.
    private func requestNativeInstallation() {
        guard !busy, !cancelling, nativePhase == nil else { return }
        if manager.isAutoInstalling(bundleID: job.app.bundleID) {
            UX.warning()
            issue = AppText.text("后台自动安装正在安装此应用，请等待其完成后再试。")
            return
        }
        UX.feedback()
        followUpTask?.cancel(); followUpTask = nil
        installTask?.cancel()
        attempt += 1
        let current = attempt
        busy = true; cancelling = false; message = nil; issue = nil; code46Conflict = nil; started = false; attempted = true; nativePhase = .connecting
        installTask = Task { @MainActor in
            defer {
                if attempt == current {
                    busy = false
                    cancelling = false
                    nativePhase = nil
                    installTask = nil
                }
            }
            do {
                guard let file = resolvedFileURL else { throw ToolError.message(AppText.text("找不到安装包文件，请重新下载。")) }
                let outcome = try await NativeInstaller.install(package: file, bundleID: job.app.bundleID, blockUpdates: supportsUpdateBlocking && blockUpdates) { phase in
                    Task { @MainActor in
                        guard attempt == current, nativePhase != nil else { return }
                        nativePhase = phase
                        if !phase.isCancellable && cancelling {
                            cancelling = false
                            message = AppText.text("已进入系统安装阶段，无法中断，请等待完成。")
                        }
                    }
                }
                guard attempt == current else { return }
                UX.feedback()
                NotificationCenter.default.post(name: .iPadnInstallCompleted, object: nil)
                onInstalled?()
                message = (outcome.after?.recognisedByAppStore == false)
                    ? AppText.text("安装完成，但系统没有保留这个安装包的购买记录，App Store 可能无法识别它。")
                    : outcome.upgraded ? AppText.text("已覆盖安装，原有数据保留。") : AppText.text("安装完成。")
                if blockUpdates {
                    store.keepVersion(true, of: job)
                    if outcome.after?.updatesBlocked == true {
                        message = (message ?? "") + "\n" + AppText.text("已阻止 App Store 更新，并已静音 iPadn 对此版本的新版本提醒。")
                    }
                } else if store.keepsVersion(job) {
                    store.keepVersion(false, of: job)
                }
                if store.settings.deletePackageAfterInstall {
                    if cleanupDownloadedPackageAfterNativeInstall() {
                        packageDeletedAfterInstall = true
                        message = (message ?? "") + "\n" + AppText.text("已自动删除本地安装包。")
                    }
                }
                // Installed: the sheet shrinks away by itself (item 122).
                dismiss()
            } catch is CancellationError {
                guard attempt == current else { return }
                message = AppText.text("已取消安装。")
            } catch {
                guard attempt == current else { return }
                UX.warning()
                if let failure = error as? NativeInstaller.Failure {
                    code46Conflict = failure.code46Conflict
                } else {
                    code46Conflict = nil
                }
                issue = error.localizedDescription
            }
        }
    }

    private func code46Headline(for conflict: NativeInstaller.Code46Conflict) -> LocalizedStringKey {
        switch conflict.creator {
        case .appStore:
            return "App Store 正占用此应用的安装队列"
        case .mobileBackup:
            return "iCloud 云备份恢复正占用此应用"
        case .testFlight:
            return "官方 TestFlight 正占用此应用的安装队列"
        case .other, .unknown:
            return "系统安装队列冲突（Code 46）"
        }
    }

    private func code46Summary(for conflict: NativeInstaller.Code46Conflict) -> LocalizedStringKey {
        switch conflict.creator {
        case .appStore:
            if conflict.mayEraseUserData {
                return "请先前往 App Store 取消排队或等待下载完成，若无进度可重启手机；如无需保留本地数据，也可在下方卸载旧应用后重装。"
            }
            return "检测到 App Store 存在未完成的安装占位，可先前往 App Store 取消，或直接清除占位后重试。"
        case .mobileBackup:
            return "请前往「系统设置 › Apple 账户 › iCloud › iCloud 云备份」等待恢复完成或停止恢复后再试。"
        case .testFlight:
            return "请先打开官方 TestFlight 取消或等待安装完成，或重启手机清空队列后重试。"
        case .other, .unknown:
            if conflict.mayEraseUserData {
                return "请先在 App Store 取消排队或重启手机清空队列；如无需保留本地数据，也可在下方卸载旧应用后重装。"
            }
            return "可尝试清除系统残留占位并重新安装，或重启手机清空队列后再试。"
        }
    }

    private func resetCode46AndReinstall() {
        guard !busy, !cancelling, !resettingCode46, nativePhase == nil, canResetConflictingApp else { return }
        UX.tapLight()
        resettingCode46 = true
        issue = nil
        message = nil
        let targetBundleID = job.app.bundleID
        Task { @MainActor in
            do {
                let result = try await NativeInstaller.uninstallApps(bundleIDs: [targetBundleID])
                if let failed = result.failed.first {
                    resettingCode46 = false
                    UX.warning()
                    issue = AppText.text("清除冲突任务失败：\(failed.message)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(450))
                resettingCode46 = false
                code46Conflict = nil
                requestNativeInstallation()
            } catch {
                resettingCode46 = false
                UX.warning()
                issue = error.localizedDescription
            }
        }
    }
    /// Deletes only iPadn-managed downloaded IPAs, never touching
    /// manually imported or decrypted user archives (those arrive
    /// with an explicit packageFileURL).
    private func cleanupDownloadedPackageAfterNativeInstall() -> Bool {
        guard packageFileURL == nil else { return false }
        do {
            try manager.remove(job.id)
            return true
        } catch {
            // Cleanup is best-effort; the install already succeeded.
            return false
        }
    }
    private func requestInstallation(viaBrowser: Bool = false) {
        if native, !viaBrowser { requestNativeInstallation(); return }
        guard !busy, !openingSystem, !cancelling else { return }
        UX.feedback()
        followUpTask?.cancel(); followUpTask = nil
        installTask?.cancel()
        busy = true; cancelling = false; message = nil; issue = nil; started = false; attempted = true
        attempt += 1
        let current = attempt
        installTask = Task { @MainActor in
            defer {
                if attempt == current {
                    busy = false
                    cancelling = false
                    installTask = nil
                }
            }
            do {
                guard let file = resolvedFileURL else { throw ToolError.message(AppText.text("找不到安装包文件，请重新下载。")) }
                let url: URL
                if store.settings.automaticInstallation {
                    url = try await store.installation.automaticInstallURL(job: job, file: file)
                } else if store.settings.localInstallation {
                    url = try await store.installation.localInstallURL(job: job, file: file, host: store.settings.localInstallHost,
                        icon: resolvedIconURL)
                } else {
                    url = try await store.installation.installURL(job: job, file: file, plistServer: store.settings.plistServer)
                }
                try Task.checkCancellation()
                guard attempt == current else { return }
                let local = !store.settings.automaticInstallation && store.settings.localInstallation
                let served = InstallLog.shared.manifestCount
                let target = try viaBrowser ? store.installation.browserPage(installURL: url, app: job.app) : url
                try Task.checkCancellation()
                guard attempt == current else { return }
                InstallLog.shared.beginInstallation()
                openURL(target) { accepted in
                    guard attempt == current else { return }
                    if accepted {
                        started = true
                        // Until the prompt (or Safari) takes over the screen.
                        openingSystem = true
                        message = viaBrowser ? AppText.text("请在 Safari 中确认安装，然后回到 iPadn 等待完成。") : AppText.text("请在系统弹窗中确认安装，完成前请勿退出 iPadn。")
                        followUpTask?.cancel()
                        followUpTask = Task { @MainActor in
                            if local, !viaBrowser {
                                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                                guard attempt == current else { return }
                                if InstallLog.shared.manifestCount == served {
                                    message = nil; started = false; openingSystem = false
                                    issue = proxied
                                        ? AppText.text("系统没能连接到 iPadn 的本机安装服务。开启代理或 VPN 时，请在代理规则中为 ipadn.localtest.me 添加直连（DIRECT）规则，或暂时关闭代理；也可以改用一键安装。")
                                        : AppText.text("系统没能连接到 iPadn 的本机安装服务。请在「设置 › 通用 › 关于本机 › 证书信任设置」中确认已开启 iPadn 本机安装 CA；也可以改用一键安装。")
                                    return
                                }
                                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                            } else {
                                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                            }
                            if attempt == current { openingSystem = false }
                            // Package fully handed to the system:
                            // the sheet shrinks away by itself
                            // (item 122). Safari installs finish
                            // outside iPadn, so they stay.
                            guard !viaBrowser else { return }
                            for _ in 0..<1800 {
                                if InstallLog.shared.currentProgress.finished {
                                    guard attempt == current else { return }
                                    dismiss()
                                    return
                                }
                                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                                guard attempt == current else { return }
                            }
                        }
                    }
                    else { issue = AppText.text("无法开始安装，请检查安装方式。"); store.installation.stopHosting() }
                }
            } catch is CancellationError {
                store.installation.stopHosting()
                guard attempt == current else { return }
                message = AppText.text("已取消安装。")
            } catch {
                guard attempt == current else { return }
                issue = error.localizedDescription
            }
        }
    }
}

/// The step a native installation is at.
private struct NativeProgressRow: View {
    let phase: NativeInstaller.Phase
    var cancelling = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch phase {
            case .connecting:
                Label(cancelling ? "正在取消连接…" : "正在连接本机安装服务…", systemImage: "point.3.connected.trianglepath.dotted")
                ProgressView().tint(UX.tint)
            case .uploading(let fraction):
                Label(cancelling ? "正在取消传输…" : "正在传输安装包 \(Int(fraction * 100))%", systemImage: "arrow.down.app")
                ProgressView(value: fraction).tint(UX.tint).animation(.linear(duration: 0.3), value: fraction)
            case .installing(let fraction):
                Label("系统正在安装 \(Int(fraction * 100))%", systemImage: "gearshape.2")
                ProgressView(value: fraction).tint(UX.tint).animation(.linear(duration: 0.3), value: fraction)
                Text("已进入系统安装阶段，请等待完成，期间无法取消。")
                    .font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(UX.Fonts.value)
        .accessibilityIdentifier("installation.native-progress")
    }
}

/// What the system is doing with the installation right now.
private struct InstallProgressRow: View {
    let progress: InstallLog.Progress
    let note: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if progress.finished {
                Label("安装包已传输完成，可以在主屏幕查看安装进度。", systemImage: "checkmark.circle.fill")
            } else if progress.started {
                Label("正在传输安装包 \(Int(progress.fraction * 100))%", systemImage: "arrow.down.app")
                ProgressView(value: progress.fraction).tint(UX.tint)
                    .animation(.linear(duration: 0.4), value: progress.fraction)
            } else {
                Label(note ?? AppText.text("请在系统弹窗中确认安装。"), systemImage: "hand.tap")
            }
        }
        .font(UX.Fonts.value)
        .accessibilityIdentifier("installation.progress")
    }
}
