import SwiftUI
import UniformTypeIdentifiers

/// 账号与设备标识: the device identifier Apple sees and each account's sign-in
/// token. Tapping the identifier row or a token row copies it, with a
/// bubble and a haptic; there are no separate copy/edit rows.
struct CredentialsView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @State private var copiedKey: String?
    var body: some View {
        Form {
            Section {
                Button {
                    copy(apple.guid, key: "guid", secret: false, notice: "已复制设备标识")
                } label: {
                    HStack(spacing: 10) {
                        Text("设备标识").foregroundStyle(UX.Palette.primaryText)
                        Spacer(minLength: 12)
                        Text(apple.guid)
                            .font(.system(size: 16, design: .monospaced).monospacedDigit())
                            .foregroundStyle(UX.Palette.secondaryText)
                            .lineLimit(1)
                        CopyFeedbackIcon(copied: copiedKey == "guid", font: .body, idleColor: .accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pro.copy-device")
            } header: { Group { Text("这台设备") }.font(UX.Fonts.section) } footer: { Group {
                Text("Apple 用设备标识识别正在下载的设备，点按即可复制。Apple 也会限制一个账号同时使用的设备数量。")
            }.font(UX.Fonts.note) }
            if apple.accounts.isEmpty {
                Section { Text("还没有登录 Apple 账号。").foregroundStyle(UX.Palette.secondaryText) }
            }
            ForEach(apple.accounts) { account in
                Section {
                    if !account.dsid.isEmpty {
                        LabeledContent("DSID") { Text(account.dsid).font(.system(size: 16, design: .monospaced).monospacedDigit()).textSelection(.enabled) }
                    }
                    if !account.storeFront.isEmpty {
                        LabeledContent("商店代码") {
                            Text(verbatim: account.storeFront).monospacedDigit()
                        }
                    }
                    Button {
                        copy(account.passwordToken, key: "token:\(account.id)", secret: true, notice: "已复制令牌")
                    } label: {
                        HStack(spacing: 10) {
                            Text("令牌").foregroundStyle(UX.Palette.primaryText)
                            Spacer(minLength: 12)
                            Text(account.passwordToken)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(UX.Palette.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            CopyFeedbackIcon(copied: copiedKey == "token:\(account.id)", font: .body, idleColor: .accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(account.passwordToken.isEmpty)
                    .accessibilityIdentifier("pro.copy-token")
                } header: { Group { Text(account.id).textCase(nil) }.font(UX.Fonts.section) }
            }
            if !apple.accounts.isEmpty {
                Section {} footer: { Group {
                    Text("令牌可以直接访问你的 Apple 账号，请勿分享给任何人。点按令牌即可复制，拷贝的令牌两分钟后会从剪贴板清除。")
                }.font(UX.Fonts.note) }
            }
        }
        .toolPage().navigationTitle("账号与设备标识").navigationBarTitleDisplayMode(.inline)
    }
    private func copy(_ value: String, key: String, secret: Bool, notice: String) {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if secret { options[.expirationDate] = Date().addingTimeInterval(120) }
        UIPasteboard.general.setItems([[UTType.plainText.identifier: value]], options: options)
        copiedKey = key
        UX.success()
        store.infoMessage = notice
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if copiedKey == key { copiedKey = nil }
        }
    }
}
