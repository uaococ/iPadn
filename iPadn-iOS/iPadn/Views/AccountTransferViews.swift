import SwiftUI

/// Optional-password full backup export sheet including cookies, tokens, passwords, and device identity.
struct BackupExportSheet: View {
    let accountCount: Int
    let signedInCount: Int
    let deviceGUID: String
    let onExport: (String?) throws -> URL
    let onPreparedFile: (URL) -> Void
    let onCancel: () -> Void

    private enum PasswordFocus: Hashable {
        case primary, confirm
    }

    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var showPassword = false
    @State private var exporting = false
    @State private var confirmingPlaintext = false
    @State private var localError: String?
    @FocusState private var focusedField: PasswordFocus?

    private var passwordsMismatch: Bool {
        !password.isEmpty && !confirmPassword.isEmpty && password != confirmPassword
    }

    private var canSubmit: Bool {
        !exporting && (password.isEmpty || password == confirmPassword)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("应用与设置", value: AppText.text("设置、版本来源、关注与搜索"))
                    LabeledContent("Apple 账号") {
                        Text(accountSummary)
                            .monospacedDigit()
                            .foregroundStyle(UX.Palette.secondaryText)
                    }
                    LabeledContent("设备标识") {
                        Text(deviceGUID)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(UX.Palette.secondaryText)
                    }
                } header: { Group {
                    Text("完整备份内容")
                }.font(UX.Fonts.section) } footer: { Group {
                    Text("包含设置、版本来源、关注与应用记录、最近搜索，以及 Apple 账号登录状态与设备信息；不包含已下载的安装包。")
                }.font(UX.Fonts.note) }

                Section {
                    HStack(spacing: 8) {
                        Group {
                            if showPassword {
                                TextField("加密密码（留空则不加密）", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("加密密码（留空则不加密）", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        .textContentType(.oneTimeCode)
                        .submitLabel(password.isEmpty ? .done : .next)
                        .focused($focusedField, equals: .primary)
                        .onSubmit {
                            if !password.isEmpty { focusedField = .confirm }
                            else { requestExport() }
                        }
                        .accessibilityIdentifier("settings.backup.export-password")
                        Button {
                            UX.tapSoft()
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .font(UX.Fonts.value)
                                .foregroundStyle(UX.Palette.secondaryText)
                                .frame(minWidth: 36, minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPassword ? AppText.text("隐藏密码") : AppText.text("显示密码"))
                    }
                    if !password.isEmpty {
                        Group {
                            if showPassword {
                                TextField("再次输入密码确认", text: $confirmPassword)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("再次输入密码确认", text: $confirmPassword)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        .textContentType(.oneTimeCode)
                        .submitLabel(.done)
                        .focused($focusedField, equals: .confirm)
                        .onSubmit { if canSubmit { performExport(usePassword: password) } }
                        .accessibilityIdentifier("settings.backup.export-password-confirm")
                    }
                    if passwordsMismatch {
                        Text("两次输入的密码不一致")
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Semantic.dangerText)
                    }
                    if let localError {
                        Text(localError)
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Semantic.dangerText)
                    }
                } header: { Group {
                    Text("文件保护（可选）")
                }.font(UX.Fonts.section) } footer: { Group {
                    Text(password.isEmpty
                         ? "留空将直接导出未加密备份（包含账号登录信息），请仅保存在安全可信的位置。"
                         : "将使用你设置的密码加密整个备份文件，导入时需要输入此密码解锁。")
                }.font(UX.Fonts.note) }
            }
            .disabled(exporting)
            .toolPage()
            .navigationTitle("导出备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(password.isEmpty ? "直接导出" : "加密并导出") {
                        requestExport()
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("settings.backup.export-confirm")
                }
            }
            .actionConfirmation(
                isPresented: $confirmingPlaintext,
                title: "导出未加密备份？",
                message: "备份文件包含账号登录状态与密码，不设密码将以明文保存。建议仅保存在受信任的个人位置。",
                confirmTitle: "继续明文导出",
                destructive: false
            ) {
                performExport(usePassword: nil)
            }
        }
    }

    private func requestExport() {
        guard canSubmit else { return }
        if password.isEmpty && signedInCount > 0 {
            UX.warning()
            confirmingPlaintext = true
        } else {
            performExport(usePassword: password.isEmpty ? nil : password)
        }
    }

    private func performExport(usePassword: String?) {
        guard !exporting else { return }
        exporting = true
        localError = nil
        focusedField = nil
        UX.tapLight()
        Task { @MainActor in
            defer { exporting = false }
            do {
                let url = try onExport(usePassword)
                UX.success()
                onPreparedFile(url)
            } catch {
                UX.error()
                localError = error.localizedDescription
            }
        }
    }

    private var accountSummary: String {
        guard accountCount > 0 else { return AppText.text("无账号") }
        if signedInCount > 0 {
            return AppText.text("\(accountCount) 个（含 \(signedInCount) 个登录会话）")
        }
        return AppText.text("\(accountCount) 个（仅基础信息）")
    }
}

/// Password unlock prompt shown when importing an AES-256-GCM encrypted backup file.
struct EncryptedBackupPasswordSheet: View {
    let onUnlock: (String) throws -> Void
    let onCancel: () -> Void

    @State private var password = ""
    @State private var showPassword = false
    @State private var unlocking = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Group {
                            if showPassword {
                                TextField("输入备份密码", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            } else {
                                SecureField("输入备份密码", text: $password)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        }
                        .textContentType(.oneTimeCode)
                        .submitLabel(.done)
                        .focused($focused)
                        .onSubmit { submitUnlock() }
                        .accessibilityIdentifier("settings.backup.unlock-password")
                        Button {
                            UX.tapSoft()
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .font(UX.Fonts.value)
                                .foregroundStyle(UX.Palette.secondaryText)
                                .frame(minWidth: 36, minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPassword ? AppText.text("隐藏密码") : AppText.text("显示密码"))
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(UX.Fonts.capsule)
                            .foregroundStyle(UX.Semantic.dangerText)
                    }
                } header: { Group {
                    Text("输入解锁密码")
                }.font(UX.Fonts.section) } footer: { Group {
                    Text("此备份已加密，请输入导出时设置的密码以解锁并预览内容。")
                }.font(UX.Fonts.note) }
            }
            .disabled(unlocking)
            .onAppear { focused = true }
            .toolPage()
            .navigationTitle("解锁加密备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("解锁") {
                        submitUnlock()
                    }
                    .disabled(password.isEmpty || unlocking)
                    .accessibilityIdentifier("settings.backup.unlock-confirm")
                }
            }
        }
    }

    private func submitUnlock() {
        guard !password.isEmpty, !unlocking else { return }
        unlocking = true
        errorMessage = nil
        UX.tapLight()
        Task { @MainActor in
            defer { unlocking = false }
            do {
                try onUnlock(password)
                UX.success()
            } catch {
                UX.error()
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Confirmation and conflict-handling sheet for unified full/legacy app and Apple ID backups.
struct UnifiedBackupImportSheet: View {
    let preview: UnifiedBackupPreview
    let existingAccounts: [AppleAccount]
    @Binding var policy: AccountBackupConflictPolicy
    @Binding var restoreDeviceIdentity: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("备份内容", value: summaryText)
                    if !preview.accountEntries.isEmpty {
                        LabeledContent("包含账号数") {
                            Text(verbatim: "\(preview.accountEntries.count)").monospacedDigit()
                        }
                        LabeledContent("会话凭据") {
                            Text(verbatim: credentialSummaryText).monospacedDigit()
                        }
                    }
                    if preview.wasEncrypted {
                        LabeledContent("文件加密", value: AppText.text("已解密"))
                    }
                    if let guid = preview.deviceGUID {
                        LabeledContent("备份设备标识") {
                            Text(guid)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                    if preview.createdDate != nil {
                        LabeledContent("导出时间") {
                            Text(preview.created.formatted(date: .abbreviated, time: .shortened))
                                .monospacedDigit()
                                .foregroundStyle(UX.Palette.secondaryText)
                        }
                    }
                } header: { Group {
                    Text("文件信息")
                }.font(UX.Fonts.section) } footer: { Group {
                    Text(footerText)
                }.font(UX.Fonts.note) }

                if preview.deviceGUID != nil || preview.hasStoreProofs {
                    Section {
                        Toggle("恢复设备标识（GUID）与商店凭证", isOn: $restoreDeviceIdentity)
                            .accessibilityIdentifier("settings.backup.restore-device-identity")
                    } header: { Group {
                        Text("设备与会话一致性")
                    }.font(UX.Fonts.section) } footer: { Group {
                        Text("建议保持开启。恢复后可直接使用备份中的 Cookie 与令牌下载或获取版本列表，无需逐个重新登录。")
                    }.font(UX.Fonts.note) }
                }

                if preview.duplicateAccountCount > 0 {
                    Section {
                        Picker("重复账号处理", selection: $policy) {
                            Text("仅新增缺失账号（保留本机已有会话）").tag(AccountBackupConflictPolicy.skipExisting)
                            Text(preview.includesSensitiveCredentials
                                 ? "使用备份覆盖已有账号（含 Cookie 与令牌）"
                                 : "更新已有账号名称与地区（保留本机凭据）")
                            .tag(AccountBackupConflictPolicy.overwriteExisting)
                        }
                        .pickerStyle(.inline)
                        .accessibilityIdentifier("settings.backup.conflict-policy")
                    } header: { Group {
                        Text("发现 \(preview.duplicateAccountCount) 个本机已存在账号")
                            .monospacedDigit()
                    }.font(UX.Fonts.section) } footer: { Group {
                        Text(preview.includesSensitiveCredentials
                             ? "选择仅新增时不会覆盖本机已登录账号；选择覆盖将使用备份中的登录信息替换已有账号。"
                             : "旧版仅含基础信息的备份不会覆盖本机已登录的账号状态。")
                    }.font(UX.Fonts.note) }
                }

                if !preview.accountEntries.isEmpty {
                    Section {
                        ForEach(preview.accountEntries) { entry in
                            let isExisting = existingAccounts.contains(where: {
                                AppleAccount.normalizedIdentifier($0.id) == AppleAccount.normalizedIdentifier(entry.id)
                            })
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name.isEmpty ? entry.id : entry.name)
                                        .font(UX.Fonts.body)
                                        .lineLimit(1)
                                    Text(entry.id)
                                        .font(UX.Fonts.capsule)
                                        .foregroundStyle(UX.Palette.secondaryText)
                                        .lineLimit(1)
                                    let regionPart = StoreService.country(forStorefront: entry.storeFront)
                                        .map { AppText.text("商店地区：\($0)") }
                                    let credPart = entry.hasValidSession
                                        ? (entry.hasCookie ? AppText.text("含 Cookie · 令牌已就绪") : AppText.text("含令牌 · 会话已就绪"))
                                        : AppText.text("无凭据 · 需重新登录")
                                    Text(verbatim: [regionPart, credPart].compactMap { $0 }.joined(separator: " · "))
                                        .font(UX.Fonts.capsule)
                                        .foregroundStyle(UX.Palette.secondaryText)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                TagBadge(
                                    text: isExisting ? "已存在" : "新增",
                                    tint: isExisting ? .secondary : UX.tint
                                )
                            }
                            .padding(.vertical, 2)
                        }
                    } header: { Group {
                        Text("账号列表")
                    }.font(UX.Fonts.section) }
                }
            }
            .toolPage()
            .navigationTitle("导入备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入并恢复") {
                        UX.tapLight()
                        onConfirm()
                    }
                    .accessibilityIdentifier("settings.backup.confirm")
                }
            }
        }
    }

    private var summaryText: String {
        switch (preview.includesSettingsAndFollowed, preview.accountEntries.isEmpty) {
        case (true, false):
            return AppText.text("设置、关注与 \(preview.accountEntries.count) 个账号")
        case (true, true):
            return AppText.text("设置、版本来源与关注")
        case (false, _):
            return AppText.text("仅账号配置（不含密码/令牌）")
        }
    }

    private var credentialSummaryText: String {
        if preview.credentialReadyCount > 0 {
            return AppText.text("含 Cookie 与会话令牌（\(preview.credentialReadyCount)/\(preview.accountEntries.count)）")
        }
        return AppText.text("仅账号配置（无 Cookie/令牌）")
    }

    private var footerText: String {
        if !preview.includesSettingsAndFollowed {
            return AppText.text("导入的账号在本机需要前往「账号」页输入密码完成登录后才可用于下载或同步已购项目。")
        }
        if preview.includesSensitiveCredentials {
            return AppText.text("当前设置会被备份中的设置替换，关注的应用会合并；带会话的账号将连同 Cookie 与登录令牌直接恢复，已下载的安装包不受影响。")
        }
        return AppText.text("当前设置会被备份中的设置替换，关注的应用会合并；账号配置仅含标识与地区（不含密码/令牌/Cookie），导入的新账号需在「账号」页重新登录后才可下载。已下载的安装包不受影响。")
    }
}

private extension UnifiedBackupPreview {
    var createdDate: Date? {
        created > Date(timeIntervalSince1970: 946_684_800) ? created : nil
    }
}
