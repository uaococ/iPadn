import SwiftUI
import UniformTypeIdentifiers

/// App Store-style account page: profile header, accounts, settings.
struct AccountsView: View {
    @EnvironmentObject private var store: ToolStore

    var body: some View {
        AccountsListContent(store: store)
            .overlay { AccountRemovingOverlay(store: store) }
    }
}

/// Isolated from `ToolStore`'s broad `@Published` updates (owned list, search, settings)
/// so switching accounts or background syncing never forces the entire `List` to rebuild.
private struct AccountsListContent: View {
    private enum ActiveSheet: Identifiable {
        case photoPicker(String)
        case filePicker(String)
        var id: String {
            switch self {
            case .photoPicker(let id): return "photo:\(id)"
            case .filePicker(let id): return "file:\(id)"
            }
        }
    }

    private struct PendingAvatarCrop: Identifiable {
        let id = UUID()
        let accountID: String
        let image: UIImage
        let hasTransparency: Bool
    }

    let store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @ObservedObject private var avatarStore = AccountAvatarStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var signingOut = false
    @State private var headerAway = false
    @State private var activeSheet: ActiveSheet?
    @State private var croppingAvatar: PendingAvatarCrop?
    @State private var loadingAvatarImage = false
    @State private var avatarLoadGeneration = 0
    @State private var avatarLoadTask: Task<Void, Never>?
    private struct StatusCheckAlertContent {
        let title: String
        let message: String
    }

    @State private var checkingAccountID: String?
    @State private var checkingAllAccounts = false
    @State private var statusCheckAlert: StatusCheckAlertContent?
    @State private var nameOrder: AccountNameOrder
    @State private var accountsExpanded = false

    init(store: ToolStore) {
        self.store = store
        _nameOrder = State(initialValue: store.settings.accountNameOrder)
    }

    private var otherAccounts: [AppleAccount] {
        guard let activeID = apple.activeID else { return apple.accounts }
        return apple.accounts.filter { $0.id != activeID }
    }
    /// Tapping anywhere outside the account module collapses it.
    private var collapseAccountsGesture: some Gesture {
        TapGesture().onEnded {
            if accountsExpanded { accountsExpanded = false }
        }
    }

    private var avatarStyleBinding: Binding<AccountAvatarStyle> {
        Binding(
            get: { store.settings.accountAvatarStyle },
            set: { newStyle in
                if store.settings.accountAvatarStyle != newStyle {
                    store.settings.accountAvatarStyle = newStyle
                }
            }
        )
    }

    private var nameOrderBinding: Binding<AccountNameOrder> {
        Binding(
            get: { nameOrder },
            set: { newOrder in
                nameOrder = newOrder
                if store.settings.accountNameOrder != newOrder {
                    store.settings.accountNameOrder = newOrder
                }
            }
        )
    }

    var body: some View {
        List {
            Section {
                PageHeader(title: "设置")
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .simultaneousGesture(collapseAccountsGesture)
                if let account = apple.active {
                    HStack(spacing: 14) {
                        // Keep `AccountAvatar` outside `Menu`'s label with `isEnabled = true` so
                        // `.revealDelete`'s disabled state never dims/masks the avatar while swiping.
                        ZStack {
                            AccountAvatar(account: account, size: 60, nameOrder: nameOrder)
                                .environment(\.isEnabled, true)
                            Menu {
                                accountCustomizationMenu(for: account)
                            } label: {
                                Circle()
                                    .fill(Color.clear)
                                    .frame(width: 60, height: 60)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("自定义账号头像与姓名顺序")
                            .accessibilityIdentifier("account.avatar-menu")
                        }
                        .frame(width: 60, height: 60)

                        Button {
                            UX.feedback()
                            withAnimation(UX.motion(reduceMotion)) {
                                accountsExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                ActiveAccountHeaderDetails(account: account, nameOrder: nameOrder,
                                                           isChecking: checkingAccountID == account.id)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                DisclosureChevron(rotated: accountsExpanded)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AccountRowButtonStyle())
                        .accessibilityIdentifier("account." + account.id)
                        .accessibilityHint(AppText.text("当前下载账号，点按展开或收起，侧滑移除"))
                    }
                    .padding(.vertical, 6)
                    // The reveal row already pads its content 20pt horizontally; an extra
                    // leading/trailing inset here would push the avatar and chevron 20pt
                    // in from the other account rows below.
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(
                        CompatibleCardShape(
                            top: CardSection<EmptyView, EmptyView>.cornerRadius,
                            bottom: accountsExpanded ? 0 : CardSection<EmptyView, EmptyView>.cornerRadius
                        )
                        .fill(UX.Palette.card)
                        // Expand: square the bottom corners instantly so the incoming rows
                        // meet a flush edge (no ~1s notch at the seam). Collapse: wait until
                        // the rows below have left before rounding the corners back.
                        .animation(accountsExpanded ? nil : .easeOut(duration: 0.25).delay(0.45), value: accountsExpanded)
                    )
                    .revealDelete(id: "account." + account.id, enabled: true,
                                  grouping: .first,
                                  separatorInset: 74, title: "移除") { removeAccount(account) }
                    .contextMenu {
                        accountCustomizationMenu(for: account)
                    } preview: {
                        AccountContextPreview(account: account, nameOrder: nameOrder, isActive: true)
                    }

                    if accountsExpanded {
                        ForEach(Array(otherAccounts.reversed())) { account in
                            accountListRow(account, isFirst: false)
                        }
                        Button { store.accountNav.push(.login); UX.feedback() } label: { Label("添加账号", systemImage: "plus") }
                            .foregroundStyle(UX.Palette.primaryText)
                        Button { signingOut = true } label: { Label("退出登录", systemImage: "minus") }
                            .foregroundStyle(UX.Palette.primaryText)
                            .actionConfirmation(isPresented: $signingOut, title: "退出当前账号？", message: "账号仍会保留，可随时切换回来。", confirmTitle: "退出登录") {
                                apple.select(nil)
                            }
                    }

                } else {
                    NavigationLink(value: AccountRoute.login) {
                        HStack(spacing: 14) {
                            AccountAvatar(account: nil, size: 60)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("登录 Apple 账户").font(.title3.weight(.semibold))
                            }
                        }.padding(.vertical, 6)
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 0, trailing: 20))
                    .listRowBackground(
                        CompatibleCardShape(
                            top: CardSection<EmptyView, EmptyView>.cornerRadius,
                            bottom: CardSection<EmptyView, EmptyView>.cornerRadius
                        )
                        .fill(UX.Palette.card)
                    )
                }
            }
            if let error = apple.accountStorageError { Section { InlineIssue(message: error) }.simultaneousGesture(collapseAccountsGesture) }
            if apple.active == nil && !apple.accounts.isEmpty {
                Section {
                    if apple.accounts.count > 3 {
                        Button {
                            UX.feedback()
                            withAnimation(UX.motion(reduceMotion)) {
                                accountsExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Label("已保存的账号", systemImage: "person.2")
                                    .foregroundStyle(UX.Palette.primaryText)
                                Spacer(minLength: 8)
                                Text("\(apple.accounts.count)")
                                    .font(UX.Fonts.value.monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                                DisclosureChevron(rotated: accountsExpanded)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AccountRowButtonStyle())
                        .accessibilityIdentifier("accounts.toggle-others")
                    }
                    if apple.accounts.count <= 3 || accountsExpanded {
                        ForEach(Array(apple.accounts.reversed())) { account in
                            accountListRow(account, isFirst: account.id == apple.accounts.last?.id)
                        }
                    }
                    Button { store.accountNav.push(.login); UX.feedback() } label: { Label("添加账号", systemImage: "plus") }
                        .foregroundStyle(UX.Palette.primaryText)
                } header: { Group { Text("账号") }.font(UX.Fonts.section) } footer: { Group {
                    Text(apple.accounts.contains(where: \.needsReauthentication)
                         ? "点按切换下载账号，点按带「重新登录」标记的账号可补全登录凭据，侧滑可移除。"
                         : "点按切换下载账号，侧滑移除。")
                }.font(UX.Fonts.note) }
            }
            Section {
                NavigationLink(value: AccountRoute.settings(.downloads)) {
                    Label("下载", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.downloads")
                NavigationLink(value: AccountRoute.settings(.notifications)) {
                    Label("通知", systemImage: "bell.badge")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.notifications")
                NavigationLink(value: AccountRoute.settings(.follow)) {
                    Label("关注", systemImage: "bell")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.follow")
                NavigationLink(value: AccountRoute.installation) {
                    Label("安装设置", systemImage: "arrow.down.app")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.installation")
                NavigationLink(value: AccountRoute.settings(.sources)) {
                    Label("历史版本来源", systemImage: "clock.arrow.circlepath")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.sources")
                NavigationLink(value: AccountRoute.settings(.translation)) {
                    Label("翻译语言包", systemImage: "character.bubble")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.translation")
                NavigationLink(value: AccountRoute.credentials) {
                    Label("账号与设备标识", systemImage: "key")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.credentials")
                NavigationLink(value: AccountRoute.settings(.maintenance)) {
                    Label("备份与恢复", systemImage: "wrench.and.screwdriver")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                    .accessibilityIdentifier("settings.page.maintenance")
            }
            Section {
                Text(verbatim: "iPadn \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    .font(UX.Fonts.note)
                    .foregroundStyle(UX.Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowBackground(Color.clear)
            }
            .listRowSeparator(.hidden)
            .simultaneousGesture(collapseAccountsGesture)
        }
        .animation(UX.motion(reduceMotion), value: apple.accounts.map(\.id))
        .onReceive(store.$settings.map(\.accountNameOrder).removeDuplicates()) { updated in
            if nameOrder != updated { nameOrder = updated }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .photoPicker(let accountID):
                PhotoLibraryImagePicker { provider in
                    if activeSheet?.id == sheet.id { activeSheet = nil }
                    guard let provider else { return }
                    preparePickedPhoto(provider, for: accountID)
                }
                .ignoresSafeArea()
            case .filePicker(let accountID):
                DocumentImportPicker(contentTypes: [.image]) { urls in
                    if activeSheet?.id == sheet.id { activeSheet = nil }
                    guard let picked = urls.first else { return }
                    preparePickedAvatarFile(picked, for: accountID)
                }
                .ignoresSafeArea()
            }
        }
        .fullScreenCover(item: $croppingAvatar) { pending in
            AvatarCropView(
                image: pending.image,
                hasTransparency: pending.hasTransparency,
                onCancel: {
                    if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                },
                onConfirm: { cropRect in
                    do {
                        try await avatarStore.saveCropped(image: pending.image, cropRect: cropRect, for: pending.accountID)
                        UX.feedback()
                        if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                        store.infoMessage = AppText.text("已更新账号头像")
                    } catch {
                        if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                        await presentDeferredError(error.localizedDescription)
                    }
                }
            )
            .ignoresSafeArea()
        }
        .overlay {
            if loadingAvatarImage {
                ZStack {
                    Color.black.opacity(0.08).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView("正在加载图片…")
                        Button("取消") { cancelAvatarLoad() }
                            .font(UX.Fonts.value)
                    }
                    .padding(20)
                    .background(UX.Palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                }
            }
        }
        .onDisappear { cancelAvatarLoad() }
        .toolPage().rootTabBar("设置", headerScrolledAway: headerAway)
        .alert(statusCheckAlert?.title ?? AppText.text("账号状态"),
               isPresented: Binding(get: { statusCheckAlert != nil }, set: { if !$0 { statusCheckAlert = nil } })) {
            Button("好", role: .cancel) { statusCheckAlert = nil }
        } message: {
            if let alert = statusCheckAlert {
                Text(verbatim: alert.message)
            }
        }
    }

    @ViewBuilder
    private func accountListRow(_ account: AppleAccount, isFirst: Bool) -> some View {
        let isActive = !account.needsReauthentication && account.id == apple.activeID
        Button {
            if account.needsReauthentication {
                store.accountNav.push(.reauthenticate(account.id))
                UX.feedback()
            } else {
                guard apple.activeID != account.id else { return }
                apple.select(account.id)
                UX.feedback()
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(account: account, size: 36, nameOrder: nameOrder)
                VStack(alignment: .leading, spacing: 2) {
                    let displayName = account.displayName(order: nameOrder)
                    let textLimit = dynamicTypeSize.isAccessibilitySize ? 2 : 1
                    Text(displayName)
                        .foregroundStyle(UX.Palette.primaryText)
                        .lineLimit(textLimit)
                    if displayName.caseInsensitiveCompare(account.id) != .orderedSame {
                        Text(account.id)
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .lineLimit(textLimit)
                    }
                    if let country = StoreService.country(forStorefront: account.storeFront) {
                        let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !credit.isEmpty {
                            Text("商店地区：\(country) · 余额：\(credit)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(textLimit)
                        } else {
                            Text("商店地区：\(country)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(textLimit)
                        }
                    }
                    if account.needsReauthentication {
                        Text("需重新登录以恢复下载凭据")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Semantic.warningText)
                            .lineLimit(textLimit)
                    }
                }
                Spacer(minLength: 8)
                if checkingAccountID == account.id {
                    ProgressView().controlSize(.small)
                } else if account.needsReauthentication {
                    TagBadge(text: "重新登录", tint: .orange)
                    Image(systemName: "chevron.forward")
                        .font(UX.Fonts.noteSemibold)
                        .foregroundStyle(UX.Palette.tertiaryText)
                } else if isActive {
                    Image(systemName: "checkmark")
                        .font(UX.Fonts.bodySemibold)
                        .foregroundStyle(.tint)
                        .accessibilityLabel("当前账号")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AccountRowButtonStyle())
        .accessibilityHint(account.needsReauthentication
                           ? AppText.text("点按输入密码重新登录此账号")
                           : (isActive ? AppText.text("当前下载账号") : AppText.text("切换到此账号")))
        .accessibilityIdentifier("account." + account.id)
        .revealDelete(id: "account." + account.id, enabled: true,
                      grouping: isFirst ? .first : .middle,
                      // Text starts after the 20pt margin, 36pt avatar and 12pt gap.
                      separatorInset: 68, title: "移除") { removeAccount(account) }
        .contextMenu {
            accountCustomizationMenu(for: account)
        } preview: {
            AccountContextPreview(account: account, nameOrder: nameOrder, isActive: isActive)
        }
    }

    @ViewBuilder
    private func accountCustomizationMenu(for account: AppleAccount) -> some View {
        if !account.needsReauthentication {
            Button {
                checkStatusAndBalance(for: account)
            } label: {
                Label("检查状态与余额", systemImage: "checkmark.shield")
            }
            .disabled(checkingAccountID != nil || checkingAllAccounts)
            if apple.accounts.filter({ !$0.needsReauthentication }).count > 1 {
                Button {
                    checkAllAccountBalances()
                } label: {
                    Label("检查全部账号余额", systemImage: "arrow.clockwise")
                }
                .disabled(checkingAccountID != nil || checkingAllAccounts)
            }
            Button {
                UX.feedback()
                store.accountNav.push(.reauthenticate(account.id))
            } label: {
                Label("重新验证登录", systemImage: "person.badge.key")
            }
            Divider()
        }
        Button {
            activeSheet = .photoPicker(account.id)
        } label: {
            Label("从相册选择头像", systemImage: "photo.on.rectangle")
        }
        Button {
            activeSheet = .filePicker(account.id)
        } label: {
            Label("从文件选择头像", systemImage: "folder")
        }
        if avatarStore.hasCustomAvatar(for: account.id) {
            Button(role: .destructive) {
                avatarStore.remove(for: account.id)
                UX.feedback()
                store.infoMessage = AppText.text("已移除自定义头像")
            } label: {
                Label("移除自定义头像", systemImage: "trash")
            }
        }
        Divider()
        Menu {
            Picker("默认头像样式", selection: avatarStyleBinding) {
                ForEach(AccountAvatarStyle.allCases) { option in
                    Text(verbatim: option.title).tag(option)
                }
            }
        } label: {
            Label("默认头像样式", systemImage: "globe")
        }
        Menu {
            Picker("账号姓名顺序", selection: nameOrderBinding) {
                ForEach(AccountNameOrder.allCases) { option in
                    Text(verbatim: option.title).tag(option)
                }
            }
        } label: {
            Label("姓名显示顺序", systemImage: "textformat")
        }
    }

    private func checkStatusAndBalance(for account: AppleAccount) {
        guard checkingAccountID == nil, !checkingAllAccounts else { return }
        checkingAccountID = account.id
        UX.feedback()
        Task {
            defer {
                if checkingAccountID == account.id { checkingAccountID = nil }
            }
            do {
                let result = try await apple.checkAccountStatus(account, useCache: true)
                UX.success()
                await ModalPresentationGate.waitUntilDismissed()
                statusCheckAlert = StatusCheckAlertContent(
                    title: AppText.text("账号状态"),
                    message: statusAlertMessage(for: result)
                )
            } catch AppleLoginError.verificationRequired {
                await presentDeferredError(AppText.text("Apple 要求对此账号进行双重认证，请先切换到此账号或重新登录验证。"))
            } catch AppleAuthError.reauthenticationRequired {
                await presentDeferredError(AppText.text("此账号缺少本地密码或凭据已失效，请重新登录。"))
            } catch is CancellationError {
            } catch {
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    private func checkAllAccountBalances() {
        guard checkingAccountID == nil, !checkingAllAccounts else { return }
        var targets: [AppleAccount] = []
        if let active = apple.active, !active.needsReauthentication {
            targets.append(active)
        }
        targets.append(contentsOf: otherAccounts.filter { !$0.needsReauthentication })
        guard !targets.isEmpty else { return }

        checkingAllAccounts = true
        UX.feedback()
        Task {
            defer {
                checkingAccountID = nil
                checkingAllAccounts = false
            }
            var lines: [String] = []
            for (index, target) in targets.enumerated() {
                if Task.isCancelled { return }
                checkingAccountID = target.id
                let label = target.displayName(order: nameOrder)
                do {
                    let result = try await apple.checkAccountStatus(target, useCache: true)
                    let regionPrefix = result.storeCountry.map { "[\($0)] " } ?? ""
                    let balanceLabel: String
                    switch result.balance {
                    case .amount(let formatted):
                        balanceLabel = formatted
                    case .none:
                        balanceLabel = AppText.text("暂无余额")
                    case .unavailable:
                        balanceLabel = AppText.text("未返回")
                    }
                    lines.append("\(regionPrefix)\(label)：\(balanceLabel)")
                } catch AppleLoginError.verificationRequired {
                    lines.append("\(label)：\(AppText.text("需双重认证"))")
                } catch AppleAuthError.reauthenticationRequired {
                    lines.append("\(label)：\(AppText.text("需重新登录"))")
                } catch is CancellationError {
                    return
                } catch {
                    lines.append("\(label)：\(AppText.text("检查失败"))")
                }
                if index + 1 < targets.count {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            guard !Task.isCancelled, !lines.isEmpty else { return }
            UX.success()
            await ModalPresentationGate.waitUntilDismissed()
            statusCheckAlert = StatusCheckAlertContent(
                title: AppText.text("全部账号余额"),
                message: lines.joined(separator: "\n")
            )
        }
    }

    private func statusAlertMessage(for result: AppleService.AccountStatusCheckResult) -> String {
        var lines: [String] = []
        lines.append(result.accountID)
        lines.append(AppText.text("状态：正常"))
        if let country = result.storeCountry {
            lines.append(AppText.text("商店地区：\(country)"))
        }
        switch result.balance {
        case .amount(let formatted):
            lines.append(AppText.text("账户余额：\(formatted)"))
        case .none:
            lines.append(AppText.text("账户余额：暂无余额"))
        case .unavailable:
            lines.append(AppText.text("账户余额：未返回"))
        }
        return lines.joined(separator: "\n")
    }

    private func cancelAvatarLoad() {
        avatarLoadGeneration &+= 1
        avatarLoadTask?.cancel()
        avatarLoadTask = nil
        loadingAvatarImage = false
    }

    private func presentDeferredError(_ message: String) async {
        await ModalPresentationGate.waitUntilDismissed()
        guard !Task.isCancelled else { return }
        store.errorMessage = message
    }

    private func preparePickedPhoto(_ provider: NSItemProvider, for accountID: String) {
        avatarLoadTask?.cancel()
        avatarLoadGeneration &+= 1
        let generation = avatarLoadGeneration
        loadingAvatarImage = true
        let tooLarge = ToolError.message(AppText.text("图片文件过大，请选择 25 MB 以内的图片"))
        let unreadable = ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        avatarLoadTask = Task {
            defer {
                if avatarLoadGeneration == generation {
                    loadingAvatarImage = false
                    avatarLoadTask = nil
                }
            }
            do {
                let data = try await PhotoLibraryImagePicker.loadImageData(
                    from: provider,
                    maxBytes: AccountAvatarStore.maxImportBytes,
                    tooLargeError: tooLarge,
                    unreadableError: unreadable
                )
                try Task.checkCancellation()
                let preview = try await Task.detached(priority: .userInitiated) {
                    try AccountAvatarStore.prepareCropPreview(from: data)
                }.value
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                croppingAvatar = PendingAvatarCrop(
                    accountID: accountID,
                    image: preview.image,
                    hasTransparency: preview.hasTransparency
                )
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    private func preparePickedAvatarFile(_ url: URL, for accountID: String) {
        avatarLoadTask?.cancel()
        avatarLoadGeneration &+= 1
        let generation = avatarLoadGeneration
        loadingAvatarImage = true
        let tooLarge = ToolError.message(AppText.text("图片文件过大，请选择 25 MB 以内的图片"))
        avatarLoadTask = Task {
            defer {
                if avatarLoadGeneration == generation {
                    loadingAvatarImage = false
                    avatarLoadTask = nil
                }
            }
            do {
                let preview = try await Task.detached(priority: .userInitiated) {
                    let data = try DocumentImportReader.readData(
                        from: url,
                        maxBytes: AccountAvatarStore.maxImportBytes,
                        tooLargeError: tooLarge
                    )
                    return try AccountAvatarStore.prepareCropPreview(from: data)
                }.value
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                croppingAvatar = PendingAvatarCrop(
                    accountID: accountID,
                    image: preview.image,
                    hasTransparency: preview.hasTransparency
                )
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    /// Removing an account is immediate (item 96): no confirmation,
    /// no success message. Downloaded packages are kept.
    private func removeAccount(_ account: AppleAccount) {
        Task {
            do { try await store.deleteAccount(account.id); UX.success(); store.infoMessage = AppText.text("已移除账号") }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}

/// Dedicated long-press context menu preview card so UIKit lifts a clean,
/// uniformly rounded surface matching the inset-grouped list row width
/// instead of shrinking or flashing the `.revealDelete` backing & separator.
private struct AccountContextPreview: View {
    let account: AppleAccount
    let nameOrder: AccountNameOrder
    let isActive: Bool

    private static var preferredCardWidth: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let sceneWidth = scenes
            .first(where: { $0.activationState == .foregroundActive })?
            .coordinateSpace.bounds.width
            ?? scenes.first?.coordinateSpace.bounds.width
            ?? 390
        // Match the inset-grouped card width on iPhone/Slide Over (~width - 36pt)
        // while keeping a natural max width on iPad.
        return min(max(sceneWidth - 36, 260), 420)
    }

    var body: some View {
        let displayName = account.displayName(order: nameOrder)
        let country = StoreService.country(forStorefront: account.storeFront)
        let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: isActive ? 14 : 12) {
            AccountAvatar(account: account, size: isActive ? 60 : 44, nameOrder: nameOrder)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(isActive ? .title3.weight(.semibold) : .headline)
                        .foregroundStyle(UX.Palette.primaryText)
                        .lineLimit(1)
                    if isActive {
                        TagBadge(text: "当前账号", tint: UX.tint)
                    }
                }
                if displayName.caseInsensitiveCompare(account.id) != .orderedSame {
                    Text(account.id)
                        .font(isActive ? .subheadline : .footnote)
                        .foregroundStyle(UX.Palette.secondaryText)
                        .lineLimit(1)
                }
                if let country {
                    if !credit.isEmpty {
                        Text("商店地区：\(country) · 余额：\(credit)")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Palette.tertiaryText)
                            .lineLimit(1)
                    } else {
                        Text("商店地区：\(country)")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Palette.tertiaryText)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, isActive ? 20 : 18)
        .padding(.vertical, isActive ? 16 : 14)
        .frame(width: Self.preferredCardWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(UX.Palette.card)
    }
}

private struct ActiveAccountHeaderDetails: View {
    let account: AppleAccount
    let nameOrder: AccountNameOrder
    var isChecking: Bool = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let displayName = account.displayName(order: nameOrder)
        let textLimit = dynamicTypeSize.isAccessibilitySize ? 2 : 1
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(textLimit)
                if displayName.caseInsensitiveCompare(account.id) != .orderedSame {
                    Text(account.id)
                        .font(UX.Fonts.value)
                        .foregroundStyle(UX.Palette.secondaryText)
                        .lineLimit(textLimit)
                }
                if let country = StoreService.country(forStorefront: account.storeFront) {
                    let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !credit.isEmpty {
                        Text("商店地区：\(country) · 余额：\(credit)")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Palette.tertiaryText)
                    } else {
                        Text("商店地区：\(country)")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Palette.tertiaryText)
                    }
                }
            }
            if isChecking {
                Spacer(minLength: 4)
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// Keeps the row avatar and text crisp on tap instead of dimming the whole row,
/// preventing the circular avatar from flashing during account switches.
private struct AccountRowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.revealSuppressesPress) private var suppressesPress
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .environment(\.isEnabled, enabled || suppressesPress)
            .opacity(enabled || suppressesPress ? 1 : 0.4)
            .scaleEffect(pressed && !reduceMotion ? 0.988 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.08 : 0.16), value: pressed)
    }
}

private struct AccountRemovingOverlay: View {
    @ObservedObject var store: ToolStore

    var body: some View {
        if store.accountRemoving != nil {
            ZStack {
                Color.black.opacity(0.08).ignoresSafeArea()
                ProgressView("正在移除账号…")
                    .padding(20)
                    .background(UX.Palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            }
        }
    }
}

/// Step 2 of Apple sign-in: a dedicated two-factor page with six digit boxes.
/// Submits automatically once six digits are entered.
struct VerificationStep: View {
    let account: String
    @Binding var code: String
    let busy: Bool
    let issue: String?
    var submitTitle = AppText.text("验证")
    /// False while iPadn is still asking Apple to send a code.
    var sent = true
    /// True once verification succeeded and the sheet is dismissing; prevents
    /// re-focusing the code field (and bouncing the keyboard) during dismissal.
    var dismissPending = false
    /// Asks Apple to send a new code; nil hides the button.
    var resend: (() -> Void)? = nil
    let submit: () -> Void
    var changeAccount: (() -> Void)? = nil
    @State private var showingHelp = false
    @State private var resendAvailableAt = Date().addingTimeInterval(30)
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield.fill").font(.system(size: 56)).foregroundStyle(.tint)
                .padding(.top, 12).accessibilityHidden(true)
            Text("双重认证").font(.title.weight(.bold))
            Text(sent ? "如“\(account)”的账号和密码正确，受信任设备会收到登录请求；在设备上点按「允许」后请输入显示的 6 位验证码。若未收到提示，请核对账号密码或在系统设置中手动获取验证码。"
                 : "正在请求 Apple 向“\(account)”的受信任设备发送验证码…")
                .font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VerificationCodeField(code: $code, disabled: busy || dismissPending || !sent) { _ in submit() }
                .padding(.vertical, 6)
            if busy {
                HStack(spacing: 8) { ProgressView(); Text("正在验证…").font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText) }
            } else if let issue {
                Text(issue).font(UX.Fonts.note).foregroundStyle(UX.Semantic.dangerText).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: submit) { Text(submitTitle).frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(busy || code.count != 6)
                .accessibilityIdentifier("apple.verification.submit")
            if let resend {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let wait = Int(resendAvailableAt.timeIntervalSince(context.date).rounded(.up))
                    Button(wait > 0 ? "重新发送验证码（\(wait) 秒）" : "重新发送验证码") {
                        resendAvailableAt = Date().addingTimeInterval(30)
                        resend()
                    }
                    .font(UX.Fonts.value).disabled(busy || !sent || wait > 0)
                    .accessibilityIdentifier("apple.verification.resend")
                }
            }
            Button("没有收到验证码？") { showingHelp = true }.font(UX.Fonts.value)
            if let changeAccount {
                Button("修改账号或密码", action: changeAccount).font(UX.Fonts.value).disabled(busy)
            }
        }
        .alert("获取验证码", isPresented: $showingHelp) {
            Button("好", role: .cancel) { }
        } message: {
            Text("验证码只会发到登录了这个 Apple 账户的 iPhone、iPad 或 Mac，不会发短信。\n1. 请先确认账号邮箱与密码无误（Apple 防枚举机制不会在验证前提示密码错误）。\n2. 在受信任设备上出现「Apple 账户登录请求」时点按「允许」。\n3. 没有出现时，可以在那台设备的「设置 › [你的姓名] › 登录与安全 › 获取验证码」中获取，同样可以用来验证。\n4. 仍然没有收到，点按「重新发送验证码」。频繁请求时 Apple 可能会暂时不发送，请稍候再试。\n\n获取免费应用时也需要验证，是因为 Apple 账户要求免费下载输入密码。可以在登录了该账户的设备上打开「设置 › 媒体与购买项目 › 密码设置」，关闭「免费下载」的「需要密码」（使用面容 ID 购买时没有这个选项）。")
        }
    }
}

/// Step 1 of Apple sign-in, App Store style.
struct LoginView: View {
    let initialAccountID: String?
    let onSignedIn: (() -> Void)?
    init(initialAccountID: String? = nil, onSignedIn: (() -> Void)? = nil) {
        self.initialAccountID = initialAccountID
        self.onSignedIn = onSignedIn
        _email = State(initialValue: initialAccountID ?? "")
    }
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var showPassword = false
    @State private var code = ""
    @State private var busy = false
    @State private var verifying = false
    @State private var dismissPending = false
    @State private var failure: String?
    @State private var loginTask: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case email, password }
    private var canSubmit: Bool {
        !busy && !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && (!verifying || code.count == 6)
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                if verifying {
                    VerificationStep(account: email.trimmingCharacters(in: .whitespacesAndNewlines), code: $code,
                                     busy: busy, issue: failure, submitTitle: AppText.text("验证并登录"),
                                     dismissPending: dismissPending, resend: resendCode, submit: submit,
                                     changeAccount: { verifying = false; code = ""; failure = nil; focus = .password })
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    credentials.transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .animation(.compatibleSnappy, value: verifying)
            .frame(maxWidth: 460).padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(UX.Palette.pageBackground.ignoresSafeArea())
        .navigationTitle("").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy)
        .toolbar {
            if busy { ToolbarItem(placement: .compatibleTopBarTrailing) { Button("取消") { loginTask?.cancel() } } }
        }
        .onDisappear { loginTask?.cancel() }
    }

    private var credentials: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "person.crop.circle.fill").font(.system(size: 64)).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(initialAccountID == nil ? "登录 Apple 账户" : "重新登录").font(.title.weight(.bold))
                Text(initialAccountID == nil ? "用于同步已购项目和下载你拥有许可的应用。"
                     : "当前登录已失效，请输入此账号现在使用的密码。")
                    .font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText).multilineTextAlignment(.center)
            }.padding(.top, 12)
            VStack(spacing: 0) {
                TextField("邮箱或电话号码", text: $email)
                    .textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .email).submitLabel(.next).onSubmit { focus = .password }
                    .padding(.horizontal, 16).frame(minHeight: 50)
                Divider().padding(.leading, 16)
                HStack(spacing: 8) {
                    Group {
                        if showPassword {
                            TextField("密码", text: $password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("密码", text: $password)
                        }
                    }
                    .textContentType(.password)
                    .focused($focus, equals: .password).submitLabel(.go)
                    .onSubmit { if canSubmit { submit() } }
                    Button {
                        UX.tapSoft()
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .font(UX.Fonts.value)
                            .foregroundStyle(UX.Palette.secondaryText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showPassword ? AppText.text("隐藏密码") : AppText.text("显示密码"))
                }
                .padding(.leading, 16).padding(.trailing, 4).frame(minHeight: 50)
            }
            .disabled(busy)
            .background(UX.Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle.fill").font(UX.Fonts.note).foregroundStyle(UX.Semantic.dangerText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: submit) {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(UX.onAccent) }
                    Text(busy ? "正在登录…" : "继续")
                }.frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle()).disabled(!canSubmit)
            Label("你的账号信息仅保存在这台设备上。", systemImage: "lock.fill")
                .font(UX.Fonts.note).foregroundStyle(UX.Palette.secondaryText).multilineTextAlignment(.center)
        }
        .onAppear { if email.isEmpty { focus = .email } else if password.isEmpty { focus = .password } }
    }

    /// Signing in again without a code makes Apple send a new one.
    private func resendCode() {
        guard !busy else { return }
        busy = true; failure = nil; code = ""
        loginTask = Task {
            defer { busy = false; loginTask = nil }
            do {
                try await apple.login(email: email, password: password, code: "", useCache: true)
                // Signed in without a code this time.
                dismissPending = true; showPassword = false; password = ""; UX.success(); onSignedIn?(); dismiss()
            } catch AppleLoginError.verificationRequired {
                failure = nil
            } catch is CancellationError {
            } catch { failure = error.localizedDescription }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        focus = nil; busy = true; failure = nil
        loginTask = Task {
            defer { busy = false; loginTask = nil }
            do {
                try await apple.login(email: email, password: password, code: verifying ? code : "", useCache: true)
                dismissPending = true; showPassword = false; password = ""; code = ""; UX.success(); onSignedIn?(); dismiss()
            } catch AppleLoginError.verificationRequired {
                verifying = true; code = ""
            } catch is CancellationError {
                failure = AppText.text("登录已取消，可以重新尝试。")
            } catch {
                failure = error.localizedDescription
                code = ""
            }
        }
    }
}

/// Re-verification of the current account (no password), same two-factor page.
struct ExistingAccountVerificationView: View {
    /// When Apple last signed in without a code here. Asked again soon after,
    /// signing in silently evidently did not satisfy Apple: stop and ask for a code.
    @MainActor private static var lastSilentSignIn: Date?
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    let codeAlreadySent: Bool
    let onVerified: () -> Void
    @State private var code = ""
    @State private var busy = false
    @State private var dismissPending = false
    @State private var issue: String?
    @State private var sent: Bool

    init(
        accountID: String,
        codeAlreadySent: Bool = false,
        initialIssue: String? = nil,
        onVerified: @escaping () -> Void
    ) {
        self.accountID = accountID
        self.codeAlreadySent = codeAlreadySent
        self.onVerified = onVerified
        _sent = State(initialValue: codeAlreadySent)
        _issue = State(initialValue: initialIssue)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VerificationStep(account: accountID, code: $code, busy: busy, issue: issue,
                                 submitTitle: AppText.text("验证并继续"), sent: sent,
                                 dismissPending: dismissPending, resend: requestCode, submit: verify)
                    .frame(maxWidth: 460).padding(24).frame(maxWidth: .infinity)
            }
            .background(UX.Palette.pageBackground.ignoresSafeArea())
            .navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismissPending = true; dismiss() }.disabled(busy) }
            }
            .task {
                if !codeAlreadySent { requestCode() }
            }
        }
    }

    /// Makes Apple send the code this page asks for. If Apple signs in without
    /// one, the action that needed verification simply continues.
    private func requestCode() {
        guard !busy else { return }
        busy = true; issue = nil; sent = false
        Task {
            defer { busy = false }
            do {
                if try await apple.requestVerificationCode(expectedID: accountID, useCache: true) {
                    sent = true
                } else if let last = Self.lastSilentSignIn, Date().timeIntervalSince(last) < 60 {
                    // Signed in, yet the store still wants verification: only a code helps.
                    Self.lastSilentSignIn = nil
                    sent = true
                    issue = AppText.text("Apple 仍要求验证此账号。请在登录了该账户的设备上打开「设置 › [你的姓名] › 登录与安全 › 获取验证码」，输入显示的验证码。")
                } else {
                    Self.lastSilentSignIn = Date()
                    dismissPending = true
                    UX.success(); onVerified(); dismiss()
                }
            } catch is CancellationError {
                issue = AppText.text("请求已取消，可以点按「重新发送验证码」"); sent = true
            } catch {
                issue = error.localizedDescription; sent = true
            }
        }
    }

    private func verify() {
        guard !busy, code.count == 6 else { return }
        busy = true; issue = nil
        Task {
            defer { busy = false }
            do {
                try await apple.verifyCurrentAccount(code: code, expectedID: accountID, useCache: true)
                dismissPending = true
                code = ""; UX.success()
                onVerified()
                dismiss()
            } catch is CancellationError {
                issue = AppText.text("验证已取消，请重试")
            } catch {
                issue = error.localizedDescription
                code = ""
            }
        }
    }
}
