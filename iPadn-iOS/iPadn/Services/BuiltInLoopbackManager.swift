import Foundation
import Network
import NetworkExtension

/// Controls iPadn's optional built-in `10.7.0.1` loopback Packet Tunnel (`iPadnLoopback.appex`).
///
/// Strictly gated behind `SigningCapability.supportsBuiltInLoopback`: Lite builds,
/// LiveContainer installs, and signing profiles without `packet-tunnel-provider`
/// never invoke `NETunnelProviderManager`, avoiding permission errors and keeping
/// external loopback tools untouched.
@MainActor
final class BuiltInLoopbackManager: ObservableObject {
    static let shared = BuiltInLoopbackManager()

    enum LiveLoopbackState: Equatable {
        case checking
        case connectedBuiltIn(port: UInt16)
        case connectedExternal(port: UInt16)
        case disconnected

    }

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var liveState: LiveLoopbackState = .checking
    @Published private(set) var isCellularOnly = false
    @Published private(set) var busy = false
    @Published private(set) var lastError: String?

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var liveProbeTask: Task<Void, Never>?
    private var monitorRefCount = 0

    static var isSupported: Bool {
        SigningCapability.supportsBuiltInLoopback
    }

    var isConnected: Bool { status == .connected }

    var isTransitioning: Bool {
        status == .connecting || status == .reasserting || status == .disconnecting
    }

    var statusLabel: String {
        switch status {
        case .connected: return AppText.text("已开启")
        case .connecting, .reasserting: return AppText.text("正在开启…")
        case .disconnecting: return AppText.text("正在关闭…")
        case .disconnected, .invalid: return AppText.text("未开启")
        @unknown default: return AppText.text("未开启")
        }
    }

    private init() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            Task { @MainActor [weak self] in
                guard let self, let active = self.manager, active.connection === connection else { return }
                let nextStatus = active.connection.status
                self.status = nextStatus
                if nextStatus == .connected { self.lastError = nil }
                if nextStatus == .connected || nextStatus == .disconnected {
                    self.liveState = .checking
                    self.scheduleLiveLoopbackRefresh(delayNanoseconds: 250_000_000)
                }
            }
        }
    }

    /// Starts observing system network interface / VPN changes while the Installation
    /// Settings screen is visible so toggling Stash, Loon, LocalDevVPN, or Wi-Fi
    /// automatically updates the live `10.7.0.1` loopback status.
    func startLiveMonitoring() {
        monitorRefCount += 1
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in
                let cellularOnly = NativeInstaller.isCellularOnlyActive()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isCellularOnly != cellularOnly {
                        self.isCellularOnly = cellularOnly
                    }
                    self.scheduleLiveLoopbackRefresh(delayNanoseconds: 300_000_000)
                }
            }
            monitor.start(queue: monitorQueue)
            pathMonitor = monitor
        }
        scheduleLiveLoopbackRefresh(delayNanoseconds: 0)
    }

    func stopLiveMonitoring() {
        monitorRefCount = max(0, monitorRefCount - 1)
        guard monitorRefCount == 0 else { return }
        pathMonitor?.cancel()
        pathMonitor = nil
        liveProbeTask?.cancel()
        liveProbeTask = nil
    }

    /// Starts a fresh live check: the pill goes back to checking at once
    /// (never keeps showing the previous result) and 10.7.0.1 is probed
    /// again, so re-entering the page always shows the current state.
    func beginLiveCheck() {
        liveState = .checking
        scheduleLiveLoopbackRefresh(delayNanoseconds: 0)
    }

    func scheduleLiveLoopbackRefresh(delayNanoseconds: UInt64 = 0) {
        liveProbeTask?.cancel()
        liveProbeTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self, !Task.isCancelled else { return }
            await self.refreshLiveLoopback()
        }
    }

    func refreshLiveLoopback() async {
        guard NativeInstaller.isSystemVersionSupported else {
            liveState = .disconnected
            return
        }
        if Self.isSupported && !busy {
            await refreshStatus()
        }
        guard !Task.isCancelled else { return }
        let wasConnected = isConnected
        let (result, cellularOnly) = await (
            NativeInstaller.probeLiveLoopback(),
            Task.detached(priority: .utility) { NativeInstaller.isCellularOnlyActive() }.value
        )
        guard !Task.isCancelled, wasConnected == isConnected else { return }
        if isCellularOnly != cellularOnly {
            isCellularOnly = cellularOnly
        }
        if result.reachable {
            liveState = isConnected
                ? .connectedBuiltIn(port: result.port)
                : .connectedExternal(port: result.port)
        } else {
            liveState = .disconnected
        }
    }

    /// Synchronizes the live loopback pill directly from a completed `diagnoseConnection()`
    /// result so the status badge and diagnostic card can never disagree.
    func applyDiagnosticResult(_ diagnostic: NativeInstaller.ConnectionDiagnostic) {
        liveProbeTask?.cancel()
        switch diagnostic.status {
        case let .ready(port, _), let .loopbackReadyNeedsPairing(port, _):
            liveState = isConnected ? .connectedBuiltIn(port: port) : .connectedExternal(port: port)
        case .pairingInvalid, .tunnelFailed:
            // The diagnostic got past the loopback, so it is reachable;
            // set that from this run instead of keeping an older state.
            liveState = isConnected
                ? .connectedBuiltIn(port: NativeInstaller.fallbackPort)
                : .connectedExternal(port: NativeInstaller.fallbackPort)
        case .loopbackUnreachable, .systemUnsupported:
            liveState = .disconnected
        }
    }

    func refreshStatus() async {
        guard !busy else { return }
        guard Self.isSupported, let providerID = SigningCapability.loopbackExtensionBundleID else {
            status = .invalid
            return
        }
        do {
            let existing = try await loadManager(providerBundleID: providerID)
            guard !Task.isCancelled, !busy else { return }
            manager = existing
            status = existing?.connection.status ?? .disconnected
        } catch {
            guard !Task.isCancelled, !busy else { return }
            status = manager?.connection.status ?? .disconnected
        }
    }

    @discardableResult
    func startAndWait(timeout: TimeInterval = 5.0) async -> Bool {
        guard Self.isSupported, let providerID = SigningCapability.loopbackExtensionBundleID else {
            return false
        }
        guard !busy else { return isConnected }
        busy = true
        lastError = nil
        liveProbeTask?.cancel()
        liveState = .checking
        defer {
            busy = false
            scheduleLiveLoopbackRefresh(delayNanoseconds: 350_000_000)
        }

        do {
            let mgr = try await ensureConfiguredManager(providerBundleID: providerID)
            manager = mgr
            status = mgr.connection.status
            if mgr.connection.status == NEVPNStatus.connected {
                return true
            }
            if status != .connecting && status != .reasserting {
                try mgr.connection.startVPNTunnel()
            }
            status = mgr.connection.status

            let started = ProcessInfo.processInfo.systemUptime
            let deadline = started + timeout
            var retried = false
            while ProcessInfo.processInfo.systemUptime < deadline {
                try Task.checkCancellation()
                let current = mgr.connection.status
                status = current
                if current == .connected { return true }
                // Replacing the extension or switching from another VPN can
                // leave the first session disconnected during handoff.
                // Reload once, never re-save or repeat the permission prompt.
                if !retried, current == .disconnected,
                   ProcessInfo.processInfo.systemUptime - started >= 2 {
                    retried = true
                    try await mgr.loadFromPreferences()
                    try Task.checkCancellation()
                    guard mgr.isEnabled, ProcessInfo.processInfo.systemUptime < deadline else { break }
                    if mgr.connection.status == .disconnected {
                        try mgr.connection.startVPNTunnel()
                    }
                }
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            status = mgr.connection.status
            if status != .connected {
                let pathSatisfied = pathMonitor?.currentPath.status == .satisfied
                let physNet = await Task.detached(priority: .utility) { NativeInstaller.hasAnyPhysicalNetwork() }.value
                let hasNet = pathSatisfied || physNet
                lastError = hasNet
                    ? AppText.text("内置回环未能成功建立，请确认已允许系统 VPN 配置权限后重试。")
                    : AppText.text("无网络时系统不允许新启动回环，请先打开「蜂窝数据」或 Wi-Fi 开启内置回环后，再临时关闭「蜂窝数据」。")
                return false
            }
            return true
        } catch is CancellationError {
            status = manager?.connection.status ?? .disconnected
            return false
        } catch {
            let ns = error as NSError
            if ns.domain == NEVPNErrorDomain && ns.code == NEVPNError.configurationReadWriteFailed.rawValue {
                lastError = AppText.text("未能写入系统 VPN 配置（可能取消了系统授权或当前签名缺少网络扩展权限）。")
            } else {
                lastError = error.localizedDescription
            }
            status = manager?.connection.status ?? .disconnected
            return false
        }
    }

    func stop() {
        lastError = nil
        liveState = .checking
        manager?.connection.stopVPNTunnel()
        status = manager?.connection.status ?? .disconnected
        scheduleLiveLoopbackRefresh(delayNanoseconds: 400_000_000)
    }

    func toggle() async {
        if isConnected || isTransitioning {
            stop()
        } else {
            _ = await startAndWait()
        }
    }

    private func loadManager(providerBundleID: String) async throws -> NETunnelProviderManager? {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        return managers.first { mgr in
            (mgr.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundleID
        }
    }

    private func ensureConfiguredManager(providerBundleID: String) async throws -> NETunnelProviderManager {
        let mgr = (try await loadManager(providerBundleID: providerBundleID)) ?? NETunnelProviderManager()
        let proto = (mgr.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerBundleID
        proto.serverAddress = NativeInstaller.deviceAddress
        proto.includeAllNetworks = false
        // The sole included route is itself a private local address.
        proto.excludeLocalNetworks = false
        mgr.protocolConfiguration = proto
        mgr.localizedDescription = "iPadn Loopback"
        mgr.isEnabled = true

        try await mgr.saveToPreferences()
        try await mgr.loadFromPreferences()
        return mgr
    }
}
