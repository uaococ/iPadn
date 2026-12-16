import SwiftUI
import UIKit

/// 免确认安装 (item 122): with the setting on, no
/// iPadn install sheet appears for any method. Native installs
/// silently in DownloadManager; the OTA methods trigger the
/// system install dialog directly from here, one at a time, once
/// iPadn is in front and unlocked.
@MainActor
enum AutoInstall {
    private static var triggering = false

    /// From a publisher, which fires before the published value is set.
    static func presentSoon(_ store: ToolStore) {
        DispatchQueue.main.async { presentNext(store) }
    }

    static func presentNext(_ store: ToolStore) {
        guard !LocalResources.isPreview, !triggering,
              UIApplication.shared.applicationState == .active,
              store.settings.autoInstall, !store.settings.usesNativeInstallation,
              store.externalDownloadPrompt == nil, store.errorMessage == nil else { return }

        // Drain stale queue entries in a loop instead of recursing once
        // per dead entry (2.4.5); the direct-install behaviour is Tina's.
        var target: (job: DownloadJob, file: URL, icon: URL?)?
        while target == nil {
            if let id = store.downloads.pendingAutoInstalls.first {
                if let job = store.downloads.jobs.first(where: { $0.id == id && $0.status == .completed }),
                   let file = store.downloads.fileURL(job) {
                    store.downloads.pendingAutoInstalls.removeAll { $0 == id }
                    target = (job, file, nil)
                } else {
                    store.downloads.pendingAutoInstalls.removeAll { $0 == id }
                }
            } else if let external = store.downloads.pendingExternalAutoInstalls.first {
                if FileManager.default.fileExists(atPath: external.fileURL.path) {
                    store.downloads.pendingExternalAutoInstalls.removeAll { $0.id == external.id }
                    target = (external.job, external.fileURL, external.iconURL)
                } else {
                    store.downloads.pendingExternalAutoInstalls.removeAll { $0.id == external.id }
                }
            } else {
                return
            }
        }
        guard let target else { return }
        triggering = true
        Task { @MainActor in
            defer {
                triggering = false
                presentNext(store)
            }
            do {
                let url: URL
                if store.settings.automaticInstallation {
                    url = try await store.installation.automaticInstallURL(job: target.job, file: target.file)
                } else if store.settings.localInstallation {
                    url = try await store.installation.localInstallURL(
                        job: target.job, file: target.file, host: store.settings.localInstallHost,
                        icon: target.icon)
                } else {
                    url = try await store.installation.installURL(
                        job: target.job, file: target.file, plistServer: store.settings.plistServer)
                }
                InstallLog.shared.beginInstallation()
                let accepted = await UIApplication.shared.open(url)
                guard accepted else {
                    store.installation.stopHosting()
                    store.errorMessage = AppText.text("无法开始安装，请检查安装方式。")
                    return
                }
                // Wait for the package to reach the system (or for
                // the dialog to be dismissed untouched) before
                // triggering the next one.
                for tick in 0..<1800 {
                    let progress = InstallLog.shared.currentProgress
                    if progress.finished { return }
                    // Dialog dismissed untouched: nothing read
                    // the manifest within 30 seconds.
                    if tick >= 60 && !progress.readManifest { return }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
}

/// Shown above the download list while downloads wait for Wi-Fi.
struct WiFiWaitRow: View {
    @EnvironmentObject private var manager: DownloadManager
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange).font(.title3)
            VStack(alignment: .leading, spacing: 8) {
                Text("等待 Wi‑Fi").font(.subheadline.weight(.semibold))
                Text("当前只有蜂窝数据，下载会在连上 Wi‑Fi 后继续。").font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("仍使用蜂窝数据下载") { manager.downloadOverCellular() }.buttonStyle(CapsuleButtonStyle())
                    .accessibilityIdentifier("downloads.cellular")
            }
        }
        .padding(.vertical, 6)
    }
}
