import SwiftUI

/// Shown on the Downloads page when iPadn runs inside LiveContainer: its
/// "Fix File Picker" app setting makes importing, exporting and the system
/// install prompt work (thanks to issue #44).
struct LiveContainerTip: View {
    var dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                let tipSymbol: String = {
                    if #available(iOS 17, *) { return "shippingbox.and.arrow.backward" }
                    return "shippingbox"
                }()
                Image(systemName: tipSymbol)
                    .foregroundStyle(.tint)
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("在 LiveContainer 中使用")
                        .font(UX.Fonts.valueSemibold)
                    // The option keeps LiveContainer's own name in each language.
                    Text("在 LiveContainer 里长按 iPadn，打开设置中的「\(AppText.text("修复文件导入"))」。之后才能导入、导出安装包和诊断日志，一键安装也能弹出系统安装窗口。")
                        .font(UX.Fonts.value)
                        .foregroundStyle(UX.Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("知道了", action: dismiss)
                    .buttonStyle(CapsuleButtonStyle())
                    .accessibilityIdentifier("downloads.livecontainer-tip.dismiss")
            }
        }
        .padding(.vertical, 6)
    }
}
