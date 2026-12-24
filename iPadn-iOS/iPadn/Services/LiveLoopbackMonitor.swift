import Foundation
import Network

/// Live probe of the two native-install channels, reported separately
/// (BariStore-style channel rows): the loopback-free classic lockdown
/// direct (`::ffff:<en0|bridge100>:62078`, only with a classic pairing)
/// and the external `10.7.0.1` loopback (LocalDevVPN or a proxy tool's
/// loopback route). iPadn has no built-in VPN loopback. Neither channel
/// is reported connected on a bare TCP handshake: direct requires
/// lockdownd to answer a real `QueryType`, and the loopback requires a
/// random token echoed back verbatim, because a proxy/VPN TUN without
/// a loopback route still accepts `10.7.0.1` connections itself.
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
    private var directProbeTask: Task<Void, Never>?
    private var loopbackProbeTask: Task<Void, Never>?
    private var probeGeneration = 0
    private var probeRunning = false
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
        directProbeTask?.cancel()
        loopbackProbeTask?.cancel()
        directProbeTask = nil
        loopbackProbeTask = nil
        probeRunning = false
    }

    /// Starts a fresh live check: both rows go back to checking at once
    /// (never keep showing the previous result) and both channels are
    /// probed again, so re-entering the page always shows current state.
    func beginLiveCheck() {
        directProbeTask?.cancel()
        loopbackProbeTask?.cancel()
        probeRunning = false
        scheduleLiveLoopbackRefresh(delayNanoseconds: 0)
    }

    /// Path changes ask for a refresh, but a round already running is
    /// never cancelled and restarted by jitter: it runs to a settled
    /// result for both rows first (BariStore landed semantics).
    func scheduleLiveLoopbackRefresh(delayNanoseconds: UInt64 = 0) {
        guard !probeRunning else { return }
        probeRunning = true
        probeGeneration += 1
        let generation = probeGeneration
        directState = .checking
        loopbackState = .checking
        Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self, generation == self.probeGeneration else { return }
            self.runProbeRound(generation: generation)
        }
    }

    /// Both channels probe in parallel and each row settles the moment
    /// its own lane finishes; failure, timeout or cancellation lands
    /// on disconnected, never a stuck checking spinner.
    private func runProbeRound(generation: Int) {
        guard NativeInstaller.isSystemVersionSupported else {
            directState = .disconnected
            loopbackState = .disconnected
            probeRunning = false
            return
        }
        isCellularOnly = NativeInstaller.isCellularOnlyActive()
        var settled = 0
        func laneSettled() {
            settled += 1
            if settled == 2, generation == probeGeneration {
                probeRunning = false
            }
        }
        directProbeTask = Task { @MainActor [weak self] in
            let target = await NativeInstaller.probeClassicDirectLockdownIfPaired()
            guard let self, generation == self.probeGeneration else { return }
            self.directState = Task.isCancelled ? .disconnected : target.map { .connected(viaHotspot: $0.isHotspot) } ?? .disconnected
            laneSettled()
        }
        loopbackProbeTask = Task { @MainActor [weak self] in
            let ok = await NativeInstaller.probeLoopbackEcho()
            guard let self, generation == self.probeGeneration else { return }
            self.loopbackState = ok && !Task.isCancelled ? .connected : .disconnected
            laneSettled()
        }
    }
}
