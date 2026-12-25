import Foundation
import Network

/// Live probe of the native-install pairings and channels
/// (BariStore pairing page), three simple lanes:
///
/// - Classic + direct lane, in order: probe the Wi-Fi direct
///   channel and publish its row the moment the probe lands, then
///   verify the classic pairing over that same host and dial
///   (no second probe). The channel is probed for real even with
///   no classic pairing file imported.
/// - Loopback lane: echo token, settles the loopback row.
/// - Remote lane: stored-file validation, then a bounded verify
///   when the loopback echoes.
///
/// Lanes run side by side and each row settles as its lane lands.
/// Only a check that really passed is green; a file that could not
/// be checked is grey unverified, a refused check or no file orange.
///
/// Trigger rules (fixed 2026-12-25, the page used to sit on
/// "checking" until tapped): entering the page starts one round and
/// further entry triggers join it instead of invalidating it. Only
/// a real change — pairing import/removal or a channel tap — forces
/// its lane to recheck, and only that lane's rows go back to
/// checking. Path-monitor callbacks recheck only when the network
/// signature actually changed, debounced, and never discard a
/// running round.
@MainActor
final class LiveLoopbackMonitor: ObservableObject {
    static let shared = LiveLoopbackMonitor()

    enum PairingState: Equatable {
        case checking
        case verified
        case unverified
        case failed
        case none
    }

    enum ChannelState: Equatable {
        case checking
        case connected
        case disconnected
    }

    enum Lane: Hashable {
        case classicDirect
        case loopback
        case remote

        static let all: Set<Lane> = [.classicDirect, .loopback, .remote]
    }

    @Published private(set) var classicState: PairingState = .checking
    @Published private(set) var remoteState: PairingState = .checking
    @Published private(set) var directState: ChannelState = .checking
    @Published private(set) var loopbackState: ChannelState = .checking
    /// Persistent reason a stored file was refused; shown under its
    /// card and never auto-dismissed while the file stays.
    @Published private(set) var classicIssue: String?
    @Published private(set) var remoteIssue: String?
    @Published private(set) var isCellularOnly = false
    @Published private(set) var directViaHotspot = false

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var monitorRefCount = 0

    /// Per-lane generation: bumping a lane's generation makes its
    /// in-flight result stale without touching the other lanes.
    private var laneGeneration: [Lane: Int] = [:]
    private var runningLanes: Set<Lane> = []
    private var pendingLanes: Set<Lane> = []
    private var laneTasks: [Lane: Task<Void, Never>] = [:]

    /// Last network signature the path monitor reported; the first
    /// callback only records it (page entry already checks), later
    /// callbacks recheck only on a real change.
    private var lastPathSignature: PathSignature?
    private var pathDebounceTask: Task<Void, Never>?

    private struct PathSignature: Equatable {
        var status: NWPath.Status
        var interfaceNames: [String]
        var isExpensive: Bool
        var isConstrained: Bool
        var cellularOnly: Bool
        var directInterface: String?
    }

    private init() {}

    // MARK: - Lifecycle

    func startLiveMonitoring() {
        monitorRefCount += 1
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let signature = PathSignature(
                    status: path.status,
                    interfaceNames: path.availableInterfaces.map(\.name).sorted(),
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained,
                    cellularOnly: NativeInstaller.isCellularOnlyActive(),
                    directInterface: NativeInstaller.directLockdownInterface()
                        .map { "\($0.interfaceName)/\($0.ipv4)" }
                )
                Task { @MainActor [weak self] in
                    self?.pathChanged(signature)
                }
            }
            monitor.start(queue: monitorQueue)
            pathMonitor = monitor
        }
        // One entry round; if a round is already running this joins
        // it and its results land normally.
        beginLiveCheck()
    }

    func stopLiveMonitoring() {
        monitorRefCount = max(0, monitorRefCount - 1)
        guard monitorRefCount == 0 else { return }
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        for lane in Lane.all {
            laneGeneration[lane, default: 0] += 1
            laneTasks[lane]?.cancel()
        }
        laneTasks.removeAll()
        runningLanes.removeAll()
        pendingLanes.removeAll()
    }

    // MARK: - Triggers

    /// Page entry: start every lane that is not already running.
    /// A lane already running keeps its round — entry never
    /// invalidates results that are on their way.
    func beginLiveCheck() {
        startLanes(Lane.all.subtracting(runningLanes))
    }

    /// A pairing file was imported or removed: both pairing lanes
    /// recheck for real. A lane still running has its result made
    /// stale (it may describe the old file) and reruns when it ends;
    /// the loopback lane is untouched.
    func recheckAfterPairingChange() {
        forceLanes([.classicDirect, .remote])
    }

    /// Channel row tap: recheck that channel's lane.
    func recheckChannel(_ lane: Lane) {
        forceLanes(lane == .loopback ? [.loopback, .remote] : [.classicDirect])
    }

    private func pathChanged(_ signature: PathSignature) {
        isCellularOnly = signature.cellularOnly
        guard let last = lastPathSignature else {
            // Initial callback: record only, entry already checks.
            lastPathSignature = signature
            return
        }
        guard signature != last else { return }
        lastPathSignature = signature
        // Debounce bursts (Wi-Fi/VPN flapping) into one recheck.
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            // A running round settles first; the recheck queues
            // behind it instead of discarding its results.
            self.pendingLanes.formUnion(Lane.all)
            self.startPendingLanes()
        }
    }

    // MARK: - Lane scheduling

    private func forceLanes(_ lanes: Set<Lane>) {
        for lane in lanes {
            // Invalidate any in-flight result for this lane and show
            // checking at once; other lanes keep their results.
            laneGeneration[lane, default: 0] += 1
            resetStates(for: lane)
            pendingLanes.insert(lane)
        }
        startPendingLanes()
    }

    private func startPendingLanes() {
        let ready = pendingLanes.subtracting(runningLanes)
        pendingLanes.subtract(ready)
        startLanes(ready)
    }

    private func startLanes(_ lanes: Set<Lane>) {
        guard !lanes.isEmpty else { return }
        isCellularOnly = NativeInstaller.isCellularOnlyActive()
        for lane in lanes {
            resetStates(for: lane)
            guard NativeInstaller.isSystemVersionSupported else {
                settleUnsupported(lane)
                continue
            }
            laneGeneration[lane, default: 0] += 1
            let generation = laneGeneration[lane, default: 0]
            runningLanes.insert(lane)
            laneTasks[lane] = Task { @MainActor [weak self] in
                await self?.runLane(lane, generation: generation)
                self?.laneSettled(lane)
            }
        }
    }

    private func laneSettled(_ lane: Lane) {
        runningLanes.remove(lane)
        laneTasks[lane] = nil
        startPendingLanes()
    }

    private func resetStates(for lane: Lane) {
        switch lane {
        case .classicDirect:
            classicState = .checking
            directState = .checking
        case .loopback:
            loopbackState = .checking
        case .remote:
            remoteState = .checking
        }
    }

    private func settleUnsupported(_ lane: Lane) {
        switch lane {
        case .classicDirect:
            classicState = NativeInstaller.hasClassicPairingFile ? .unverified : .none
            directState = .disconnected
        case .loopback:
            loopbackState = .disconnected
        case .remote:
            remoteState = NativeInstaller.hasRemotePairingFile ? .unverified : .none
        }
    }

    private func isCurrent(_ lane: Lane, _ generation: Int) -> Bool {
        !Task.isCancelled && laneGeneration[lane, default: 0] == generation
    }

    // MARK: - Lanes

    private func runLane(_ lane: Lane, generation: Int) async {
        switch lane {
        case .classicDirect: await runClassicDirectLane(generation: generation)
        case .loopback: await runLoopbackLane(generation: generation)
        case .remote: await runRemoteLane(generation: generation)
        }
    }

    /// Direct channel first, classic verification after, one dial:
    /// the probe settles the channel row as soon as it lands, then
    /// the session verdict reuses that same host and dial. With no
    /// classic file the channel still shows its real state and the
    /// pairing row settles as none.
    private func runClassicDirectLane(generation: Int) async {
        let target = await NativeInstaller.probeClassicDirectLockdown()
        guard isCurrent(.classicDirect, generation) else { return }
        if let target {
            directState = .connected
            directViaHotspot = target.isHotspot
        } else {
            directState = .disconnected
        }

        let validation = await Task.detached(priority: .utility) {
            NativeInstaller.storedPairingValidation(.classic)
        }.value
        guard isCurrent(.classicDirect, generation) else { return }
        switch validation {
        case nil:
            classicIssue = nil
            classicState = .none
        case .invalid(let reason):
            classicIssue = reason
            classicState = .failed
        case .valid:
            classicIssue = nil
            guard let target else {
                classicState = .unverified
                return
            }
            let outcome = await NativeInstaller.verifyClassicPairing(target: target)
            guard isCurrent(.classicDirect, generation) else { return }
            classicState = outcome == .verified ? .verified
                : outcome == .failed ? .failed : .unverified
        }
    }

    /// Echo token only, under a second.
    private func runLoopbackLane(generation: Int) async {
        let ok = await NativeInstaller.probeLoopbackEcho()
        guard isCurrent(.loopback, generation) else { return }
        loopbackState = ok ? .connected : .disconnected
    }

    /// Stored-file validation, then a bounded verify only when the
    /// loopback actually echoes.
    private func runRemoteLane(generation: Int) async {
        let validation = await Task.detached(priority: .utility) {
            NativeInstaller.storedPairingValidation(.remote)
        }.value
        guard isCurrent(.remote, generation) else { return }
        switch validation {
        case nil:
            remoteIssue = nil
            remoteState = .none
        case .invalid(let reason):
            remoteIssue = reason
            remoteState = .failed
        case .valid:
            remoteIssue = nil
            let looped = await NativeInstaller.probeLoopbackEcho()
            guard isCurrent(.remote, generation) else { return }
            if looped {
                let outcome = await NativeInstaller.verifyRemotePairing()
                guard isCurrent(.remote, generation) else { return }
                remoteState = outcome == .verified ? .verified
                    : outcome == .failed ? .failed : .unverified
            } else {
                remoteState = .unverified
            }
        }
    }
}
