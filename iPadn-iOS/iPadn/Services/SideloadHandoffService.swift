import Foundation
import SwiftUI
import UIKit

/// Supported external on-device sideloading / signing tools that accept local IPA URLs via URL Scheme.
enum SideloadTool: String, CaseIterable, Identifiable, Sendable {
    case feather
    case ksign
    case sidestore
    case altstore

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .feather: return "Feather"
        case .ksign: return "KSign"
        case .sidestore: return "SideStore"
        case .altstore: return "AltStore"
        }
    }

    var queryScheme: String { rawValue }

    var symbol: String {
        switch self {
        case .feather, .ksign: return "signature"
        case .sidestore, .altstore: return "arrow.up.forward.app"
        }
    }

    /// Builds the deep-link URL handing `packageURL` (a local 127.0.0.1 HTTP `.ipa` URL) to this tool.
    func installURL(for packageURL: URL) -> URL? {
        let raw = packageURL.absoluteString
        switch self {
        case .feather:
            return URL(string: "feather://install/\(raw)")
        case .ksign:
            return URL(string: "ksign://install/\(raw)")
        case .sidestore:
            var comps = URLComponents()
            comps.scheme = "sidestore"
            comps.host = "install"
            comps.queryItems = [URLQueryItem(name: "url", value: raw)]
            return comps.url
        case .altstore:
            var comps = URLComponents()
            comps.scheme = "altstore"
            comps.host = "install"
            comps.queryItems = [URLQueryItem(name: "url", value: raw)]
            return comps.url
        }
    }
}

@MainActor
enum SideloadHandoffService {
    /// Returns sideloading tools detected on this device via `LSApplicationQueriesSchemes`.
    /// Cached per launch-session refresh when called from UI actions.
    static func installedTools() -> [SideloadTool] {
        SideloadTool.allCases.filter { tool in
            guard let probe = URL(string: "\(tool.queryScheme)://") else { return false }
            return UIApplication.shared.canOpenURL(probe)
        }
    }

    /// Serves `file` over iPadn's local `127.0.0.1` loopback server (protected by a random UUID token)
    /// and opens the target tool's URL scheme so the tool downloads directly without Share Sheet duplication.
    static func send(file: URL, to tool: SideloadTool, installation: InstallationService) async throws {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw ToolError.message(AppText.text("找不到安装包文件，请刷新后重试。"))
        }
        guard file.pathExtension.lowercased() == "ipa" else {
            throw ToolError.message(AppText.text("仅支持发送 IPA 安装包。"))
        }
        let localURL = try await installation.handoffPackageURL(file: file)
        guard let targetURL = tool.installURL(for: localURL) else {
            throw ToolError.message(AppText.text("无法生成工具跳转链接。"))
        }
        let opened = await UIApplication.shared.open(targetURL)
        guard opened else {
            throw ToolError.message(AppText.text("无法打开 \(tool.displayName)，请确认该应用已安装。"))
        }
    }
}

/// Compact menu for handing an IPA directly to an installed sideloading tool.
/// Renders nothing when no supported tool is installed on the device.
struct SideloadHandoffMenu: View {
    let fileURL: URL?
    var disabled = false
    var style: DisplayStyle = .formRow
    @EnvironmentObject private var store: ToolStore
    @State private var installedTools: [SideloadTool] = SideloadHandoffService.installedTools()
    @State private var sendingTool: SideloadTool?

    enum DisplayStyle {
        case formRow
        case borderlessButton
    }

    private var isIPA: Bool {
        fileURL?.pathExtension.lowercased() == "ipa"
    }

    var body: some View {
        Group {
            if !installedTools.isEmpty && isIPA {
                Menu {
                    ForEach(installedTools) { tool in
                        Button {
                            send(to: tool)
                        } label: {
                            Label(AppText.text("发送到 \(tool.displayName)"), systemImage: tool.symbol)
                        }
                    }
                } label: {
                    switch style {
                    case .formRow:
                        HStack(spacing: 8) {
                            Label(
                                sendingTool.map { AppText.text("正在发送到 \($0.displayName)…") } ?? AppText.text("发送到签名工具"),
                                systemImage: "arrow.up.forward.app"
                            )
                            Spacer(minLength: 4)
                            if sendingTool != nil {
                                ProgressView().controlSize(.small)
                            }
                        }
                    case .borderlessButton:
                        HStack(spacing: 6) {
                            if sendingTool != nil {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.up.forward.app")
                            }
                            Text(sendingTool.map { AppText.text("正在发送到 \($0.displayName)…") } ?? AppText.text("发送到签名工具"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .disabled(disabled || sendingTool != nil)
                .accessibilityIdentifier("handoff.sideload-menu")
            }
        }
        .onAppear {
            installedTools = SideloadHandoffService.installedTools()
        }
    }

    private func send(to tool: SideloadTool) {
        guard let fileURL, sendingTool == nil else { return }
        sendingTool = tool
        UX.feedback()
        Task { @MainActor in
            defer { sendingTool = nil }
            do {
                try await SideloadHandoffService.send(file: fileURL, to: tool, installation: store.installation)
                UX.success()
            } catch {
                UX.error()
                store.errorMessage = error.localizedDescription
            }
        }
    }
}

/// Long-press submenu variant for list rows (Downloads / decrypted products).
/// Renders nothing when no supported tool is installed on the device.
struct SideloadHandoffContextMenu: View {
    let fileURL: URL
    @EnvironmentObject private var store: ToolStore

    var body: some View {
        let tools = SideloadHandoffService.installedTools()
        if !tools.isEmpty && fileURL.pathExtension.lowercased() == "ipa" {
            Menu {
                ForEach(tools) { tool in
                    Button {
                        send(to: tool)
                    } label: {
                        Label(AppText.text("发送到 \(tool.displayName)"), systemImage: tool.symbol)
                    }
                }
            } label: {
                Label("发送到签名工具", systemImage: "arrow.up.forward.app")
            }
            .accessibilityIdentifier("handoff.sideload-context-menu")
        }
    }

    private func send(to tool: SideloadTool) {
        UX.feedback()
        Task { @MainActor in
            do {
                try await SideloadHandoffService.send(file: fileURL, to: tool, installation: store.installation)
                UX.success()
            } catch {
                UX.error()
                store.errorMessage = error.localizedDescription
            }
        }
    }
}
