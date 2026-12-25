import SwiftUI
import UniformTypeIdentifiers

/// 安装设置, one page: pick 一键 or 原生 at the top, the native
/// pairing cards in the middle, the one-tap notes at the bottom.
/// Nothing opens a sub-page except pairing help and the file picker.
struct InstallationSettingsView: View {
    // Encode the fragment explicitly because iOS 16 URL parsing requires it.
    static let helpURL = URL(string: "https://github.com/mengangs/ipadn#%E5%AE%89%E8%A3%85%E4%B8%8B%E8%BD%BD%E7%9A%84%E5%BA%94%E7%94%A8")

    @EnvironmentObject private var store: ToolStore
    @State private var issue: String?
    @State private var busy = false
    private enum ActiveSheet: Identifiable {
        case pairingGuide
        case installHelp
        case importPairingFile(NativeInstaller.PairingKind)

        var id: String {
            switch self {
            case .pairingGuide: return "pairing-guide"
            case .installHelp: return "install-help"
            case .importPairingFile(let kind): return "import-pairing-file-\(kind.rawValue)"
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
    @ObservedObject private var loopback = LiveLoopbackMonitor.shared
    @Environment(\.scenePhase) private var scenePhase
    private var showingPairingGuide: Bool {
        if case .pairingGuide = activeSheet { return true }
        return false
    }

    var body: some View {
        Form {
            Section {
                methodRow(title: "一键安装", icon: "bolt", native: false)
                if NativeInstaller.isAvailable {
                    methodRow(title: "原生安装", icon: "iphone", native: true)
                }
            } header: { Group { Text("安装方式") }.font(UX.Fonts.section) }

            if NativeInstaller.isAvailable {
                // The two native notes on their own card.
                Section {
                    if !NativeInstaller.isSystemVersionSupported {
                        InlineIssue(message: AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」。"))
                    }
                    if loopback.developerMode == false {
                        InlineIssue(message: AppText.text("开发者模式未开启，无法原生安装。请到「系统设置 › 隐私与安全性 › 开发者模式」开启并重启确认。"))
                    }
                    Label("App Store 能识别并更新安装的应用", systemImage: "checkmark.seal")
                    Label("可保留数据覆盖 App Store 安装的应用", systemImage: "arrow.triangle.2.circlepath")
                } header: { Group { Text("原生安装") }.font(UX.Fonts.section) }
                Section {
                    pairingRow(kind: .classic, title: "经典配对（免回环）", systemImage: "link",
                               has: hasClassicPairingFile, state: loopback.classicState,
                               identifier: "installation.pairing-classic")
                    channelRow(title: "Wi-Fi 直连通道", systemImage: "wifi",
                               state: loopback.directState,
                               identifier: "installation.direct-channel-status")
                } footer: { Group {
                    if let classicIssue = loopback.classicIssue {
                        Text(verbatim: classicIssue).foregroundStyle(UX.Semantic.warningText)
                    }
                }.font(UX.Fonts.note) }
                Section {
                    pairingRow(kind: .remote, title: "远程配对（本机回环）", systemImage: "link",
                               has: hasRemotePairingFile, state: loopback.remoteState,
                               identifier: "installation.pairing-remote")
                    channelRow(title: "本机回环通道", systemImage: "arrow.triangle.2.circlepath",
                               state: loopback.loopbackState,
                               identifier: "installation.loopback-live-status")
                } footer: { Group {
                    VStack(alignment: .leading, spacing: 6) {
                        if let remoteIssue = loopback.remoteIssue {
                            Text(verbatim: remoteIssue).foregroundStyle(UX.Semantic.warningText)
                        }
                        if !hasClassicPairingFile {
                            Text("免回环直连（Wi-Fi / 个人热点）需用电脑 USB 导出一次经典配对文件（如 JitterbugPair、idevicepair 或 pymobiledevice3）并点经典配对行的「导入」；本机 6 位码配对生成的是远程配对，仅用于 10.7.0.1 回环。两种配对可同时保留。")
                        } else if hasRemotePairingFile {
                            Text("已同时具备免回环直连与 10.7.0.1 回环双通道：连接 Wi-Fi 或开启个人热点时优先免回环直连，否则自动回退至本机回环。")
                        } else {
                            Text("已具备免回环直连能力（Wi-Fi / 个人热点）。如需在无 Wi-Fi 且未开热点时使用 10.7.0.1 回环，可再补充一次本机配对或导入远程配对文件。")
                        }
                    }
                }.font(UX.Fonts.note) }
                Section {
                    if OnDevicePairing.isSupported {
                        Button { UX.tapLight(); pairing.start(); activeSheet = .pairingGuide } label: {
                            actionLabel(hasRemotePairingFile ? "重新本机配对（本机回环）" : "本机配对（本机回环）", systemImage: "iphone.radiowaves.left.and.right", running: pairing.phase.isActive)
                        }
                        .disabled(pairing.phase.isActive).accessibilityIdentifier("installation.pair-on-device")
                    }
                    Button { activeSheet = .installHelp } label: {
                        HStack {
                            Label("安装帮助", systemImage: "questionmark.circle")
                            Spacer()
                            DisclosureChevron()
                        }
                    }
                    .foregroundStyle(UX.Palette.primaryText)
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
            }

            // One-tap notes, right here at the bottom, no sub-page.
            Section {
                Label("无需描述文件或证书", systemImage: "checkmark.seal")
                Label("安装包不会离开这台设备", systemImage: "iphone")
            } header: { Group { Text("一键安装（推荐）") }.font(UX.Fonts.section) } footer: { Group {
                Text("安装时需要联网。安装完成前请勿退出 iPadn。使用代理工具时，请为 api.palera.in 添加直连（DIRECT）规则。")
            }.font(UX.Fonts.note) }
        }
        .toolPage().navigationTitle("安装设置").navigationBarTitleDisplayMode(.inline)
        .task {
            let tryImportPairing = NativeInstaller.isSystemVersionSupported && !hasPairingFile
            loopback.startLiveMonitoring()
            if NativeInstaller.isSystemVersionSupported {
                loopback.beginLiveCheck()
            }
            let imported = await Task.detached(priority: .userInitiated) { () -> Bool in
                guard tryImportPairing else { return false }
                return (try? NativeInstaller.importPairingFileFromDocuments()) ?? false
            }.value
            if imported {
                refreshPairingState()
                store.pairingFileRevision &+= 1
                store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件，正在自动检测通道。")
            }
        }
        .onDisappear {
            loopback.stopLiveMonitoring()
        }
        .compatibleOnChange(of: scenePhase) { phase in
            if phase == .active {
                refreshPairingState()
                if NativeInstaller.isSystemVersionSupported && !hasPairingFile {
                    Task {
                        let imported = (try? await Task.detached(priority: .userInitiated) {
                            try NativeInstaller.importPairingFileFromDocuments()
                        }.value) ?? false
                        if imported {
                            refreshPairingState()
                            store.pairingFileRevision &+= 1
                            store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件，正在自动检测通道。")
                        }
                    }
                }
            }
        }
        .compatibleOnChange(of: store.pairingFileRevision) { _ in
            // Importing or removing a pairing file re-checks at once:
            // all four capsules go back to checking, then land one by
            // one without leaving the page.
            refreshPairingState()
            if NativeInstaller.isSystemVersionSupported {
                loopback.beginLiveCheck()
            }
        }
        .compatibleOnChange(of: pairing.phase) { phase in
            if phase == .finished {
                refreshPairingState()
                store.pairingFileRevision &+= 1
                store.infoMessage = AppText.text("配对完成。安装前请在 LocalDevVPN 中连接。")
            }
        }
        .sheet(item: $activeSheet) { sheet in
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
            case .importPairingFile:
                // Pairing files come as .plist, .mobiledevicepairing, .rppairing or no extension at all.
                // UIKit UIDocumentPickerViewController(asCopy: true) works reliably in self-signed & LiveContainer environments.
                DocumentImportPicker(
                    contentTypes: [.propertyList, .xml, .data, .item]
                ) { urls in
                    handlePickedPairingFile(urls.first)
                }
                .ignoresSafeArea()
            }
        }
        .alert("安装设置", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("知道了", role: .cancel) { issue = nil }
        } message: { Text(issue ?? "") }
    }

    /// One install-method row: tapping selects it in place, the
    /// current method carries a checkmark. No sub-page.
    private func methodRow(title: LocalizedStringKey, icon: String, native: Bool) -> some View {
        Button {
            UX.tapLight()
            store.settings.nativeInstallation = native
        } label: {
            HStack {
                Label(title, systemImage: icon)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                if store.settings.usesNativeInstallation == native {
                    Image(systemName: "checkmark")
                        .font(UX.Fonts.bodySemibold)
                        .foregroundStyle(UX.tint)
                }
            }
        }
        .foregroundStyle(UX.Palette.primaryText)
        .accessibilityIdentifier(native ? "installation.method.native" : "installation.method.automatic")
    }

    private func handlePickedPairingFile(_ url: URL?) {
        activeSheet = nil
        guard let url else { return }
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: url,
                        maxBytes: 64 * 1024,
                        tooLargeError: ToolError.message(AppText.text("这不是有效的配对文件。"))
                    )
                }.value
                let kind = try NativeInstaller.importPairingFile(data, expectedKind: nil)
                refreshPairingState()
                store.pairingFileRevision &+= 1
                store.infoMessage = kind == .classic
                    ? AppText.text("已导入经典配对文件（Wi-Fi / 个人热点免回环直连可用），正在自动检测通道。")
                    : AppText.text("已导入远程配对文件，正在自动检测通道。")
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    /// Three-word capsule, same width for every state, flush right,
    /// text only (BariStore owner rule): 已配对/未验证/未配对/
    /// 已连通/未连接/检测中. State changes never move anything.
    private struct StateCapsule: View {
        enum Kind { case checking, ok, warning, neutral }
        let kind: Kind
        let text: LocalizedStringKey
        var body: some View {
            Text(text)
                .font(UX.Fonts.capsuleSemibold)
                .lineLimit(1)
                .foregroundStyle(kind == .ok ? UX.Semantic.positiveText
                    : kind == .warning ? UX.Semantic.warningText
                    : UX.Palette.secondaryText)
                .frame(width: 64, height: 22)
                .background((kind == .ok ? UX.Semantic.positiveText
                    : kind == .warning ? UX.Semantic.warningText
                    : UX.Palette.secondaryText).opacity(kind == .warning ? 0.16 : 0.14),
                    in: Capsule())
        }
    }

    private func pairingCapsule(_ state: LiveLoopbackMonitor.PairingState) -> some View {
        switch state {
        case .checking: return StateCapsule(kind: .checking, text: "检测中")
        case .verified: return StateCapsule(kind: .ok, text: "已配对")
        case .unverified: return StateCapsule(kind: .neutral, text: "未验证")
        case .failed, .none: return StateCapsule(kind: .warning, text: "未配对")
        }
    }

    private func channelCapsule(_ state: LiveLoopbackMonitor.ChannelState) -> some View {
        switch state {
        case .checking: return StateCapsule(kind: .checking, text: "检测中")
        case .connected: return StateCapsule(kind: .ok, text: "已连通")
        case .disconnected: return StateCapsule(kind: .warning, text: "未连接")
        }
    }

    /// Channel row grouped under its pairing; tapping rechecks
    /// every lane, all four capsules back to checking first.
    private func channelRow(title: LocalizedStringKey, systemImage: String,
                            state: LiveLoopbackMonitor.ChannelState,
                            identifier: String) -> some View {
        Button { loopback.beginLiveCheck() } label: {
            HStack(spacing: 8) {
                Label(title, systemImage: systemImage)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                channelCapsule(state)
            }
        }
        .foregroundStyle(UX.Palette.primaryText)
        .accessibilityIdentifier(identifier)
    }

    /// One pairing kind's row: name, Import/Remove left of the
    /// capsule, capsule flush right. Honest state from the monitor:
    /// green only when verification really passed.
    private func pairingRow(kind: NativeInstaller.PairingKind, title: LocalizedStringKey,
                            systemImage: String, has: Bool,
                            state: LiveLoopbackMonitor.PairingState,
                            identifier: String) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: systemImage)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if has {
                Button("移除", role: .destructive) {
                    do {
                        try NativeInstaller.removePairingFile(kind)
                        refreshPairingState()
                        store.pairingFileRevision &+= 1
                    } catch { issue = error.localizedDescription }
                }
                .buttonStyle(.borderless)
                .font(UX.Fonts.bodySemibold)
                .disabled(busy)
                .accessibilityIdentifier("\(identifier)-remove")
            } else {
                Button("导入") { importPairingFile(kind: kind) }
                    .buttonStyle(.borderless)
                    .font(UX.Fonts.bodySemibold)
                    .disabled(busy || !NativeInstaller.isSystemVersionSupported)
                    .accessibilityIdentifier("\(identifier)-import")
            }
            pairingCapsule(state)
        }
        .accessibilityIdentifier(identifier)
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String, running: Bool) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            if running { ProgressView().transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.15), value: running)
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
                        store.infoMessage = AppText.text("已从 iPadn 文件夹导入配对文件，正在自动检测通道。")
                        return
                    }
                }
            } catch {
                issue = error.localizedDescription
                return
            }
            activeSheet = .importPairingFile(kind ?? .classic)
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
                Text("在「设置」中输入配对码").font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText)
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
        .font(UX.Fonts.value)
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
                } footer: { Group {
                    Text("看不到「开发者模式」时，需要先在该页面开启并按提示重启设备。配对期间 iPadn 会在后台保持运行，完成后自动停止。")
                }.font(UX.Fonts.note) }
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
                        .font(UX.Fonts.capsuleBold)
                        .foregroundStyle(UX.onAccent)
                } else {
                    Text("\(number)")
                        .font(UX.Fonts.capsuleBold)
                        .foregroundStyle(current ? UX.onAccent : Color(.label).opacity(0.75))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(current ? .semibold : .regular))
                Text(detail).font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText)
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
                        helpTopic("本机配对（本机回环）", detail: "无需电脑即可生成 10.7.0.1 回环专用的远程配对文件。点按「本机配对（本机回环）」后，前往「设置 › 隐私与安全性 › 开发者模式」（不是设置首页里的「开发者」），选择「与 iPadn 配对」并输入配对码。修改锁屏密码或系统还原后需要重新配对。")
                    }
                    helpTopic("导入配对文件", detail: "在电脑上为这台设备生成远程配对（RPPairing）或经典配对（Lockdown）文件，放进「文件 › 我的 iPhone › iPadn」后点按对应配对行的「导入」即可，iPadn 会按内容自动识别种类。系统更新、修改锁屏密码或还原后可能需要重新生成。")
                }
                Section("原生安装说明") {
                    Text("通过系统自带的安装服务直接安装，效果与用电脑安装相同：App Store 可识别并正常更新，可直接覆盖同应用且保留数据，安装包不会离开这台设备。")
                        .font(UX.Fonts.value)
                        .foregroundStyle(UX.Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let helpURL {
                    Section {
                        Link(destination: helpURL) {
                            HStack {
                                Text("在线安装文档")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(UX.Fonts.noteSemibold)
                                    .foregroundStyle(UX.Palette.tertiaryText)
                            }
                        }
                        .foregroundStyle(UX.Palette.primaryText)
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
                .font(UX.Fonts.bodyMedium)
                .foregroundStyle(UX.Palette.primaryText)
            Text(detail)
                .font(UX.Fonts.value)
                .foregroundStyle(UX.Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
