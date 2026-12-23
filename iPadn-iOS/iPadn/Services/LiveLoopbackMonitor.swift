import Foundation
import Network

/// Live probe of the native-install channel for the status capsule: the
/// loopback-free classic lockdown direct (`::ffff:<en0|bridge100>:62078`,
/// only with a classic pairing) first, then the external `10.7.0.1`
/// loopback (LocalDevVPN or a proxy tool's loopback route). iPadn has no
/// built-in VPN loopback. Direct is only reported connected when lockdownd
/// answers a real `QueryType` request, never on a bare TCP handshake.
@MainActor
final class LiveLoopbackMonitor: ObservableObject {
    static let shared = LiveLoopbackMonitor()

    enum LiveLoopbackState: Equatable {
        case checking
        case connectedDirect(viaHotspot: Bool)
        case connectedExternal(port: UInt16)
        case disconnected
    }

    @Published private(set) var liveState: LiveLoopbackState = .checking
    @Published private(set) var isCellularOnly = false

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var liveProbeTask: Task<Void, Never>?
    private var monitorRefCount = 0

    private init() {}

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
        async let cellular = Task.detached(priority: .utility) { NativeInstaller.isCellularOnlyActive() }.value
        // Direct first: a verified QueryType reply settles the capsule
        // without waiting on loopback discovery. Only when direct is
        // unavailable does the loopback probe run.
        if let directTarget = await NativeInstaller.probeClassicDirectLockdownIfPaired() {
            let cellularOnly = await cellular
            guard !Task.isCancelled else { return }
            if isCellularOnly != cellularOnly {
                isCellularOnly = cellularOnly
            }
            liveState = .connectedDirect(viaHotspot: directTarget.isHotspot)
            return
        }
        let (result, cellularOnly) = await (
            NativeInstaller.probeLiveLoopback(),
            cellular
        )
        guard !Task.isCancelled else { return }
        if isCellularOnly != cellularOnly {
            isCellularOnly = cellularOnly
        }
        liveState = result.reachable
            ? .connectedExternal(port: result.port)
            : .disconnected
    }

    /// Synchronizes the live loopback pill directly from a completed `diagnoseConnection()`
    /// result so the status badge and diagnostic card can never disagree.
    func applyDiagnosticResult(_ diagnostic: NativeInstaller.ConnectionDiagnostic) {
        liveProbeTask?.cancel()
        switch diagnostic.status {
        case let .readyDirect(viaHotspot):
            liveState = .connectedDirect(viaHotspot: viaHotspot)
        case let .ready(port, _), let .loopbackReadyNeedsPairing(port, _):
            liveState = .connectedExternal(port: port)
        case .pairingInvalid:
            // The diagnostic got past the loopback, so it is reachable;
            // set that from this run instead of keeping an older state.
            liveState = .connectedExternal(port: NativeInstaller.fallbackPort)
        case .directNeedsWiFi, .directPairingInvalid, .tunnelFailed:
            // Ambiguous for the capsule (direct pairing rejected, no direct
            // interface, or either channel failing mid-check): let a fresh
            // probe decide instead of guessing a channel.
            scheduleLiveLoopbackRefresh(delayNanoseconds: 0)
        case .loopbackUnreachable, .systemUnsupported:
            liveState = .disconnected
        }
    }
}
