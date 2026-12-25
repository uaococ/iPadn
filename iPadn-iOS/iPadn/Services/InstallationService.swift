import Foundation
import UIKit
import Combine

/// One-tap installation hosting: the IPA is served from this device
/// on 127.0.0.1 while a public manifest generator returns the HTTPS
/// manifest installd requires. Native installation does not use
/// this service at all.
@MainActor
final class InstallationService: ObservableObject {
    @Published private(set) var isHosting = false
    // Servers of recent installs stay up together: installd may come back to
    // an earlier one (retry, ranged request) after another install starts.
    private var hosted: [LoopbackServer] = []
    /// The server of the latest install link, which also serves its Safari page.
    private weak var installServer: LoopbackServer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func stopHosting() {
        let servers = hosted
        hosted = []; installServer = nil; isHosting = false
        for server in servers {
            Task { await server.reset() }
        }
        if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid }
    }
    private func keepHosting(_ server: LoopbackServer) {
        hosted.append(server); installServer = server
        if hosted.count > 3 { hosted.removeFirst(hosted.count - 3) }
        isHosting = true
        keepServingInBackground()
    }
    /// installd fetches the package after iPadn goes to the background; ask
    /// for time to keep serving. Ended inside the handler, as UIKit requires.
    private func keepServingInBackground() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "iPadn installation") { [weak self] in
            MainActor.assumeIsolated { self?.stopHosting() }
        }
    }
    /// One-tap installation. installd only requires the *manifest* to be
    /// HTTPS; the package itself may come over plain HTTP. The IPA is served
    /// from this device on 127.0.0.1 and a public manifest generator returns
    /// a manifest pointing at it, so no certificate, profile or server setup
    /// is needed. Only name, bundle ID, version and the local URL leave the
    /// device; the IPA never does.
    func automaticInstallURL(job: DownloadJob, file: URL) async throws -> URL {
        let server = LoopbackServer()
        try await server.start()
        let packageURL = try server.register(file)
        let url = try ManifestBuilder.externalInstallURL(app: job.app, packageURL: packageURL)
        keepHosting(server)
        return url
    }

    /// A page on this device that opens `installURL`, for installing from
    /// Safari when the install prompt doesn't appear from iPadn itself.
    func browserPage(installURL: URL, app: StoreApp) throws -> URL {
        guard let server = installServer, server.baseURL != nil else {
            throw ToolError.message(AppText.text("安装服务未就绪，请重试"))
        }
        let page = Data(ManifestBuilder.browserPage(installURL: installURL, name: app.name.isEmpty ? app.bundleID : app.name).utf8)
        let url = try server.register(data: page, contentType: "text/html; charset=utf-8")
        return url
    }
}

enum ManifestBuilder {
    static let manifestGenerator = "https://api.palera.in/genPlist"

    /// Opens the install link as soon as Safari loads it, with a button in
    /// case Safari asks first.
    static func browserPage(installURL: URL, name: String) -> String {
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&#39;")
        }
        let link = escape(installURL.absoluteString), title = escape(name)
        let language = AppText.locale.language.languageCode?.identifier ?? "en"
        return """
        <!doctype html><html lang="\(language)"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="refresh" content="0;url=\(link)"><title>\(escape(AppText.text("安装 \(name)")))</title>
        <style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;font-family:-apple-system,system-ui;background:#f2f2f7;color:#000}
        main{text-align:center;padding:24px;max-width:420px}p{color:#6e6e73;line-height:1.5}
        a{display:inline-block;margin-top:12px;padding:12px 40px;border-radius:999px;background:#007aff;color:#fff;font-weight:600;text-decoration:none}
        @media(prefers-color-scheme:dark){body{background:#000;color:#fff}p{color:#98989d}}</style></head>
        <body><main><h2>\(title)</h2><p>\(escape(AppText.text("如果没有出现安装提示，请点按下方按钮。确认安装后请回到 iPadn，等待安装完成。")))</p>
        <a href="\(link)">\(escape(AppText.text("安装")))</a></main></body></html>
        """
    }

    /// RFC 3986 unreserved characters only (ASCII), so '&', '=' and non-ASCII
    /// text survive being nested inside another URL's query.
    private static let strictQuery = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func externalInstallURL(app: StoreApp, packageURL: URL) throws -> URL {
        guard !app.bundleID.isEmpty, !app.version.isEmpty else {
            throw ToolError.message(AppText.text("安装包信息不完整，无法安装"))
        }
        guard let scheme = packageURL.scheme, ["http", "https"].contains(scheme),
              packageURL.host != nil, packageURL.user == nil, packageURL.password == nil else {
            throw ToolError.message(AppText.text("无法生成安装链接"))
        }
        func encode(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: strictQuery) ?? "" }
        let query = [("bundleid", app.bundleID), ("name", app.name.isEmpty ? app.bundleID : app.name),
                     ("version", app.version), ("fetchurl", packageURL.absoluteString)]
            .map { "\($0.0)=\(encode($0.1))" }.joined(separator: "&")
        guard let manifest = URL(string: manifestGenerator + "?" + query),
              let url = URL(string: "itms-services://?action=download-manifest&url=" + encode(manifest.absoluteString)) else {
            throw ToolError.message(AppText.text("无法生成安装链接"))
        }
        return url
    }
}
