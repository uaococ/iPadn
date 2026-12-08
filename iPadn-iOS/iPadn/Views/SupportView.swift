import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

/// Ways to get updates and support iPadn.
enum SupportLinks {
    static let afdian = URL(string: "https://afdian.com/a/mengangs")!
    /// USDT on BNB Smart Chain (BEP20) only.
    static let usdtAddress = "0x5f0cff7587b9fc305f9fa626135789bd5100818e"
    static let telegram = URL(string: "https://t.me/ipadn_official")!
    static let botUsername = "@ipadn_bot"
    static let bot = URL(string: "https://t.me/ipadn_bot")!
}

/// The settings row that opens the support page: a heart on a soft pink tile.
struct SupportRow: View {
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1, green: 0.42, blue: 0.56), Color(red: 0.98, green: 0.24, blue: 0.38)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 30, height: 30)
                Image(systemName: "heart.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("支持 iPadn").foregroundStyle(.primary)
                Text("GPL-2.0 开源 · 在爱发电获取更新与支持").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The settings/support row that opens the official Telegram channel.
struct TelegramChannelRow: View {
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.24, green: 0.67, blue: 0.96), Color(red: 0.11, green: 0.52, blue: 0.88)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 30, height: 30)
                Image(systemName: "paperplane.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("加入官方 Telegram 频道").foregroundStyle(.primary)
                Text("版本更新公告与使用说明").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SupportView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var beat = 0
    private static let pink = Color(red: 0.98, green: 0.3, blue: 0.45)

    var body: some View {
        Form {
            Section { header }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))

            Section {
                Button { openURL(SupportLinks.afdian) } label: {
                    HStack(spacing: 14) {
                        tile("cup.and.saucer.fill", colors: [Color(red: 0.98, green: 0.6, blue: 0.3), Color(red: 0.95, green: 0.42, blue: 0.24)])
                        VStack(alignment: .leading, spacing: 2) {
                            Text("爱发电").foregroundStyle(.primary)
                            Text("获取新版安装包与同版本源码（支持支付宝、微信）").font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .accessibilityIdentifier("support.afdian")

                VStack(alignment: .leading, spacing: 6) {
                    Text("版本发布说明")
                        .font(.subheadline.weight(.semibold))
                    Text("公开 GitHub 仓库保留至 v2.3.5 归档留存；自 v2.3.6 起，新版本未签名安装包（标准版与精简版）及同版本 GPL-2.0 源码包统一在爱发电发布。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            } header: { Text("获取更新与支持") }

            Section {
                Link(destination: SupportLinks.telegram) {
                    HStack(spacing: 12) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(
                                LinearGradient(colors: [Color(red: 0.24, green: 0.67, blue: 0.96), Color(red: 0.11, green: 0.52, blue: 0.88)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("加入官方 Telegram 频道")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(verbatim: "t.me/ipadn_official")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("support.telegram")
            } header: { Text("官方公告频道") } footer: {
                Text("Telegram 官方频道仅发布新版本更新公告；爱发电订单验证进群或 USDT 核验发货请私聊 @ipadn_bot。")
            }

            Section {
                VStack(spacing: 14) {
                    if let qr = Self.qrCode {
                        Image(uiImage: qr).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 168, height: 168)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color(.separator), lineWidth: 0.5))
                            .accessibilityLabel(Text("USDT 收款地址二维码"))
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: "USDT").font(.subheadline.weight(.semibold))
                        Text(verbatim: "BNB Smart Chain (BEP20)").font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color(red: 0.95, green: 0.73, blue: 0.18).opacity(0.18), in: Capsule())
                            .foregroundStyle(Color(UIColor { traits in
                                traits.userInterfaceStyle == .dark
                                    ? UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1.0)
                                    : UIColor(red: 0.56, green: 0.38, blue: 0.0, alpha: 1.0)
                            }))
                    }
                    Text(verbatim: SupportLinks.usdtAddress)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.6).textSelection(.enabled)
                        .padding(.horizontal, 4)
                        .environment(\.layoutDirection, .leftToRight)
                    Button { copyAddress() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.on.doc")
                            Text("复制地址")
                        }
                    }
                    .buttonStyle(CapsuleButtonStyle())
                    .accessibilityIdentifier("support.copy-usdt")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)

                Link(destination: SupportLinks.bot) {
                    HStack(spacing: 12) {
                        tile("paperplane.fill", colors: [Color(red: 0.24, green: 0.67, blue: 0.96), Color(red: 0.11, green: 0.52, blue: 0.88)])
                        VStack(alignment: .leading, spacing: 2) {
                            Text("私聊 @ipadn_bot 核验发货")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("发送交易哈希（TxID）或转账截图")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("support.usdt-bot")
            } header: { Text(verbatim: "USDT") } footer: {
                Text("仅接收 BEP20 网络的 USDT，转账前请核对网络和地址。按官方频道说明转账对应金额后，把交易哈希（TxID）或转账截图私聊发送给 @ipadn_bot，核对后会直接通过 Bot 发送新版安装包与同版本源码包。")
            }
        }
        .toolPage().navigationTitle("支持 iPadn").navigationBarTitleDisplayMode(.inline)
        .task { if !reduceMotion { try? await Task.sleep(for: .milliseconds(350)); beat += 1 } }
    }

    private var header: some View {
        VStack(spacing: 14) {
            ZStack {
                // A few small hearts around the big one, like confetti.
                ForEach(Self.confetti.indices, id: \.self) { index in
                    let item = Self.confetti[index]
                    Image(systemName: "heart.fill").font(.system(size: item.size))
                        .foregroundStyle(Self.pink.opacity(item.opacity))
                        .rotationEffect(.degrees(item.angle))
                        .offset(x: item.x, y: item.y)
                }
                Circle().fill(Self.pink.opacity(0.12)).frame(width: 104, height: 104)
                Image(systemName: "heart.fill")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [Color(red: 1, green: 0.45, blue: 0.58), Color(red: 0.94, green: 0.2, blue: 0.36)],
                                                    startPoint: .top, endPoint: .bottom))
                    .compatibleBounce(trigger: beat)
                    .onTapGesture { if !reduceMotion { beat += 1 } }
            }
            .frame(height: 130)
            .accessibilityHidden(true)
            Text("感谢你使用 iPadn").font(.title3.weight(.bold))
            Text("iPadn 遵循 GPL-2.0 开源协议、没有广告。为减少倒卖并维持长期维护，新版本成品安装包与同版本源码包统一在爱发电发布，感谢你的理解与支持。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    private func tile(_ symbol: String, colors: [Color]) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 30, height: 30)
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }

    private func copyAddress() {
        UIPasteboard.general.string = SupportLinks.usdtAddress
        store.infoMessage = AppText.text("已复制到剪贴板")
        UX.feedback()
    }

    private struct Confetti { let x: CGFloat; let y: CGFloat; let size: CGFloat; let angle: Double; let opacity: Double }
    private static let confetti = [
        Confetti(x: -88, y: -30, size: 16, angle: -18, opacity: 0.55),
        Confetti(x: -66, y: 34, size: 11, angle: 12, opacity: 0.35),
        Confetti(x: -112, y: 18, size: 8, angle: -6, opacity: 0.3),
        Confetti(x: 86, y: -36, size: 12, angle: 16, opacity: 0.4),
        Confetti(x: 102, y: 20, size: 17, angle: 22, opacity: 0.55),
        Confetti(x: 64, y: 44, size: 9, angle: -10, opacity: 0.3),
    ]

    /// The address as a QR code, made on the device.
    private static let qrCode: UIImage? = {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(SupportLinks.usdtAddress.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }()
}
