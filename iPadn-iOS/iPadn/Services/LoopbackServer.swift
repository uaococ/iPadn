import Foundation
import Network
import Security

struct HTTPByteRange: Equatable {
    let start: UInt64
    let end: UInt64
    var count: UInt64 { end - start + 1 }
    static func parse(_ header: String, size: UInt64) throws -> HTTPByteRange {
        guard size > 0, header.hasPrefix("bytes="), !header.contains(",") else { throw ToolError.message(AppText.text("无效的 Range 请求")) }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw ToolError.message(AppText.text("无效的 Range 请求")) }
        if parts[0].isEmpty {
            guard let suffix = UInt64(parts[1]), suffix > 0 else { throw ToolError.message(AppText.text("无效的 Range 请求")) }
            return HTTPByteRange(start: size - min(size, suffix), end: size - 1)
        }
        guard let start = UInt64(parts[0]), start < size,
              parts[1].isEmpty || UInt64(parts[1]) != nil else { throw ToolError.message(AppText.text("Range 超出文件范围")) }
        let end = parts[1].isEmpty ? size - 1 : min(UInt64(parts[1])!, size - 1)
        guard end >= start else { throw ToolError.message(AppText.text("Range 超出文件范围")) }
        return HTTPByteRange(start: start, end: end)
    }
}

/// Only binds loopback. A random path capability protects runtime, proxy, and registered files.
// Listener/startup state is confined to queue; the URL and file registries use lock.
/// What the installation servers saw, for diagnostics: connections that
/// failed (with the TLS error) and which resources were served. No tokens,
/// file names or account data.
final class InstallLog: @unchecked Sendable {
    static let shared = InstallLog()
    /// LiveContainer runs apps inside its own process and sets this.
    static let insideLiveContainer: Bool = {
        #if DEBUG
        // Screenshots of the LiveContainer hints without LiveContainer.
        if ProcessInfo.processInfo.arguments.contains("--livecontainer") { return true }
        #endif
        return ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil
    }()
    private let lock = NSLock()
    private(set) var manifestServed = 0
    func servedManifest() { lock.lock(); manifestServed += 1; progress.readManifest = true; lock.unlock() }
    var manifestCount: Int { lock.lock(); defer { lock.unlock() }; return manifestServed }
    /// How far the system has got with the current installation, as seen by
    /// the servers that hand it the install details and the package.
    struct Progress: Equatable {
        var readManifest = false
        var sent: UInt64 = 0
        var total: UInt64 = 0
        var started: Bool { total > 0 }
        var finished: Bool { total > 0 && sent >= total }
        var fraction: Double { total > 0 ? min(1, Double(sent) / Double(total)) : 0 }
    }
    private var progress = Progress()
    var currentProgress: Progress { lock.lock(); defer { lock.unlock() }; return progress }
    func beginInstallation() { lock.lock(); progress = Progress(); lock.unlock() }
    /// A request for the package starting at byte `start`; one from the
    /// beginning is the system starting over.
    func packageRequested(size: UInt64, from start: UInt64 = 0) {
        lock.lock(); progress.total = size; progress.sent = start == 0 ? 0 : max(progress.sent, start); lock.unlock()
    }
    func packageSent(_ count: Int) { lock.lock(); progress.sent += UInt64(count); lock.unlock() }
}

final class LoopbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "iPadn.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var starters: [CheckedContinuation<Void, Error>] = []
    private var registeredFiles: [String: URL] = [:]
    private var registeredData: [String: (Data, String)] = [:]
    private var compatibilityFiles: [String: (url: URL, expiresAt: Date)] = [:]
    private let identity: SecIdentity?
    private let chain: [SecCertificate]
    private let publicHost: String
    private let port: UInt16?
    private let compatibilityMode: Bool
    private let enableSAPRuntime: Bool
    private let token = UUID().uuidString
    private var readyURL: URL?
    // Active connections, deadlines, and last activity; all confined to queue.
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var headerDeadlines: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var lastActivity: [ObjectIdentifier: DispatchTime] = [:]
    private let idleTimeout: UInt64 = 120
    private static let maxConnections = 32
    private static let headerTimeoutSeconds: TimeInterval = 30
    private static let compatibilityTTL: TimeInterval = 600
    var baseURL: URL? {
        lock.lock(); defer { lock.unlock() }; return readyURL
    }
    private let upstreams: Set<String> = [
        "https://s.mzstatic.com/sap/setupCert.plist",
        "https://fpinit.itunes.apple.com/v1/signSapSetup/legacy",
        "https://auth.itunes.apple.com/auth/v1/otp/1.5/finish"
    ]

    init(port: UInt16? = nil, compatibilityMode: Bool = false, enableSAPRuntime: Bool = false,
         identity: SecIdentity? = nil, certificates: [SecCertificate] = [], publicHost: String = "127.0.0.1") {
        self.port = port; self.compatibilityMode = compatibilityMode; self.enableSAPRuntime = enableSAPRuntime
        self.identity = identity; self.chain = certificates; self.publicHost = publicHost
    }

    private let startCoordinatorLock = NSLock()
    private var inFlightStart: Task<Void, Error>?

    /// Starts the listener, or checks the running one still accepts
    /// connections. iOS reclaims listening sockets of suspended apps without
    /// telling NWListener, which left every later request failing with
    /// "could not connect to the server" until the app was relaunched.
    func start() async throws {
        let task: Task<Void, Error> = startCoordinatorLock.withLock {
            if let existing = inFlightStart { return existing }
            let created = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.startCoordinatorLock.withLock { self.inFlightStart = nil }
                }
                if let url = self.baseURL, let port = url.port.flatMap({ UInt16(exactly: $0) }) {
                    if await Self.isListening(port: port) { return }
                    await self.reset()
                    do { try await self.startListener() }
                    catch {
                        // A fixed port can take a moment to be released.
                        guard self.port != nil else { throw error }
                        try await Task.sleep(nanoseconds: 250_000_000)
                        try await self.startListener()
                    }
                    return
                }
                try await self.startListener()
            }
            inFlightStart = created
            return created
        }
        try await task.value
    }

    func reset() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let old = self.listener
                self.listener = nil
                self.lock.lock()
                self.readyURL = nil
                self.registeredFiles.removeAll()
                self.compatibilityFiles.removeAll()
                self.registeredData.removeAll()
                self.lock.unlock()
                for deadline in self.headerDeadlines.values { deadline.cancel() }
                self.headerDeadlines.removeAll()
                let connections = Array(self.activeConnections.values)
                self.activeConnections.removeAll()
                self.lastActivity.removeAll()
                for connection in connections { connection.cancel() }
                old?.newConnectionHandler = nil
                old?.stateUpdateHandler = nil
                old?.cancel()
                if !self.starters.isEmpty {
                    self.finishStart(.failure(ToolError.message(AppText.text("安装已中断，请重试"))))
                }
                continuation.resume()
            }
        }
    }

    /// Whether something accepts TCP connections on the loopback port.
    static func isListening(port: UInt16, timeout: TimeInterval = 0.8) async -> Bool {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            let connection: NWConnection
            init(_ connection: NWConnection, _ continuation: CheckedContinuation<Bool, Never>) {
                self.connection = connection; self.continuation = continuation
            }
            func finish(_ value: Bool) {
                lock.lock(); let pending = continuation; continuation = nil; lock.unlock()
                guard let pending else { return }
                connection.stateUpdateHandler = nil
                connection.cancel()
                pending.resume(returning: value)
            }
        }
        let probeQueue = DispatchQueue(label: "iPadn.loopback.probe")
        return await withCheckedContinuation { continuation in
            let probe = Probe(NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp), continuation)
            probe.connection.stateUpdateHandler = { state in
                switch state {
                case .ready: probe.finish(true)
                case .failed, .waiting, .cancelled: probe.finish(false)
                default: break
                }
            }
            probe.connection.start(queue: probeQueue)
            probeQueue.asyncAfter(deadline: .now() + timeout) { probe.finish(false) }
        }
    }

    private func startListener() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.baseURL != nil { continuation.resume(); return }
                self.starters.append(continuation)
                guard self.listener == nil else { return }
                do {
                    let parameters: NWParameters
                    if let identity = self.identity {
                        // Send intermediates too: iOS does not fetch a missing
                        // issuer for the installer's TLS connection.
                        let created = self.chain.count > 1
                            ? sec_identity_create_with_certificates(identity, self.chain as CFArray)
                            : sec_identity_create(identity)
                        guard let localIdentity = created else { throw ToolError.message(AppText.text("无法加载安装服务证书")) }
                        let tls = NWProtocolTLS.Options()
                        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
                        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                        parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
                    } else { parameters = .tcp }
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: self.port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
                    // A fixed port may still be in TIME_WAIT from the last session.
                    if self.port != nil { parameters.allowLocalEndpointReuse = true }
                    let listener = try NWListener(using: parameters, on: .any)
                    self.listener = listener
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener, self.listener === listener else { return }
                        switch state {
                        case .ready:
                            guard let port = listener.port else { return }
                            self.lock.lock()
                            var address = URLComponents()
                            address.scheme = self.identity == nil ? "http" : "https"
                            address.host = self.publicHost; address.port = Int(port.rawValue)
                            address.path = "/\(self.token)/"
                            self.readyURL = address.url
                            self.lock.unlock()
                            self.finishStart(.success(()))
                        case .failed(let error):
                            self.lock.lock(); self.readyURL = nil; self.lock.unlock()
                            self.listener = nil
                            self.finishStart(.failure(error))
                            listener.cancel()
                        case .cancelled:
                            self.lock.lock(); self.readyURL = nil; self.lock.unlock()
                            self.listener = nil
                            self.finishStart(.failure(ToolError.message(AppText.text("安装已中断，请重试"))))
                        case .waiting(let error):
                            // The port can't be bound right now: fail instead of
                            // leaving every caller of start() waiting forever.
                            self.lock.lock(); self.readyURL = nil; self.lock.unlock()
                            self.listener = nil
                            self.finishStart(.failure(error))
                            listener.cancel()
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        guard self.activeConnections.count < Self.maxConnections else {
                            connection.cancel()
                            return
                        }
                        let id = ObjectIdentifier(connection)
                        self.activeConnections[id] = connection
                        connection.stateUpdateHandler = { [weak self] state in
                            switch state {
                            case .ready: break
                            case .waiting: break
                            case .failed:
                                self?.cleanupConnection(id)
                            case .cancelled:
                                self?.cleanupConnection(id)
                            default: break
                            }
                        }
                        connection.start(queue: self.queue)
                        self.touch(connection)
                        let deadline = DispatchWorkItem { [weak self, weak connection] in
                            guard let self, let connection else { return }
                            self.headerDeadlines.removeValue(forKey: id)
                            if connection.state != .cancelled {
                                connection.cancel()
                            }
                        }
                        self.headerDeadlines[id] = deadline
                        self.queue.asyncAfter(deadline: .now() + Self.headerTimeoutSeconds, execute: deadline)
                        self.read(connection, accumulated: Data())
                        self.watchIdle(connection)
                    }
                    listener.start(queue: self.queue)
                } catch { self.listener = nil; self.finishStart(.failure(error)) }
            }
        }
    }
    private func cleanupConnection(_ id: ObjectIdentifier) {
        activeConnections.removeValue(forKey: id)
        lastActivity.removeValue(forKey: id)
        headerDeadlines.removeValue(forKey: id)?.cancel()
    }
    private func cancelHeaderDeadline(_ connection: NWConnection) {
        headerDeadlines.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
    }
    private func touch(_ connection: NWConnection) {
        lastActivity[ObjectIdentifier(connection)] = .now()
    }
    private func watchIdle(_ connection: NWConnection) {
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, let last = self.lastActivity[ObjectIdentifier(connection)] else { return }
            if DispatchTime.now().uptimeNanoseconds - last.uptimeNanoseconds >= self.idleTimeout * 1_000_000_000 {
                self.cleanupConnection(ObjectIdentifier(connection))
                connection.cancel()
            } else { self.watchIdle(connection) }
        }
    }
    private func finishStart(_ result: Result<Void, Error>) {
        let pending = starters; starters.removeAll()
        for continuation in pending { continuation.resume(with: result) }
    }
    deinit {
        listener?.cancel()
        for deadline in headerDeadlines.values { deadline.cancel() }
        for connection in activeConnections.values { connection.cancel() }
    }

    func register(_ url: URL) throws -> URL {
        guard let baseURL = baseURL, url.isFileURL else { throw ToolError.message(AppText.text("安装服务未就绪，请重试")) }
        let key = UUID().uuidString
        let now = Date()
        lock.lock()
        registeredFiles[key] = url
        if compatibilityMode {
            let nowRef = now.timeIntervalSinceReferenceDate
            compatibilityFiles = compatibilityFiles.filter { $0.value.expiresAt.timeIntervalSinceReferenceDate > nowRef }
            compatibilityFiles[url.lastPathComponent] = (url: url, expiresAt: now.addingTimeInterval(Self.compatibilityTTL))
        }
        lock.unlock()
        return baseURL.appendingPathComponent("files").appendingPathComponent(key).appendingPathComponent(url.lastPathComponent)
    }

    func register(data: Data, contentType: String) throws -> URL {
        guard let baseURL else { throw ToolError.message(AppText.text("安装服务未就绪，请重试")) }
        let key = UUID().uuidString
        lock.lock(); registeredData[key] = (data, contentType); lock.unlock()
        return baseURL.appendingPathComponent("data").appendingPathComponent(key)
    }

    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, ended, error in
            guard let self else { connection.cancel(); return }
            if let error {
                connection.cancel(); return
            }
            self.touch(connection)
            var buffer = accumulated; if let data = data { buffer.append(data) }
            guard buffer.count <= 2 * 1024 * 1024 else { self.reply(connection, status: 413); return }
            let separator = Data("\r\n\r\n".utf8)
            if let boundary = buffer.range(of: separator) {
                self.cancelHeaderDeadline(connection)
                guard let header = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else {
                    self.reply(connection, status: 400); return
                }
                let lines = header.components(separatedBy: "\r\n")
                let first = (lines.first ?? "").split(separator: " ")
                guard first.count == 3 else { self.reply(connection, status: 400); return }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[String(line[..<colon]).lowercased()] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                }
                guard headers["transfer-encoding"] == nil else { self.reply(connection, status: 400); return }
                let contentLength = Int(headers["content-length"] ?? "0") ?? -1
                guard contentLength >= 0, contentLength <= 1024 * 1024 else { self.reply(connection, status: 413); return }
                let start = boundary.upperBound
                if buffer.count - start >= contentLength {
                    self.route(connection, method: String(first[0]), target: String(first[1]),
                               headers: headers, body: Data(buffer[start..<(start + contentLength)]))
                    return
                }
            }
            if ended {
                self.cancelHeaderDeadline(connection)
                connection.cancel()
            } else {
                self.read(connection, accumulated: buffer)
            }
        }
    }

    private var allowedHosts: Set<String> {
        ["127.0.0.1", "localhost", publicHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    private func isAllowedHostHeader(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        let hostPart: String
        if let colon = trimmed.firstIndex(of: ":") {
            hostPart = String(trimmed[..<colon])
            let portPart = trimmed[trimmed.index(after: colon)...]
            guard !portPart.isEmpty, let portValue = UInt16(portPart), portValue > 0 else { return false }
        } else {
            hostPart = trimmed
        }
        return allowedHosts.contains(hostPart)
    }

    private func route(_ connection: NWConnection, method: String, target: String, headers: [String: String], body: Data) {
        guard let hostHeader = headers["host"], isAllowedHostHeader(hostHeader) else {
            reply(connection, status: 403); return
        }
        if let origin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines), !origin.isEmpty {
            guard let originURL = URL(string: origin),
                  let originHost = originURL.host?.lowercased(),
                  allowedHosts.contains(originHost) else {
                reply(connection, status: 403); return
            }
        }
        guard let components = URLComponents(string: "http://localhost" + target) else { reply(connection, status: 400); return }
        if compatibilityMode, ["GET", "HEAD"].contains(method), components.path.split(separator: "/").count == 1 {
            let name = String(components.path.dropFirst())
            let nowRef = Date().timeIntervalSinceReferenceDate
            lock.lock()
            let file: URL?
            if let entry = compatibilityFiles[name] {
                if entry.expiresAt.timeIntervalSinceReferenceDate > nowRef {
                    file = entry.url
                } else {
                    compatibilityFiles.removeValue(forKey: name)
                    file = nil
                }
            } else {
                file = nil
            }
            lock.unlock()
            if let file = file {
                sendFile(connection, url: file, range: headers["range"], head: method == "HEAD", package: true); return
            }
        }
        guard components.path.hasPrefix("/\(token)/") else { reply(connection, status: 404); return }
        let path = String(components.path.dropFirst(token.count + 2))
        if method == "OPTIONS" { reply(connection, status: 204); return }
        if path == "proxy" {
            guard enableSAPRuntime else { reply(connection, status: 404); return }
            guard let address = components.queryItems?.first(where: { $0.name == "url" })?.value,
                  upstreams.contains(address), let url = URL(string: address) else { reply(connection, status: 403); return }
            let isCert = address.hasSuffix("setupCert.plist")
            let isFinish = address.hasSuffix("/finish")
            guard (method == "GET" && isCert) ||
                  (method == "POST" && (address.hasSuffix("/legacy") || isFinish)) else { reply(connection, status: 403); return }
            Task { [weak self] in
                guard let self else { connection.cancel(); return }
                do {
                    let proxyHeaders = isFinish
                        ? ["Content-Type": "application/x-apple-plist", "Accept": "*/*"]
                        : ["Content-Type": "application/x-plist"]
                    let (rawData, response) = try await HTTPClient.shared.request(
                        url, method: method,
                        body: method == "POST" ? body : nil,
                        headers: proxyHeaders,
                        allowRedirects: !isFinish
                    )
                    var outData = rawData
                    if isFinish,
                       let dict = try? ApplePropertyList.dictionary(rawData),
                       let xmlData = try? HTTPClient.encodePlist(dict) {
                        outData = xmlData
                    }
                    let outType = (isFinish || isCert) ? "application/x-apple-plist" : "application/octet-stream"
                    self.reply(connection, status: response.statusCode, body: outData, contentType: outType)
                } catch let statusError as HTTPStatusError {
                    self.reply(connection, status: statusError.code, body: Data("上游状态异常".utf8))
                } catch {
                    self.reply(connection, status: 502, body: Data("签名上游请求失败".utf8))
                }
            }
            return
        }
        guard method == "GET" || method == "HEAD" else { reply(connection, status: 405); return }
        let parts = path.split(separator: "/").map(String.init)
        if parts.count == 2, parts[0] == "data" {
            lock.lock(); let resource = registeredData[parts[1]]; lock.unlock()
            guard let resource else { reply(connection, status: 404); return }
            if resource.1 == "application/xml" { InstallLog.shared.servedManifest() }
            let header = responseHeader(status: 200, length: UInt64(resource.0.count), contentType: resource.1, extra: [:])
            var response = header
            if method != "HEAD" { response.append(resource.0) }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        } else if enableSAPRuntime, parts.count == 2, parts[0] == "runtime", !parts[1].contains(".."),
           let root = Bundle.main.url(forResource: "SAPRuntime", withExtension: nil),
           ["index.html", "sap-signer.js", "wasm_exec.js", "unicorn_x86.js", "sap.wasm", "libCoreADI.so", "libstoreservicescore.so"].contains(parts[1]) {
            sendFile(connection, url: root.appendingPathComponent(parts[1]), range: headers["range"], head: method == "HEAD")
        } else if parts.count == 3, parts[0] == "files" {
            lock.lock(); let file = registeredFiles[parts[1]]; lock.unlock()
            guard let file = file, file.lastPathComponent == parts[2] else { reply(connection, status: 404); return }
            sendFile(connection, url: file, range: headers["range"], head: method == "HEAD", package: true)
        } else { reply(connection, status: 404) }
    }

    private func sendFile(_ connection: NWConnection, url: URL, range: String?, head: Bool, package: Bool = false) {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let selected: HTTPByteRange?
            do { selected = try range.map { try HTTPByteRange.parse($0, size: size) } }
            catch { reply(connection, status: 416, extra: ["Content-Range": "bytes */\(size)"]); return }
            let length = selected?.count ?? size
            var extra = ["Accept-Ranges": "bytes"]
            if let selected = selected { extra["Content-Range"] = "bytes \(selected.start)-\(selected.end)/\(size)" }
            let mime = ["html": "text/html; charset=utf-8", "js": "text/javascript", "wasm": "application/wasm", "ipa": "application/octet-stream", "plist": "application/xml", "png": "image/png"][url.pathExtension] ?? "application/octet-stream"
            let header = responseHeader(status: selected == nil ? 200 : 206, length: length, contentType: mime, extra: extra)
            let file = try FileHandle(forReadingFrom: url)
            try file.seek(toOffset: selected?.start ?? 0)
            if package && !head { InstallLog.shared.packageRequested(size: size, from: selected?.start ?? 0) }
            connection.send(content: header, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil, !head else { try? file.close(); connection.cancel(); return }
                self.sendChunk(connection, file: file, remaining: length, package: package)
            })
        } catch { reply(connection, status: 404) }
    }
    private func sendChunk(_ connection: NWConnection, file: FileHandle, remaining: UInt64, package: Bool) {
        guard remaining > 0 else { try? file.close(); connection.cancel(); return }
        do {
            let chunk = try file.read(upToCount: Int(min(remaining, 262_144))) ?? Data()
            guard !chunk.isEmpty else { try? file.close(); connection.cancel(); return }
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { try? file.close(); connection.cancel(); return }
                self.touch(connection)
                if package { InstallLog.shared.packageSent(chunk.count) }
                self.sendChunk(connection, file: file, remaining: remaining - UInt64(chunk.count), package: package)
            })
        } catch { try? file.close(); connection.cancel() }
    }
    private func responseHeader(status: Int, length: UInt64, contentType: String, extra: [String: String]) -> Data {
        let phrases = [200: "OK", 204: "No Content", 206: "Partial Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 416: "Range Not Satisfiable", 502: "Bad Gateway"]
        let safeType = contentType.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        var header = "HTTP/1.1 \(status) \(phrases[status] ?? "Error")\r\nContent-Length: \(length)\r\nContent-Type: \(safeType)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        extra.forEach {
            let k = $0.key.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let v = $0.value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        return Data(header.utf8)
    }
    private func reply(_ connection: NWConnection, status: Int, body: Data = Data(), contentType: String = "text/plain; charset=utf-8", extra: [String: String] = [:]) {
        var data = responseHeader(status: status, length: UInt64(body.count), contentType: contentType, extra: extra)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }
}
