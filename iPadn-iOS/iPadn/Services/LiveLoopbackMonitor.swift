import Foundation
import Network

/// Live probe of the two native-install channels, reported separately
/// (BariStore-style channel rows): the loopback-free classic lockdown
/// direct (`::ffff:<en0|bridge100>:62078`, only with a classic pairing)
/// and the external `10.7.0.1` loopback (LocalDevVPN or a proxy tool's
/// loopback route). iPadn has no built-in VPN loopback. Neither channel
/// is reported connected on a bare TCP handshake: direct requires
/// lockdownd to answer a real `QueryType`, and the loopback requires a
/// full RSD lookup through the remote pairing, because a proxy/VPN TUN
/// without a loopback route still accepts `10.7.0.1` connections itself.
@MainActor
final class LiveLoopbackMonitor: ObservableObject {
    static let shared = LiveLoopbackMonitor()

    enum DirectState: Equatable {
        case checking
        case connected(viaHotspot: Bool)
        case disconnected
    }

    enum LoopbackState: Equatable {
        case checking
        case connected
        case disconnected
    }

    @Published private(set) var directState: DirectState = .checking
    @Published private(set) var loopbackState: LoopbackState = .checking
    @Published private(set) var isCellularOnly = false

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var liveProbeTask: Task<Void, Never>?
    private var monitorRefCount = 0

    private init() {}

    /// Starts observing system network interface / VPN changes while the Installation
    /// Settings screen is visible so toggling Stash, Loon, LocalDevVPN, or Wi-Fi
    /// automatically updates both channel rows.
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

    /// Starts a fresh live check: both rows go back to checking at once
    /// (never keep showing the previous result) and both channels are
    /// probed again, so re-entering the page always shows current state.
    func beginLiveCheck() {
        directState = .checking
        loopbackState = .checking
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

    /// Probes the two channels independently and in parallel; each row
    /// settles on its own verified result.
    func refreshLiveLoopback() async {
        guard NativeInstaller.isSystemVersionSupported else {
            directState = .disconnected
            loopbackState = .disconnected
            return
        }
        async let cellular = Task.detached(priority: .utility) { NativeInstaller.isCellularOnlyActive() }.value
        async let direct = NativeInstaller.probeClassicDirectLockdownIfPaired()
        async let loopback = NativeInstaller.probeLoopbackVerified()
        let (directTarget, loopbackOK, cellularOnly) = await (direct, loopback, cellular)
        guard !Task.isCancelled else { return }
        if isCellularOnly != cellularOnly {
            isCellularOnly = cellularOnly
        }
        directState = directTarget.map { .connected(viaHotspot: $0.isHotspot) } ?? .disconnected
        loopbackState = loopbackOK ? .connected : .disconnected
    }
}
